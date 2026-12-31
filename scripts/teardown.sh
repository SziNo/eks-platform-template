#!/usr/bin/env bash
# ==========================================================================================
# Destroy the whole environment, including what is NOT in the Terraform state.
# The order matters: what a controller created must be deleted while that controller still runs.
#
#   1. GitHub CI off (CI_AWS_ENABLED=false, secrets deleted)
#   2. Argo CD applications deleted     -> (if GitOps is on) Argo CD deletes what it deployed, and cannot recreate it
#      project namespaces deleted       -> PVCs (EBS CSI deletes the volumes), LoadBalancer Services
#                                          and routes (the LB controller deletes the load balancers)
#  2b. terraform destroy app           -> (only if a project's terraform/app has a state) the project's AWS parts,
#                                          while what they read still exists: the cluster, the Gateway's NLB, the
#                                          VPC. After step 2 (with GitOps the app's namespace is Argo CD's, so its
#                                          Applications go first), before step 4, which deletes the NLB
#   3. Karpenter NodePools deleted      -> wait until Karpenter has terminated its EC2 instances (md 13.4)
#   4. Gateways deleted                 -> Envoy removes its LoadBalancer Service, the LB controller deletes the
#                                          NLB AND its security groups: wait until all of them are gone
#   5. terraform destroy platform       -> the LB controller itself goes only now
#   6. leftover check                   -> load balancers / Karpenter instances / LB controller security groups
#                                          would block the VPC delete (security groups: deleted here)
#   7. terraform destroy infra          -> meanwhile, the VPC CNI's network interfaces that a terminated node left
#                                          behind (unattached, "aws-K8S-...") are deleted: they block the subnets;
#                                          then EKS's own cluster security group, if such an interface kept EKS from
#                                          deleting it with the cluster: it blocks the VPC
#   8. bootstrap: prevent_destroy switched off by a temporary override file, then destroy (bucket emptied)
#   9. local: kubeconfig entry removed, backend_override.tf copied back (local mode again, backend.hcl stays)
#  10. report: what still costs money (instances, volumes, NAT gateways, Elastic IPs, load balancers)
#
# ONE confirmation at the start (type the project name), then it runs on its own (~20-25 minutes; more with an app
# root: an RDS instance or a CloudFront VPC origin is slow to delete).
# Safe to run again after a failure: every step skips what is already gone.
#
# Usage:  ./scripts/teardown.sh
# ==========================================================================================
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

BOOTSTRAP="$TF_DIR/bootstrap"
# monitoring (phase 8): its PVCs are deleted when Terraform deletes the namespace, while the EBS CSI driver
# still runs; step 6 waits until their volumes are gone.
# argocd (phase 9): Terraform deletes it in step 5; its applications are deleted at the start of step 2.
# The same list (+ argocd) is the AppProject's deny list: terraform/platform/modules/gitops/apps.tf
# external-secrets: installed by a project's app root (if any); its own destroy removes it in step 2b.
KEEP_NAMESPACES="default kube-system kube-public kube-node-lease gateway envoy-gateway-system monitoring argocd external-secrets"
TEARDOWN_OVERRIDE="$BOOTSTRAP/zz_teardown_override.tf" # *_override.tf: git-ignored

require_tools terraform aws kubectl jq git
require_aws

project=$(tfvar "$BOOTSTRAP/terraform.tfvars" project_name)
owner=$(tfvar "$BOOTSTRAP/terraform.tfvars" owner)
region=$(tfvar "$BOOTSTRAP/terraform.tfvars" region)
account=$(aws sts get-caller-identity --query Account --output text)
cluster=$(tf infra output -raw cluster_name 2> /dev/null || echo "$project-eks") # infra main.tf: <project>-eks

