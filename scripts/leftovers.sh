#!/usr/bin/env bash
# ==========================================================================================
# What is left of the project in AWS? A read-only check, every kind of resource asked directly. Run it after
# ./scripts/teardown.sh (and ./scripts/cost-guardian.sh destroy), or any time.
#
# Why not only the tagging API (teardown.sh's last step): it forgets late. Right after a teardown it still lists
# deleted instances, volumes and user pools for hours (Timeledger's live test: 40 entries, none of them real).
# Here every service is asked about its own resources, so an empty answer means really gone.
#
# It deletes nothing, and it filters on the project's own names and the Project/Owner tags, so the other users of a
# shared account are never listed. Every section should say "none". Two exceptions are fine: the GitHub OIDC provider
# (one per account, maybe shared: create_github_oidc_provider) and GitHub variables that give no AWS access.
#
# Usage:  ./scripts/leftovers.sh
# ==========================================================================================
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

require_tools aws git
require_aws

BOOTSTRAP="$TF_DIR/bootstrap/terraform.tfvars"
[ -f "$BOOTSTRAP" ] || fail "$BOOTSTRAP not found: the project name and region come from it"
project=$(tfvar "$BOOTSTRAP" project_name)
owner=$(tfvar "$BOOTSTRAP" owner)
region=$(tfvar "$BOOTSTRAP" region)
cluster=$(tfvar "$TF_DIR/infra/terraform.tfvars" cluster_name 2> /dev/null || true)
cluster=${cluster:-$project-eks}
export AWS_PAGER=""
found=0

section() { printf '\n== %s\n' "$1"; }
# show <command...>: prints the result, or "none" when it is empty (the AWS CLI prints "None" for nothing found)
show() {
  local out line
  out=$("$@" 2>&1) || true
  if [ -z "$out" ] || [ "$out" = "None" ] || [ "$out" = "[]" ]; then
    echo "    none"
  else
    found=1
    while IFS= read -r line; do echo "    $line"; done <<< "$out"
  fi
}

log "Leftovers of project '$project' (owner '$owner') in $region, cluster $cluster"

section "Tagging API, Project=$project, Owner=$owner (it forgets late: an entry here may be gone already)"
for r in "$region" us-east-1; do
  echo "  $r:"
  out=$(aws resourcegroupstaggingapi get-resources --region "$r" \
    --tag-filters "Key=Project,Values=$project" "Key=Owner,Values=$owner" \
    --query 'ResourceTagMappingList[].ResourceARN' --output text 2>&1) || true
  if [ -z "$out" ] || [ "$out" = "None" ]; then echo "    none"; else echo "    $(wc -w <<< "$out") entries (checked one by one below)"; fi
done

section "EKS cluster"
show aws eks list-clusters --region "$region" --query "clusters[?@ == '$cluster']" --output text

section "EC2 instances not terminated (the node groups', Karpenter's)"
show aws ec2 describe-instances --region "$region" \
  --filters "Name=tag:Project,Values=$project" "Name=tag:Owner,Values=$owner" \
  "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].[InstanceId,InstanceType,State.Name]' --output text

section "EBS volumes (node disks, PersistentVolumes)"
show aws ec2 describe-volumes --region "$region" --filters "Name=tag:Owner,Values=$owner" "Name=tag:Project,Values=$project" \
  --query 'Volumes[].[VolumeId,Size,State]' --output text
show aws ec2 describe-volumes --region "$region" --filters "Name=tag-key,Values=kubernetes.io/cluster/$cluster" \
  --query 'Volumes[].[VolumeId,Size,State]' --output text

section "Load balancers and target groups (the LB controller's)"
show aws resourcegroupstaggingapi get-resources --region "$region" --resource-type-filters elasticloadbalancing \
  --tag-filters "Key=elbv2.k8s.aws/cluster,Values=$cluster" --query 'ResourceTagMappingList[].ResourceARN' --output text

section "VPC, NAT gateways, Elastic IPs"
show aws ec2 describe-vpcs --region "$region" --filters "Name=tag:Project,Values=$project" \
  --query 'Vpcs[].[VpcId,CidrBlock]' --output text
show aws ec2 describe-nat-gateways --region "$region" --filter "Name=tag:Project,Values=$project" \
  "Name=state,Values=pending,available,deleting" --query 'NatGateways[].[NatGatewayId,State]' --output text
show aws ec2 describe-addresses --region "$region" --filters "Name=tag:Project,Values=$project" \
  --query 'Addresses[].[PublicIp,AllocationId]' --output text
# The VPC CNI's interfaces a terminated node left behind (unattached, "aws-K8S-..."): they keep the subnets alive
for vpc in $(aws ec2 describe-vpcs --region "$region" --filters "Name=tag:Project,Values=$project" --query 'Vpcs[].VpcId' --output text 2> /dev/null); do
  show aws ec2 describe-network-interfaces --region "$region" --filters "Name=vpc-id,Values=$vpc" "Name=status,Values=available" \
    "Name=description,Values=aws-K8S-*" --query 'NetworkInterfaces[].[NetworkInterfaceId,Description]' --output text
done
# EKS's own cluster security group: EKS deletes it with the cluster, unless an interface still used it then
show aws ec2 describe-security-groups --region "$region" --filters "Name=group-name,Values=eks-cluster-sg-$cluster-*" \
  --query 'SecurityGroups[].[GroupId,GroupName,VpcId]' --output text

