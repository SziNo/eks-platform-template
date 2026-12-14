#!/usr/bin/env bash
# ==========================================================================================
# Destroy the whole environment, including what is NOT in the Terraform state.
# The order matters: what a controller created must be deleted while that controller still runs.
#
#   1. GitHub CI off (CI_AWS_ENABLED=false, secrets deleted)
#   2. project namespaces deleted       -> PVCs (EBS CSI deletes the volumes), LoadBalancer Services
#                                          and routes (the LB controller deletes the load balancers)
#   3. Karpenter NodePools deleted      -> wait until Karpenter has terminated its EC2 instances (md 13.4)
#   4. terraform destroy platform       -> the Gateway before the LB controller (depends_on)
#   5. leftover check                   -> load balancers / Karpenter instances would block the VPC delete
#   6. terraform destroy infra
#   7. bootstrap: prevent_destroy switched off by a temporary override file, then destroy (bucket emptied)
#   8. local: kubeconfig entry removed, backend_override.tf copied back (local mode again, backend.hcl stays)
#   9. report: anything still tagged Project=<project> in the region
#
# ONE confirmation at the start (type the project name), then it runs on its own (~20-25 minutes).
# Safe to run again after a failure: every step skips what is already gone.
#
# Usage:  ./scripts/teardown.sh
# ==========================================================================================
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

BOOTSTRAP="$TF_DIR/bootstrap"
# Platform namespaces: managed by Terraform/Helm, destroyed in step 4. Every other namespace is a project's.
KEEP_NAMESPACES="default kube-system kube-public kube-node-lease gateway envoy-gateway-system"
TEARDOWN_OVERRIDE="$BOOTSTRAP/zz_teardown_override.tf" # *_override.tf: git-ignored

require_tools terraform aws kubectl jq git
require_aws

project=$(tfvar "$BOOTSTRAP/terraform.tfvars" project_name)
owner=$(tfvar "$BOOTSTRAP/terraform.tfvars" owner)
region=$(tfvar "$BOOTSTRAP/terraform.tfvars" region)
account=$(aws sts get-caller-identity --query Account --output text)
cluster=$(tf infra output -raw cluster_name 2> /dev/null || echo "$project-eks") # infra main.tf: <project>-eks

log "Teardown of project '$project' in $region (cluster $cluster)"
warn "this deletes EVERYTHING: cluster, VPC, ECR images, the Terraform state bucket"
read -r -p "Type the project name to confirm: " answer
[ "$answer" = "$project" ] || fail "not confirmed: nothing was deleted"

# ---------- 1. GitHub CI off ----------
log "1. GitHub CI off"
if command -v gh > /dev/null && gh auth status > /dev/null 2>&1; then
  "$SCRIPT_DIR/github-ci-secrets.sh" --disable || warn "could not switch off CI: run ./scripts/github-ci-secrets.sh --disable later"
else
  warn "gh is not available: switch off CI later with ./scripts/github-ci-secrets.sh --disable"
fi

cluster_exists=false
aws eks describe-cluster --name "$cluster" --region "$region" > /dev/null 2>&1 && cluster_exists=true

if [ "$cluster_exists" = true ]; then
  aws eks update-kubeconfig --name "$cluster" --region "$region" --alias "$cluster" > /dev/null

  # ---------- 2. Project namespaces: while the EBS CSI driver and the LB controller still run ----------
  log "2. Project namespaces (PVCs, load balancers, routes)"
  for ns in $(kubectl get namespaces -o jsonpath='{.items[*].metadata.name}'); do
    [[ " $KEEP_NAMESPACES " == *" $ns "* ]] && continue
    info "deleting namespace $ns"
    kubectl delete namespace "$ns" --timeout=10m
  done
  # The default namespace is kept, but its PVCs and LoadBalancer Services go too
  kubectl -n default delete pvc --all --timeout=5m
  for svc in $(kubectl -n default get services -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.name}{" "}{end}'); do
    kubectl -n default delete service "$svc" --timeout=5m
  done

  # ---------- 3. Karpenter: its nodes are not in the state ----------
  if kubectl get nodepools > /dev/null 2>&1; then
    log "3. Karpenter: NodePools deleted, waiting for its EC2 instances to terminate"
    kubectl delete nodepools --all --timeout=10m
  else
    log "3. Karpenter: not installed, skipped"
  fi
else
  log "2-3. Cluster $cluster not found: in-cluster cleanup skipped"
fi

karpenter_instances() { # running or starting Karpenter instances of this cluster
  aws ec2 describe-instances --region "$region" \
    --filters "Name=tag-key,Values=karpenter.sh/nodepool" \
              "Name=tag:kubernetes.io/cluster/$cluster,Values=owned" \
              "Name=instance-state-name,Values=pending,running,stopping,shutting-down" \
    --query 'Reservations[].Instances[].InstanceId' --output text
}
for _ in $(seq 1 40); do # up to 10 minutes
  [ -z "$(karpenter_instances)" ] && break
  sleep 15
done