# What the LB controller created for THIS cluster: it tags it elbv2.k8s.aws/cluster=<cluster>. Not the tagging
# API: that one still lists deleted resources for minutes, and a wait loop on it would never end.
lbc_load_balancers() {
  local arns
  # shellcheck disable=SC2016 # the backticks are a JMESPath literal, not a shell expansion
  arns=$(aws elbv2 describe-load-balancers --region "$region" \
    --query 'LoadBalancers[?starts_with(LoadBalancerName, `k8s-`)].LoadBalancerArn' --output text)
  [ -n "$arns" ] || return 0
  # One ARN at a time: a load balancer deleted between the two calls (exactly what the wait loop waits for) makes
  # describe-tags fail with LoadBalancerNotFound; one at a time, that one is simply gone, the others still checked.
  local arn
  for arn in $arns; do
    aws elbv2 describe-tags --region "$region" --resource-arns "$arn" \
      --query "TagDescriptions[?Tags[?Key=='elbv2.k8s.aws/cluster' && Value=='$cluster']].ResourceArn" \
      --output text 2> /dev/null || true
  done
}
lbc_security_groups() {
  aws ec2 describe-security-groups --region "$region" --filters "Name=tag:elbv2.k8s.aws/cluster,Values=$cluster" \
    --query 'SecurityGroups[].GroupId' --output text
}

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

# The state bucket: every destroy below needs it (the app root's state too). Looked up once, here.
bucket_exists=false
if [ -f "$TF_DIR/infra/backend.hcl" ]; then
  bucket=$(tfvar "$TF_DIR/infra/backend.hcl" bucket)
  aws s3api head-bucket --bucket "$bucket" > /dev/null 2>&1 && bucket_exists=true
fi

cluster_exists=false
aws eks describe-cluster --name "$cluster" --region "$region" > /dev/null 2>&1 && cluster_exists=true

