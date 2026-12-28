#!/usr/bin/env bash
# ==========================================================================================
# What the environment costs while it runs, from the switches in the tfvars: before a build, or to compare settings.
# apply-all.sh shows it before it asks. Nothing is created, AWS is not asked: the prices are below.
#
# Prices: eu-west-1, measured from the bill of live test 2 (Cost Explorer by usage type, 2026-12-17):
# cost / quantity for each usage type. Spot: what was paid that day (it moves a little every hour).
# Not counted: your apps' traffic, data to the internet, CloudWatch logs (the control plane logs fit in the free tier).
# A load test adds traffic between the zones (DataTransfer-Regional-Bytes): 0.09 USD in the third project's live test.
#
# Checked against the third project's bill (Cost Explorer, 2026-12-27, eu-west-1 + global): 1.33 USD for a cluster
# that lived 2.2 hours with one app node and a load test: 0.40 an hour without the images (estimate: 0.41), plus
# 0.44 for 9.2 GB of images through the NAT (the load test's extra nodes pulled them too).
#
# Usage:  ./scripts/cost-estimate.sh                  the platform as the tfvars describe it
#         ./scripts/cost-estimate.sh --app-nodes 2    plus 2 Karpenter nodes for the project's own apps
# ==========================================================================================
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

app_nodes=0
while [ $# -gt 0 ]; do
  case "$1" in
    --app-nodes) app_nodes="${2:-}"; shift 2 ;;
    -h | --help) sed -n '3,11p' "$0" | cut -c3-; exit 0 ;;
    *) fail "unknown argument: $1 (see --help)" ;;
  esac
done
[[ "$app_nodes" =~ ^[0-9]+$ ]] || fail "--app-nodes needs a whole number"

# ---------- Prices (USD, eu-west-1) and sizes ----------
PRICE_EKS_HOUR=0.10         # EKS-Hours:perCluster
PRICE_SYSTEM_NODE_HOUR=0.0456 # BoxUsage:t3.medium (the system node group, on-demand)
PRICE_NAT_HOUR=0.048        # NatGateway-Hours (a started hour is billed in full)
PRICE_NAT_GB=0.048          # NatGateway-Bytes
PRICE_IPV4_HOUR=0.005       # PublicIPv4:InUseAddress: every NAT gateway, a public NLB in every zone (not an internal one)
PRICE_NLB_HOUR=0.0252       # LoadBalancerUsage (an idle NLB uses no LCUs)
PRICE_GP3_GB_MONTH=0.088    # EBS:VolumeUsage.gp3
PRICE_SPOT_NODE_HOUR=0.034  # SpotUsage: c5.large 0.040, t8i.medium 0.028 (what Karpenter picked)
NODE_DISK_GB=24             # Bottlerocket: ~4 GB OS + 20 GB data volume per node
HOURS_PER_MONTH=730
BUILD_NAT_GB="4-9"          # images through the NAT per build (live test 2: 9.1 GB; the third project: 9.2 GB with a load test)

INFRA_VARS="$TF_DIR/infra/terraform.tfvars"
PLATFORM_VARS="$TF_DIR/platform/terraform.tfvars"
for file in "$INFRA_VARS" "$PLATFORM_VARS"; do
  [ -f "$file" ] || fail "$file not found: copy terraform.tfvars.example and fill it in"
done

# ---------- The switches ----------
region=$(tfvar "$INFRA_VARS" region)
az_count=$(tfvar_raw "$INFRA_VARS" az_count)
single_nat=$(tfvar_raw "$INFRA_VARS" single_nat_gateway)
system_nodes=$(tfvar_raw "$INFRA_VARS" desired_size)
system_type=$(grep -oE 'instance_types[[:space:]]*=[[:space:]]*\[[^]]*\]' "$INFRA_VARS" | grep -oE '"[^"]+"' | head -n 1 | tr -d '"')
karpenter=$(tfvar_raw "$PLATFORM_VARS" enable_karpenter)
observability=$(tfvar_raw "$PLATFORM_VARS" enable_observability)
gitops=$(tfvar_raw "$PLATFORM_VARS" enable_gitops)
prometheus_gi=$(tfvar_raw "$PLATFORM_VARS" prometheus_volume_gi)
# gateway.scheme: an internal NLB gets no public IPv4 (a project that reaches it through CloudFront's VPC origin)
gateway_internal=false
grep -Eq '^[[:space:]]*scheme[[:space:]]*=[[:space:]]*"internal"' "$PLATFORM_VARS" && gateway_internal=true
loki_gi=$(tfvar_raw "$PLATFORM_VARS" loki_volume_gi)