section "RDS: instances and manual snapshots (an app root's database)"
show aws rds describe-db-instances --region "$region" \
  --query "DBInstances[?starts_with(DBInstanceIdentifier, '$project')].[DBInstanceIdentifier,DBInstanceStatus]" --output text
show aws rds describe-db-snapshots --region "$region" --snapshot-type manual \
  --query "DBSnapshots[?starts_with(DBInstanceIdentifier, '$project')].DBSnapshotIdentifier" --output text

section "CloudFront distributions and VPC origins (global)"
show aws cloudfront list-distributions \
  --query "DistributionList.Items[?starts_with(Comment, '$project')].[Id,Status,Comment]" --output text
show aws cloudfront list-vpc-origins --query "VpcOriginList.Items[?starts_with(Name, '$project')].[Id,Name,Status]" --output text
# Free, but left behind they block the next build's names: an app's functions, header policies, origin access controls
show aws cloudfront list-functions --query "FunctionList.Items[?starts_with(Name, '$project')].Name" --output text
show aws cloudfront list-response-headers-policies --type custom \
  --query "ResponseHeadersPolicyList.Items[?starts_with(ResponseHeadersPolicy.ResponseHeadersPolicyConfig.Name, '$project')].ResponseHeadersPolicy.ResponseHeadersPolicyConfig.Name" --output text
show aws cloudfront list-origin-access-controls \
  --query "OriginAccessControlList.Items[?starts_with(Name, '$project')].[Id,Name]" --output text

section "ElastiCache: replication groups, serverless caches, snapshots (an app root's cache)"
show aws elasticache describe-replication-groups --region "$region" \
  --query "ReplicationGroups[?starts_with(ReplicationGroupId, '$project')].[ReplicationGroupId,Status]" --output text
show aws elasticache describe-serverless-caches --region "$region" \
  --query "ServerlessCaches[?starts_with(ServerlessCacheName, '$project')].[ServerlessCacheName,Status]" --output text
show aws elasticache describe-snapshots --region "$region" \
  --query "Snapshots[?starts_with(SnapshotName, '$project')].SnapshotName" --output text

section "Cognito user pools"
show aws cognito-idp list-user-pools --region "$region" --max-results 60 \
  --query "UserPools[?starts_with(Name, '$project')].[Id,Name]" --output text

section "Secrets Manager (the ones scheduled for deletion too)"
show aws secretsmanager list-secrets --region "$region" --include-planned-deletion \
  --query "SecretList[?starts_with(Name, '$project')].[Name,DeletedDate]" --output text

section "S3 buckets named after the project (the state bucket, a frontend bucket)"
show aws s3api list-buckets --query "Buckets[?starts_with(Name, '$project')].Name" --output text

section "ECR repositories"
show aws ecr describe-repositories --region "$region" \
  --query "repositories[?starts_with(repositoryName, '$project')].repositoryName" --output text

section "Lambda functions, SNS topics, schedules, EventBridge rules (the cost guardian, an app's triggers)"
show aws lambda list-functions --region "$region" --query "Functions[?starts_with(FunctionName, '$project')].FunctionName" --output text
show aws sns list-topics --region "$region" --query "Topics[?contains(TopicArn, ':$project')].TopicArn" --output text
show aws scheduler list-schedules --region "$region" --query "Schedules[?starts_with(Name, '$project')].Name" --output text
show aws events list-rules --region "$region" --query "Rules[?starts_with(Name, '$project')].Name" --output text

section "SQS (Karpenter's interruption queue, an app's queues and dead-letter queues)"
show aws sqs list-queues --region "$region" --queue-name-prefix "$project" --query 'QueueUrls' --output text

section "Budgets (the cost guardian's)"
show aws budgets describe-budgets --account-id "$(aws sts get-caller-identity --query Account --output text)" \
  --query "Budgets[?starts_with(BudgetName, '$project')].BudgetName" --output text

section "CloudWatch log groups (a Lambda that ran after a destroy makes its group again)"
show aws logs describe-log-groups --region "$region" \
  --query "logGroups[?contains(logGroupName, '$project')].[logGroupName,storedBytes]" --output text

section "IAM roles and policies (free, but they should be gone too)"
show aws iam list-roles --query "Roles[?starts_with(RoleName, '$project')].RoleName" --output text
show aws iam list-policies --scope Local --query "Policies[?starts_with(PolicyName, '$project')].PolicyName" --output text

section "OIDC providers (the GitHub one can be the whole account's; an EKS one of $cluster is ours)"
aws iam list-open-id-connect-providers --query 'OpenIDConnectProviderList[].Arn' --output text 2> /dev/null |
  tr '\t' '\n' | sed 's/^/    /'

if command -v gh > /dev/null && gh auth status > /dev/null 2>&1; then
  repo=$(gh_repo 2> /dev/null || true)
  section "GitHub ${repo:-?}: the CI's AWS access (CI_AWS_ENABLED should be false, no AWS role secrets)"
  if [ -n "$repo" ]; then
    gh variable list --repo "$repo" 2> /dev/null | sed 's/^/    /' || true
    gh secret list --repo "$repo" 2> /dev/null | sed 's/^/    /' || true
  fi
fi

echo
if [ "$found" = 0 ]; then
  info "nothing of '$project' left in $region (or in CloudFront, IAM, S3)"
else
  warn "something is still there (above): check it before you delete anything by hand"
fi