# ---------- 4. platform ----------
bucket_exists=false
if [ -f "$TF_DIR/infra/backend.hcl" ]; then
  bucket=$(tfvar "$TF_DIR/infra/backend.hcl" bucket)
  aws s3api head-bucket --bucket "$bucket" > /dev/null 2>&1 && bucket_exists=true
fi

if [ "$cluster_exists" = true ] && [ "$bucket_exists" = true ]; then
  log "4. terraform destroy: platform"
  tf platform init -input=false -reconfigure -backend-config=backend.hcl > /dev/null
  tf platform destroy -input=false -auto-approve
else
  log "4. platform: cluster or state bucket not found, skipped"
fi

# ---------- 5. Leftovers that would block the VPC delete ----------
log "5. Leftover check"
lbs=$(aws resourcegroupstaggingapi get-resources --region "$region" \
  --resource-type-filters elasticloadbalancing:loadbalancer \
  --tag-filters "Key=elbv2.k8s.aws/cluster,Values=$cluster" \
  --query 'ResourceTagMappingList[].ResourceARN' --output text)
[ -z "$lbs" ] || fail "load balancers of the LB controller are still there (delete them, then run this again): $lbs"
instances=$(karpenter_instances)
[ -z "$instances" ] || fail "Karpenter instances are still running (terminate them, then run this again): $instances"
# Only OUR volumes (the EBS CSI driver puts Project and Owner on them, see the addon settings), so in a
# shared AWS account nobody else's volumes are listed
volumes=$(aws ec2 describe-volumes --region "$region" \
  --filters "Name=tag:Project,Values=$project" "Name=tag:Owner,Values=$owner" "Name=status,Values=available" \
  --query 'Volumes[].VolumeId' --output text)
[ -z "$volumes" ] || warn "unattached volumes of $project (billed, check and delete them): $volumes"
info "no load balancers, no Karpenter instances"

# ---------- 6. infra ----------
if [ "$bucket_exists" = true ]; then
  log "6. terraform destroy: infra (~15 minutes)"
  tf infra init -input=false -reconfigure -backend-config=backend.hcl > /dev/null
  tf infra destroy -input=false -auto-approve
else
  log "6. infra: state bucket not found, skipped"
fi

# ---------- 7. bootstrap: the state bucket ----------
# prevent_destroy cannot take a variable, and the code must not be edited. An override file can change
# lifecycle arguments, so a temporary one turns the protection off and lets Terraform empty the bucket
# (force_destroy deletes every object VERSION too). The trap removes it even if a step fails.
tf bootstrap init -input=false > /dev/null
if tf bootstrap state list 2> /dev/null | grep -qx 'aws_s3_bucket.tfstate'; then
  log "7. terraform destroy: bootstrap (state bucket)"
  # shellcheck disable=SC2064 # expand the path now
  trap "rm -f '$TEARDOWN_OVERRIDE'" EXIT
  cat > "$TEARDOWN_OVERRIDE" << 'EOF2'
# Temporary, written and deleted by scripts/teardown.sh: allows destroying the state bucket.
resource "aws_s3_bucket" "tfstate" {
  force_destroy = true
  lifecycle {
    prevent_destroy = false
  }
}
EOF2
  tf bootstrap apply -input=false -auto-approve -target=aws_s3_bucket.tfstate # force_destroy into the state
  tf bootstrap destroy -input=false -auto-approve
  rm -f "$TEARDOWN_OVERRIDE"
else
  log "7. bootstrap: no state bucket in the state, skipped"
fi

# ---------- 8. Local files ----------
log "8. Local files"
cluster_arn="arn:aws:eks:$region:$account:cluster/$cluster"
kubectl config delete-context "$cluster" > /dev/null 2>&1 || true
kubectl config delete-cluster "$cluster_arn" > /dev/null 2>&1 || true
kubectl config delete-user "$cluster_arn" > /dev/null 2>&1 || true
info "kubeconfig entries of $cluster removed"
for root in infra platform; do
  cp "$TF_DIR/$root/backend_override.tf.example" "$TF_DIR/$root/backend_override.tf"
done
info "backend_override.tf copied back in infra and platform: local mode (plans only)."
info "backend.hcl stays: the bucket name is deterministic, the next apply-all.sh creates the same bucket."
info "Before a local plan: terraform init -reconfigure (in terraform/infra or terraform/platform)."

# ---------- 9. Report ----------
log "9. Anything still tagged Project=$project, Owner=$owner in $region"
left=$(aws resourcegroupstaggingapi get-resources --region "$region" \
  --tag-filters "Key=Project,Values=$project" "Key=Owner,Values=$owner" \
  --query 'ResourceTagMappingList[].ResourceARN' --output text)
if [ -z "$left" ]; then
  info "nothing"
else
  # The tagging API can still list a resource for a while after it was deleted: check these in the console
  warn "still listed (may be deleted ones, the tagging API lags):"
  tr '\t' '\n' <<< "$left" | sed 's/^/    /'
fi
log "Teardown done in $(elapsed)"