if [ "$cluster_exists" = true ]; then
  aws eks update-kubeconfig --name "$cluster" --region "$region" --alias "$cluster" > /dev/null

  # ---------- 2. Project namespaces: while the EBS CSI driver and the LB controller still run ----------
  log "2. Project namespaces (PVCs, load balancers, routes)"
  # GitOps (phase 9): Argo CD would recreate the namespaces deleted below (selfHeal), so its applications go first.
  # Deleting the ApplicationSet deletes its Applications; their finalizer makes Argo CD delete what they deployed.
  # This needs a RUNNING Argo CD: after step 5 nobody could remove the finalizers.
  if kubectl get crd applicationsets.argoproj.io > /dev/null 2>&1; then
    info "Argo CD: deleting the ApplicationSets and Applications (and what they deployed)"
    kubectl delete applicationsets.argoproj.io --all --all-namespaces --wait=false
    kubectl delete applications.argoproj.io --all --all-namespaces --wait=false # also any made by hand
    # Normally gone in seconds. One that stays has a finalizer Argo CD does not act on (live test 2: the name
    # from before Argo CD 3 is ignored, the Application stays "Deleting" forever). Its finalizers are removed:
    # the namespaces below are deleted anyway, together with what the Application deployed.
    if ! kubectl wait applications.argoproj.io --all --all-namespaces --for=delete --timeout=3m > /dev/null 2>&1; then
      for app in $(kubectl get applications.argoproj.io --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{end}'); do
        warn "Argo CD did not delete the Application $app in 3 minutes: removing its finalizers (check the finalizer name, notes: live test 2)"
        kubectl -n "${app%%/*}" patch applications.argoproj.io "${app#*/}" --type merge -p '{"metadata":{"finalizers":null}}'
      done
    fi
  fi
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

  # ---------- 2b. app: a project's own AWS parts, before anything they read is deleted ----------
  # An app root usually READS the cluster, the Gateway's NLB and the VPC (data sources), and builds on them (the
  # projects so far: RDS in the private subnets, a CloudFront VPC origin on the NLB, Pod Identity associations, the
  # External Secrets operator). So it goes before the Gateways (step 4):
  #   - its data sources must still find the cluster and the NLB, or its destroy cannot even plan;
  #   - an RDS instance or a VPC origin's network interfaces would block the VPC delete (step 7).
  app_has_state=false
  if [ -f "$TF_DIR/app/backend.hcl" ] && [ "$bucket_exists" = true ]; then
    tf app init -input=false -reconfigure -backend-config=backend.hcl > /dev/null
    [ -n "$(tf app state list 2> /dev/null)" ] && app_has_state=true
  fi
  if [ "$app_has_state" = true ]; then
    log "2b. terraform destroy: app (the project's own AWS parts)"
    tf app destroy -input=false -auto-approve
  else
    log "2b. app: no state (or no app root), skipped"
  fi

  # ---------- 3. Karpenter: its nodes are not in the state ----------
  if kubectl get nodepools > /dev/null 2>&1; then
    log "3. Karpenter: NodePools deleted, waiting for its EC2 instances to terminate"
    kubectl delete nodepools --all --timeout=10m
  else
    log "3. Karpenter: not installed, skipped"
  fi

  # ---------- 4. Gateways: while the LB controller still runs ----------
  # Live test 2026-12-14: the platform destroy removed the LB controller right after the NLB, before it had
  # deleted the NLB's security groups. They stayed in the VPC, and the VPC delete waited until they were
  # deleted by hand. Deleting the Gateway (not the Service: Envoy would recreate it) lets the controllers
  # clean up in order: Envoy deletes its LoadBalancer Service, the LB controller the NLB and the security groups.
  if kubectl get crd gateways.gateway.networking.k8s.io > /dev/null 2>&1; then
    log "4. Gateways deleted, waiting for the LB controller to delete the load balancers and security groups"
    kubectl delete gateways.gateway.networking.k8s.io --all --all-namespaces --timeout=5m
    for _ in $(seq 1 40); do # up to 10 minutes: the NLB's network interfaces are released slowly
      [ -z "$(lbc_load_balancers)$(lbc_security_groups)" ] && break
      sleep 15
    done
  else
    log "4. Gateway API not installed, skipped"
  fi
else
  # Without the cluster the app root's data sources cannot plan a destroy; its RDS and VPC origin would then
  # block the VPC delete. Stop here instead of failing 20 minutes later in step 7.
  if [ -f "$TF_DIR/app/backend.hcl" ] && [ "$bucket_exists" = true ]; then
    tf app init -input=false -reconfigure -backend-config=backend.hcl > /dev/null
    [ -z "$(tf app state list 2> /dev/null)" ] \
      || fail "terraform/app still has resources, but the cluster is gone: its data sources cannot plan a destroy (delete them by hand, then run this again)"
  fi
  log "2-4. Cluster $cluster not found: in-cluster cleanup skipped"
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

# ---------- 5. platform ----------
if [ "$cluster_exists" = true ] && [ "$bucket_exists" = true ]; then
  log "5. terraform destroy: platform"
  tf platform init -input=false -reconfigure -backend-config=backend.hcl > /dev/null
  tf platform destroy -input=false -auto-approve
else
  log "5. platform: cluster or state bucket not found, skipped"
fi

# ---------- 6. Leftovers that would block the VPC delete ----------
log "6. Leftover check"
lbs=$(lbc_load_balancers)
[ -z "$lbs" ] || fail "load balancers of the LB controller are still there (delete them, then run this again): $lbs"
instances=$(karpenter_instances)
[ -z "$instances" ] || fail "Karpenter instances are still running (terminate them, then run this again): $instances"
# Only OUR volumes (the EBS CSI driver puts Project and Owner on them, see the addon settings), so in a
# shared AWS account nobody else's volumes are listed
# The EBS CSI driver deletes a volume a few seconds AFTER its PVC is gone (e.g. Prometheus and Loki, when
# Terraform deleted the monitoring namespace): wait for that, so only real leftovers are reported
volumes=""
for _ in $(seq 1 12); do # up to 3 minutes
  volumes=$(aws ec2 describe-volumes --region "$region" \
    --filters "Name=tag:Project,Values=$project" "Name=tag:Owner,Values=$owner" "Name=status,Values=available,deleting" \
    --query 'Volumes[].VolumeId' --output text)
  [ -z "$volumes" ] && break
  sleep 15
done
[ -z "$volumes" ] || warn "unattached volumes of $project (billed, check and delete them): $volumes"
info "no load balancers, no Karpenter instances"

# Security groups of the LB controller: normally gone after step 4. After an interrupted run (or if the
# controller was already gone) we delete them: the tag says they belong to THIS cluster, nobody else's.
# A security group can be deleted only when no network interface uses it any more: retry for a while.
for sg in $(lbc_security_groups); do
  for _ in $(seq 1 20); do # up to 5 minutes per security group
    aws ec2 delete-security-group --region "$region" --group-id "$sg" > /dev/null 2>&1 && break
    sleep 15
  done
done
sgs=$(lbc_security_groups)
[ -z "$sgs" ] || fail "security groups of the LB controller are still in use, the VPC cannot be deleted: $sgs"
info "no security groups of the LB controller"

# ---------- 7. infra ----------
# cni_leftovers: the network interfaces the VPC CNI (aws-node) made for a node and could not give back, because the
# node was gone first: unattached ("available"), described "aws-K8S-<instance>", in THIS project's VPC only. They keep
# a subnet from being deleted, and Terraform waits 20 minutes on it (Dishpatch, 2026-12-31: one such interface after
# the system node group's destroy). Nothing else matches: not another project's VPC, not an attached interface.
cni_leftovers() {
  local vpc
  for vpc in $(aws ec2 describe-vpcs --region "$region" --filters "Name=tag:Project,Values=$project" \
    --query 'Vpcs[].VpcId' --output text 2> /dev/null); do
    aws ec2 describe-network-interfaces --region "$region" --filters "Name=vpc-id,Values=$vpc" \
      "Name=status,Values=available" "Name=description,Values=aws-K8S-*" \
      --query 'NetworkInterfaces[].NetworkInterfaceId' --output text 2> /dev/null
  done
}
if [ "$bucket_exists" = true ]; then
  log "7. terraform destroy: infra (~15 minutes)"
  tf infra init -input=false -reconfigure -backend-config=backend.hcl > /dev/null
  # While Terraform destroys the nodes and then the subnets, a watcher deletes the CNI's left-behind interfaces, and
  # EKS's cluster security group (eks-cluster-sg-<cluster>-<n>) that EKS could not delete with the cluster while such
  # an interface still used it (Dishpatch, 2026-12-31: it kept the VPC). The group goes only once nothing uses it, and
  # only after the cluster is gone (its describe fails), so a running cluster's group is never touched.
  (
    while sleep 30; do
      for eni in $(cni_leftovers); do
        aws ec2 delete-network-interface --region "$region" --network-interface-id "$eni" > /dev/null 2>&1 \
          && info "a network interface the VPC CNI left behind was deleted: $eni"
      done
      if ! aws eks describe-cluster --region "$region" --name "$cluster" > /dev/null 2>&1; then
        for sg in $(aws ec2 describe-security-groups --region "$region" \
          --filters "Name=group-name,Values=eks-cluster-sg-$cluster-*" \
          --query 'SecurityGroups[].GroupId' --output text 2> /dev/null); do
          aws ec2 delete-security-group --region "$region" --group-id "$sg" > /dev/null 2>&1 \
            && info "EKS's cluster security group, left with the cluster, was deleted: $sg"
        done
      fi
    done
  ) &
  watcher=$!
  status=0
  tf infra destroy -input=false -auto-approve || status=$?
  kill "$watcher" 2> /dev/null || true
  [ "$status" -eq 0 ] || fail "terraform destroy infra failed: run this script again (it skips what is gone)"
else
  log "7. infra: state bucket not found, skipped"
fi

# ---------- 8. bootstrap: the state bucket ----------
# prevent_destroy cannot take a variable, and the code must not be edited. An override file can change
# lifecycle arguments, so a temporary one turns the protection off and lets Terraform empty the bucket
# (force_destroy deletes every object VERSION too). The trap removes it even if a step fails.
tf bootstrap init -input=false > /dev/null
if tf bootstrap state list 2> /dev/null | grep -qx 'aws_s3_bucket.tfstate'; then
  log "8. terraform destroy: bootstrap (state bucket)"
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
  log "8. bootstrap: no state bucket in the state, skipped"
fi

# ---------- 9. Local files ----------
log "9. Local files"
cluster_arn="arn:aws:eks:$region:$account:cluster/$cluster"
kubectl config delete-context "$cluster" > /dev/null 2>&1 || true
kubectl config delete-cluster "$cluster_arn" > /dev/null 2>&1 || true
kubectl config delete-user "$cluster_arn" > /dev/null 2>&1 || true
info "kubeconfig entries of $cluster removed"
for root in infra platform app; do
  [ -f "$TF_DIR/$root/backend_override.tf.example" ] || continue # app: only in a project repository
  cp "$TF_DIR/$root/backend_override.tf.example" "$TF_DIR/$root/backend_override.tf"
done
info "backend_override.tf copied back (infra, platform, app if it exists): local mode (plans only)."
info "backend.hcl stays: the bucket name is deterministic, the next apply-all.sh creates the same bucket."
info "Before a local plan: terraform init -reconfigure (in terraform/infra or terraform/platform)."

# ---------- 10. Report: what would still cost money ----------
# Exact checks first (the tagging API below lags: it still lists resources deleted minutes ago).
# EC2 instances by eks:cluster-name too: EKS puts it on every node, so they are found even without our tags.
log "10. What still costs money in $region"
leftovers=0
report() { # report <what> <ids>
  # Empty, or "None": the AWS CLI's text output for a query that found nothing (a list that is absent). Both mean
  # "nothing left" (the helpdesk project's live test warned about "None").
  if [ -z "$2" ] || [ "$2" = "None" ]; then return 0; fi
  warn "$1 still there: $2"
  leftovers=1
}
active='Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down'
report "EC2 instances (Project tag)" "$(aws ec2 describe-instances --region "$region" --filters "Name=tag:Project,Values=$project" "$active" \
  --query 'Reservations[].Instances[].InstanceId' --output text)"
report "EC2 instances (eks:cluster-name)" "$(aws ec2 describe-instances --region "$region" --filters "Name=tag:eks:cluster-name,Values=$cluster" "$active" \
  --query 'Reservations[].Instances[].InstanceId' --output text)"
report "EBS volumes" "$(aws ec2 describe-volumes --region "$region" --filters "Name=tag:Project,Values=$project" \
  --query 'Volumes[].VolumeId' --output text)"
report "NAT gateways" "$(aws ec2 describe-nat-gateways --region "$region" --filter "Name=tag:Project,Values=$project" \
  "Name=state,Values=pending,available,deleting" --query 'NatGateways[].NatGatewayId' --output text)"
report "Elastic IPs" "$(aws ec2 describe-addresses --region "$region" --filters "Name=tag:Project,Values=$project" \
  --query 'Addresses[].AllocationId' --output text)"
report "load balancers" "$(lbc_load_balancers)"
# What the projects so far had in their app roots, by the names they used (<project>-..., <project>/...): empty
# without an app root. A project with other parts adds its own lines here.
report "RDS instances" "$(aws rds describe-db-instances --region "$region" \
  --query "DBInstances[?starts_with(DBInstanceIdentifier, '$project-')].DBInstanceIdentifier" --output text)"
report "CloudFront distributions" "$(aws cloudfront list-distributions \
  --query "DistributionList.Items[?starts_with(Comment, '$project:')].Id" --output text)"
report "Secrets Manager secrets" "$(aws secretsmanager list-secrets --region "$region" \
  --filters "Key=name,Values=$project/" --query 'SecretList[].Name' --output text)"
report "EKS cluster" "$(aws eks list-clusters --region "$region" --query "clusters[?@=='$cluster']" --output text)"
[ "$leftovers" = 0 ] && info "nothing that costs money"

# The cost guardian's own resources (Component=cost-guardian) are left out: they stay on purpose
left=$(aws resourcegroupstaggingapi get-resources --region "$region" \
  --tag-filters "Key=Project,Values=$project" "Key=Owner,Values=$owner" --output json \
  | jq -r '.ResourceTagMappingList[] | select(any(.Tags[]; .Key == "Component" and .Value == "cost-guardian") | not) | .ResourceARN')
if [ -n "$left" ]; then
  # Usually deleted ones: the tagging API forgets them only after a while (up to an hour)
  info "the tagging API still lists $(wc -l <<< "$left") resource(s) (usually already deleted, checked above):"
  while IFS= read -r arn; do info "    $arn"; done <<< "$left"
fi
if cost_guardian_installed; then
  info "the cost guardian still runs (a few cents a month); done for longer? ./scripts/cost-guardian.sh destroy"
fi
log "Teardown done in $(elapsed)"