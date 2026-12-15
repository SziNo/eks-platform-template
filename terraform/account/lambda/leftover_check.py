"""Leftover check of the cost guardian (phase 7): is anything of OUR project still running?

Runs every hour (EventBridge Scheduler). It sends an e-mail (SNS) in two cases:
  1. a cluster of the project runs longer than MAX_HOURS: a forgotten teardown;
  2. there is no cluster, but billed resources of the project are left, older than GRACE_MINUTES:
     an interrupted teardown. (apply-all.sh creates NAT gateways before the cluster: the grace time
     keeps that from looking like a leftover.)
"Ours" = Project + Owner tags, and EKS's own eks:cluster-name tag on the nodes. Read-only, except the message.

Local test, nothing is sent (your AWS profile needs the same read rights):
  PROJECT=my-project OWNER=my-name CLUSTER=my-project-eks MAX_HOURS=4 GRACE_MINUTES=60 \
  AWS_REGION=eu-west-1 DRY_RUN=1 python3 leftover_check.py
"""

import os
from datetime import datetime, timezone

import boto3

PROJECT = os.environ["PROJECT"]
OWNER = os.environ["OWNER"]
CLUSTER = os.environ["CLUSTER"]
MAX_HOURS = float(os.environ["MAX_HOURS"])
GRACE_MINUTES = float(os.environ["GRACE_MINUTES"])
TOPIC_ARN = os.environ.get("TOPIC_ARN", "")
DRY_RUN = os.environ.get("DRY_RUN") == "1"
REGION = os.environ["AWS_REGION"]  # set by Lambda itself

OUR_TAGS = [
    {"Name": "tag:Project", "Values": [PROJECT]},
    {"Name": "tag:Owner", "Values": [OWNER]},
]


def hours_since(moment):
    return (datetime.now(timezone.utc) - moment).total_seconds() / 3600


def our_clusters(eks):
    """[(name, age in hours)] of the clusters with our Project and Owner tags."""
    found = []
    for page in eks.get_paginator("list_clusters").paginate():
        for name in page["clusters"]:
            cluster = eks.describe_cluster(name=name)["cluster"]
            tags = cluster.get("tags", {})
            if tags.get("Project") == PROJECT and tags.get("Owner") == OWNER:
                found.append((name, hours_since(cluster["createdAt"])))
    return found


def billed_resources(ec2, elbv2):
    """[(kind, id, age in hours or None)]: what costs money while it exists."""
    found = {}
    active = {"Name": "instance-state-name", "Values": ["pending", "running", "stopping", "stopped"]}

    # EC2 instances: by our tags, and by the tag EKS puts on every node (found even if our tags are missing)
    for filters in (OUR_TAGS + [active], [{"Name": "tag:eks:cluster-name", "Values": [CLUSTER]}, active]):
        for page in ec2.get_paginator("describe_instances").paginate(Filters=filters):
            for reservation in page["Reservations"]:
                for instance in reservation["Instances"]:
                    found[instance["InstanceId"]] = ("EC2 instance", instance["InstanceId"], hours_since(instance["LaunchTime"]))

    for page in ec2.get_paginator("describe_nat_gateways").paginate(
        Filters=OUR_TAGS + [{"Name": "state", "Values": ["pending", "available"]}]
    ):
        for nat in page["NatGateways"]:
            found[nat["NatGatewayId"]] = ("NAT gateway", nat["NatGatewayId"], hours_since(nat["CreateTime"]))

    # Elastic IPs have no creation time: always reported when there is no cluster
    for address in ec2.describe_addresses(Filters=OUR_TAGS)["Addresses"]:
        found[address["AllocationId"]] = ("Elastic IP", address.get("PublicIp", address["AllocationId"]), None)

    for page in ec2.get_paginator("describe_volumes").paginate(Filters=OUR_TAGS):
        for volume in page["Volumes"]:
            found[volume["VolumeId"]] = ("EBS volume", volume["VolumeId"], hours_since(volume["CreateTime"]))

    # Load balancers of the LB controller: elbv2 itself, not the tagging API (that one lists deleted ones for minutes)
    balancers = []
    for page in elbv2.get_paginator("describe_load_balancers").paginate():
        balancers += [lb for lb in page["LoadBalancers"] if lb["LoadBalancerName"].startswith("k8s-")]
    for start in range(0, len(balancers), 20):  # describe_tags takes at most 20 ARNs
        chunk = {lb["LoadBalancerArn"]: lb for lb in balancers[start : start + 20]}
        for description in elbv2.describe_tags(ResourceArns=list(chunk))["TagDescriptions"]:
            tags = {tag["Key"]: tag["Value"] for tag in description["Tags"]}
            ours = tags.get("elbv2.k8s.aws/cluster") == CLUSTER or (
                tags.get("Project") == PROJECT and tags.get("Owner") == OWNER
            )
            if ours:
                lb = chunk[description["ResourceArn"]]
                found[lb["LoadBalancerArn"]] = ("load balancer", lb["LoadBalancerName"], hours_since(lb["CreatedTime"]))

    return sorted(found.values())


def describe(resources):
    lines = []
    for kind, ident, age in resources:
        lines.append(f"  - {kind}: {ident}" + (f" ({age:.1f} h)" if age is not None else ""))
    return "\n".join(lines) or "  (nothing)"


def handler(event, context):
    eks = boto3.client("eks", region_name=REGION)
    ec2 = boto3.client("ec2", region_name=REGION)
    elbv2 = boto3.client("elbv2", region_name=REGION)

    clusters = our_clusters(eks)
    resources = billed_resources(ec2, elbv2)

    subject, body = None, None
    if clusters:
        old = [(name, age) for name, age in clusters if age > MAX_HOURS]
        if old:
            names = ", ".join(f"{name} ({age:.1f} h)" for name, age in old)
            subject = f"[{PROJECT}] the cluster runs longer than {MAX_HOURS:g} hours"
            body = (
                f"A cluster of {PROJECT} ({OWNER}) in {REGION} has been running for more than {MAX_HOURS:g} hours: {names}.\n"
                "If you do not need it any more: ./scripts/teardown.sh\n\n"
                f"Billed resources of the project:\n{describe(resources)}\n"
            )
    else:
        leftovers = [r for r in resources if r[2] is None or r[2] * 60 > GRACE_MINUTES]
        if leftovers:
            subject = f"[{PROJECT}] {len(leftovers)} billed resources left without a cluster"
            body = (
                f"There is no cluster of {PROJECT} ({OWNER}) in {REGION}, but these still cost money:\n"
                f"{describe(leftovers)}\n\n"
                "Probably an interrupted teardown: run ./scripts/teardown.sh again, or delete them by hand.\n"
            )

    if subject is None and (event or {}).get("test"):  # scripts/cost-guardian.sh test: a mail even if all is well
        subject = f"[{PROJECT}] cost guardian test: nothing to report"
        body = f"Clusters: {clusters or 'none'}\nBilled resources:\n{describe(resources)}\n"

    if subject:
        body += f"\n(cost guardian leftover check, {datetime.now(timezone.utc):%Y-%m-%d %H:%M} UTC)\n"
        if DRY_RUN or not TOPIC_ARN:
            print(subject, body, sep="\n\n")
        else:
            boto3.client("sns", region_name=REGION).publish(TopicArn=TOPIC_ARN, Subject=subject[:100], Message=body)

    result = {"clusters": len(clusters), "billed_resources": len(resources), "alert": subject}
    print(result)
    return result


if __name__ == "__main__":
    handler({"test": True}, None)