[ "$single_nat" = "true" ] && nat_count=1 || nat_count=${az_count:-3}
[ "$karpenter" = "true" ] || app_nodes=0 # without Karpenter the apps run on the system nodes
[ "$region" = "eu-west-1" ] || warn "the prices are from eu-west-1; $region differs a little (usually by a few percent)"
[ "${system_type:-t3.medium}" = "t3.medium" ] || warn "the price is for t3.medium system nodes, the tfvars ask for $system_type"

# The optional stacks run on Karpenter nodes (spot). By their requests (CPU, memory, max 17 pods per medium node):
# one stack fits on one node, the two together need two (live test 2: c5.large + t8i.medium).
stack_nodes=0
[ "$observability" = "true" ] && stack_nodes=$((stack_nodes + 1))
[ "$gitops" = "true" ] && stack_nodes=$((stack_nodes + 1))
volumes_gi=0
[ "$observability" = "true" ] && volumes_gi=$(( ${prometheus_gi:-10} + ${loki_gi:-10} ))

# ---------- The estimate ----------
# Each line: label, USD per hour; awk does the decimals (bash has none)
awk -v nodes="${system_nodes:-2}" -v zones="${az_count:-3}" -v nat="$nat_count" -v stack="$stack_nodes" -v apps="$app_nodes" \
  -v vol="$volumes_gi" -v internal="$gateway_internal" -v obs="$observability" -v gitops="$gitops" -v karpenter="$karpenter" \
  -v eks="$PRICE_EKS_HOUR" -v sys="$PRICE_SYSTEM_NODE_HOUR" -v nath="$PRICE_NAT_HOUR" -v natgb="$PRICE_NAT_GB" \
  -v ip="$PRICE_IPV4_HOUR" -v nlb="$PRICE_NLB_HOUR" -v gp3="$PRICE_GP3_GB_MONTH" -v spot="$PRICE_SPOT_NODE_HOUR" \
  -v disk="$NODE_DISK_GB" -v month="$HOURS_PER_MONTH" -v build="$BUILD_NAT_GB" '
function line(label, usd) { printf "    %-52s %6.3f USD/h\n", label, usd; total += usd }
BEGIN {
  gb_hour = gp3 / month                     # one GB of gp3 for one hour
  line("EKS control plane", eks)
  line(sprintf("system nodes: %d x t3.medium + disks", nodes), nodes * (sys + disk * gb_hour))
  if (internal == "true") line("Gateway: internal NLB (no public IPv4)", nlb)
  else line(sprintf("Gateway: NLB + %d public IPv4 (one per zone)", zones), nlb + zones * ip)
  line(sprintf("NAT gateways: %d (+ their public IPv4)", nat), nat * (nath + ip))
  if (karpenter == "true") {
    label = "Karpenter: no nodes without a workload"
    if (stack > 0) label = sprintf("Karpenter: %d spot node(s) for %s", stack, \
      (obs == "true" && gitops == "true") ? "observability + GitOps" : (obs == "true" ? "observability" : "GitOps"))
    line(label, stack * (spot + disk * gb_hour))
  }
  if (vol > 0) line(sprintf("observability volumes: %d GB gp3", vol), vol * gb_hour)
  if (apps > 0) line(sprintf("your apps: %d spot node(s) (--app-nodes)", apps), apps * (spot + disk * gb_hour))
  printf "    %-52s %6.3f USD/h\n", "TOTAL while it runs", total
  printf "    %-52s %6.2f USD\n", "left running for a day", total * 24
  split(build, gb, "-")
  printf "    %-52s %.2f-%.2f USD\n", "once per build: images via the NAT (" build " GB)", gb[1] * natgb, gb[2] * natgb
}'
