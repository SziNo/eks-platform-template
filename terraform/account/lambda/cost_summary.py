"""AI cost summary of the cost guardian (phase 7): the last two weeks, summarized by a model.

Runs every Monday (EventBridge Scheduler):
  1. Cost Explorer: the daily cost of the last 14 days, by service (1 request, 0.01 USD). COST_SCOPE decides
     what "the project" is: "tag" = the Project tag (own account), "region" = the region (a member account
     of an Organization cannot activate cost allocation tags);
  2. the numbers as a table: this week, the week before, the difference;
  3. Amazon Bedrock (Converse API): a short summary in LANGUAGE. The model gets only the table and may not
     invent numbers; the mail contains the real table too, so every sentence can be checked;
  4. SNS: one e-mail. If the model fails, the table still goes out, with the error.
Local test, nothing is sent (costs one Cost Explorer request and a little model use):
  PROJECT=my-project COST_SCOPE=region MODEL_ID=eu.anthropic.claude-haiku-4-5-20251001-v1:0 LANGUAGE=English \
  AWS_REGION=eu-west-1 DRY_RUN=1 python3 cost_summary.py
"""

import os
from datetime import date, datetime, timedelta, timezone

import boto3

PROJECT = os.environ["PROJECT"]
COST_SCOPE = os.environ["COST_SCOPE"]  # "tag" or "region"
MODEL_ID = os.environ["MODEL_ID"]
LANGUAGE = os.environ["LANGUAGE"]
TOPIC_ARN = os.environ.get("TOPIC_ARN", "")
DRY_RUN = os.environ.get("DRY_RUN") == "1"
REGION = os.environ["AWS_REGION"]  # set by Lambda itself


def cost_filter():
    """The Cost Explorer filter of 'the project' (the same choice as the budget and the anomaly monitor)."""
    if COST_SCOPE == "tag":
        return {"Tags": {"Key": "Project", "Values": [PROJECT], "MatchOptions": ["EQUALS"]}}
    return {"Dimensions": {"Key": "REGION", "Values": [REGION]}}


def scope_text():
    return f"tagged Project={PROJECT}" if COST_SCOPE == "tag" else f"in region {REGION}"


def scope_note():
    """One line for the mail: with COST_SCOPE=region the numbers are the whole region's, not only this project's."""
    if COST_SCOPE == "tag":
        return ""
    return (
        f"Scope: every cost of the account in {REGION} (COST_SCOPE=region), not only {PROJECT}: the account's other "
        "projects, and in a shared account other people's resources, are in these numbers too.\n"
    )


def weekly_costs():
    """{service: (this week, week before)} in USD, and whether AWS still calls the numbers estimated."""
    end = date.today()  # the End of the period is exclusive: today does not count yet
    start = end - timedelta(days=14)
    middle = end - timedelta(days=7)

    ce = boto3.client("ce", region_name="us-east-1")  # Cost Explorer has one endpoint
    response = ce.get_cost_and_usage(
        TimePeriod={"Start": start.isoformat(), "End": end.isoformat()},
        Granularity="DAILY",
        Metrics=["UnblendedCost"],
        Filter=cost_filter(),
        GroupBy=[{"Type": "DIMENSION", "Key": "SERVICE"}],
    )

    costs, estimated = {}, False
    for day in response["ResultsByTime"]:
        estimated = estimated or day.get("Estimated", False)
        this_week = date.fromisoformat(day["TimePeriod"]["Start"]) >= middle
        for group in day["Groups"]:
            amount = float(group["Metrics"]["UnblendedCost"]["Amount"])
            now, before = costs.get(group["Keys"][0], (0.0, 0.0))
            costs[group["Keys"][0]] = (now + amount, before) if this_week else (now, before + amount)
    costs = {service: pair for service, pair in costs.items() if round(pair[0], 2) or round(pair[1], 2)}
    return costs, estimated, (start, middle, end)


def table(costs):
    rows = sorted(costs.items(), key=lambda item: -item[1][0])
    lines = [f"{'Service':<48} {'this week':>10} {'week before':>12} {'change':>9}"]
    for service, (now, before) in rows:
        lines.append(f"{service[:48]:<48} {now:>10.2f} {before:>12.2f} {now - before:>+9.2f}")
    total_now = sum(now for now, _ in costs.values())
    total_before = sum(before for _, before in costs.values())
    lines.append(f"{'TOTAL (USD)':<48} {total_now:>10.2f} {total_before:>12.2f} {total_now - total_before:>+9.2f}")
    return "\n".join(lines)


def summarize(cost_table, period):
    shared = (
        "The numbers are the whole region of the account, not only this platform: the account's other projects (and "
        "in a shared account other people) are in them. A service the platform does not use, or uses for cents only "
        "(for example Bedrock), belongs to something else; say so instead of explaining it.\n"
        if COST_SCOPE == "region"
        else ""
    )
    prompt = (
        f"You help a DevOps engineer keep the AWS costs of a test EKS platform ('{PROJECT}') low. "
        "It is built for test runs of a few hours and destroyed after them; a week with no cost is normal.\n"
        "What the platform already does, so never suggest it: its Karpenter nodes run on spot instances, it is "
        "destroyed after every test, it has a budget alert. Its fixed parts: the EKS control plane, two small "
        "on-demand system nodes, a NAT gateway, a load balancer.\n"
        f"{shared}"
        f"Costs in USD, {scope_text()}: this week = {period[1]}..{period[2]}, week before = {period[0]}..{period[1]} "
        "(the last days can still change).\n\n"
        f"{cost_table}\n\n"
        f"Write in {LANGUAGE}, at most 6 short sentences, plain text without markdown: the total and its trend, the "
        "biggest items, anything unusual, and one concrete saving idea only if the table shows a reason for it (no "
        "general advice). Use ONLY the numbers in the table, do not compute or invent new ones."
    )
    bedrock = boto3.client("bedrock-runtime", region_name=REGION)
    response = bedrock.converse(
        modelId=MODEL_ID,
        messages=[{"role": "user", "content": [{"text": prompt}]}],
        inferenceConfig={"maxTokens": 500, "temperature": 0.2},
    )
    return response["output"]["message"]["content"][0]["text"].strip()


def handler(event, context):
    costs, estimated, period = weekly_costs()
    cost_table = table(costs) if costs else f"(no cost {scope_text()} in the last 14 days)"

    if costs:
        try:
            summary = summarize(cost_table, period)
        except Exception as error:  # the numbers are still worth a mail
            summary = f"(The AI summary failed: {error})"
    else:
        summary = "Nothing ran in the last two weeks: no cost."

    subject = f"[{PROJECT}] weekly cost summary {period[1]}..{period[2]}"
    body = (
        f"{summary}\n\n{cost_table}\n\n"
        + scope_note()
        + ("Some days are still estimated by AWS: the numbers can change a little.\n" if estimated else "")
        + f"(cost guardian AI summary, {MODEL_ID}, {datetime.now(timezone.utc):%Y-%m-%d %H:%M} UTC)\n"
    )
    if DRY_RUN or not TOPIC_ARN:
        print(subject, body, sep="\n\n")
    else:
        boto3.client("sns", region_name=REGION).publish(TopicArn=TOPIC_ARN, Subject=subject[:100], Message=body)

    result = {"services": len(costs), "estimated": estimated}
    print(result)
    return result


if __name__ == "__main__":
    handler({}, None)
