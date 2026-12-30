#!/usr/bin/env bash
# ==========================================================================================
# Does the platform work? A test without any project, after ./scripts/apply-all.sh.
# Everything is created in temporary namespaces and deleted at the end (also after a failure).
#
#   1. traffic:   HTTPRoute -> public Gateway -> Envoy -> NLB (LB controller) -> pod       (md 13.5)
#   2. isolation: a namespace WITHOUT gateway-access=true cannot attach a route            (md 13.6)
#   3. storage:   PVC -> gp3 StorageClass -> EBS CSI driver (its Pod Identity role) -> pod (md 9.6)
#   4. Karpenter: a pod that may only run on a Karpenter node -> a new EC2 node           (md 13.4)
#   5. access:    you are cluster admin; a ServiceAccount without RBAC can do nothing    (md 7, 12)
#   6. metrics:   metrics-server answers: kubectl top nodes (what the HPA scales on)      (md 9.6)
#   7. observability (only if enable_observability): Prometheus scrapes, Loki has logs, Grafana is up
#   8. GitOps (only if enable_gitops): Argo CD answers, its ApplicationSet reads the repo
#
# Usage:  ./scripts/smoke-test.sh                    # all tests
#         ./scripts/smoke-test.sh --skip-karpenter   # without test 4 (no extra EC2 node)
# The Karpenter node is removed by Karpenter a few minutes after the test (consolidation, empty node).
# ==========================================================================================
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

NS="smoke"                # gets gateway-access=true
NS_DENIED="smoke-denied"  # does not
HOST="smoke.example"      # .example: a reserved test domain (RFC 2606); curl sends it in the Host header
# Public images from ECR Public (no Docker Hub rate limit), pinned by digest: the digest decides what is
# pulled, the tag only shows which version it is. Update both together:
#   docker run --rm <image>:<moving tag> nginx -v            (or: busybox | head -n 1)   -> the version
#   docker buildx imagetools inspect <image>:<moving tag> | grep -m1 '^Digest'          -> the digest
IMAGE_WEB="public.ecr.aws/nginx/nginx:1.30.9-alpine@sha256:4707e485f8eeab13417ab3204bd04dcfd4e512bfec1ef2d61d60a51ec66f705b"
IMAGE_TOOLS="public.ecr.aws/docker/library/busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662"

skip_karpenter=false
case "${1:-}" in
  "") ;;
  --skip-karpenter) skip_karpenter=true ;;
  *) fail "unknown argument: $1 (only --skip-karpenter is allowed)" ;;
esac

require_tools kubectl curl git
kubectl get nodes > /dev/null 2>&1 || fail "kubectl cannot reach the cluster (kubeconfig? your IP in public_access_cidrs?)"

results=()
failed=0
pass()     { results+=("PASS  $1"); info "PASS: $1"; }
fail_test() { results+=("FAIL  $1"); warn "FAIL: $1"; failed=1; }

# Always clean up, also when a test fails or you press Ctrl+C. Deleting the namespace deletes everything
# in it; the PVC's EBS volume is deleted by the EBS CSI driver (reclaimPolicy: Delete).
# shellcheck disable=SC2317,SC2329 # called by the trap below (SC2317: the same check in shellcheck before 0.10)
cleanup() {
  log "Cleanup"
  kubectl delete namespace "$NS" "$NS_DENIED" --ignore-not-found --wait=false > /dev/null || true
  info "namespaces $NS and $NS_DENIED are being deleted"
}
trap cleanup EXIT

gateway=$(kubectl -n gateway get gateway -o jsonpath='{.items[0].metadata.name}')
address=$(kubectl -n gateway get gateway "$gateway" -o jsonpath='{.status.addresses[0].value}')
[ -n "$address" ] || fail "the Gateway has no address yet"
scheme=$(gateway_scheme "$gateway")

# http_code <host>: the HTTP status of http://$address/ with that Host header. An internet-facing NLB is called from
# here; an internal one has private addresses only, reachable only inside the VPC, so it is called from a short-lived
# pod in the test namespace (busybox wget). Both give up after 10 seconds: an address that does not answer must not
# hold the loop for minutes (the Dishpatch live session, 2026-12-30: curl from a laptop to an internal NLB hung).
http_code() {
  if [ "$scheme" = "internal" ]; then
    kubectl -n "$NS" run "probe-$RANDOM" --rm -i --quiet --restart=Never --image="$IMAGE_TOOLS" \
      --overrides='{"spec":{"terminationGracePeriodSeconds":0}}' -- \
      wget -S -T 10 -O /dev/null --header "Host: $1" "http://$address/" 2>&1 |
      grep -oE 'HTTP/1\.[01] [0-9]{3}' | tail -n 1 | cut -d ' ' -f 2 || true
  else
    curl -s --max-time 10 -o /dev/null -w '%{http_code}' -H "Host: $1" "http://$address/" || true
  fi
}

log "Test namespaces"
kubectl create namespace "$NS"
kubectl label namespace "$NS" gateway-access=true
kubectl create namespace "$NS_DENIED"

# ---------- 1. Traffic through the Gateway ----------
log "1. Traffic: http://$address with Host: $HOST ($scheme NLB$([ "$scheme" = internal ] && echo ', called from a pod'))"
kubectl apply -n "$NS" -f - << EOF2
apiVersion: apps/v1
kind: Deployment
metadata: { name: web }
spec:
  replicas: 1
  selector: { matchLabels: { app: web } }
  template:
    metadata: { labels: { app: web } }
    spec:
      containers:
        - name: web
          image: $IMAGE_WEB
          ports: [ { containerPort: 80 } ]
          resources: { requests: { cpu: 50m, memory: 32Mi } }
---
apiVersion: v1
kind: Service
metadata: { name: web }
spec:
  selector: { app: web }
  ports: [ { port: 80, targetPort: 80 } ]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: web }
spec:
  parentRefs: [ { name: $gateway, namespace: gateway } ]
  hostnames: [ "$HOST" ]
  rules:
    - backendRefs: [ { name: web, port: 80 } ]
EOF2
kubectl -n "$NS" rollout status deployment/web --timeout=5m

code=""
for _ in $(seq 1 30); do # up to 5 minutes: route config, NLB targets, DNS
  code=$(http_code "$HOST")
  [ "$code" = "200" ] && break
  sleep 10
done
if [ "$code" = "200" ]; then pass "traffic through the Gateway (HTTP 200)"; else fail_test "traffic through the Gateway (last HTTP code: ${code:-none})"; fi

# ---------- 2. A namespace without the label cannot attach a route ----------
log "2. Isolation: HTTPRoute from $NS_DENIED (no gateway-access label)"
kubectl apply -n "$NS_DENIED" -f - << EOF2
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: denied }
spec:
  parentRefs: [ { name: $gateway, namespace: gateway } ]
  hostnames: [ "denied.example" ]
  rules:
    - backendRefs: [ { name: nothing, port: 80 } ]
EOF2
accepted=""
for _ in $(seq 1 12); do # up to 1 minute for the Gateway controller to write the status
  accepted=$(kubectl -n "$NS_DENIED" get httproute denied \
    -o jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].status}' 2> /dev/null || true)
  [ -n "$accepted" ] && break
  sleep 5
done
if [ "$accepted" = "False" ]; then pass "route from an unlabeled namespace refused (Accepted=False)"; else fail_test "route from an unlabeled namespace: Accepted=${accepted:-no status}"; fi

# ---------- 3. Storage: PVC on gp3 ----------
log "3. Storage: PVC (default StorageClass) + a pod that writes to it"
kubectl apply -n "$NS" -f - << EOF2
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: data }
spec:
  accessModes: [ ReadWriteOnce ]
  resources: { requests: { storage: 1Gi } }
---
apiVersion: v1
kind: Pod
metadata: { name: storage-probe }
spec:
  restartPolicy: Never
  containers:
    - name: probe
      image: $IMAGE_TOOLS
      command: [ sh, -c, "echo smoke > /data/probe && cat /data/probe" ]
      volumeMounts: [ { name: data, mountPath: /data } ]
      resources: { requests: { cpu: 10m, memory: 16Mi } }
  volumes:
    - name: data
      persistentVolumeClaim: { claimName: data }
EOF2
if kubectl -n "$NS" wait pod/storage-probe --for=jsonpath='{.status.phase}'=Succeeded --timeout=5m > /dev/null; then
  pass "PVC bound ($(kubectl -n "$NS" get pvc data -o jsonpath='{.spec.storageClassName}')), pod wrote to the EBS volume"
else
  fail_test "storage probe did not succeed (kubectl -n $NS describe pvc data)"
fi

# ---------- 4. Karpenter launches a node ----------
if [ "$skip_karpenter" = true ]; then
  info "4. Karpenter: skipped (--skip-karpenter)"
elif ! kubectl get nodepools > /dev/null 2>&1; then
  info "4. Karpenter: not installed (enable_karpenter = false), skipped"
else
  log "4. Karpenter: a pod that may only run on a Karpenter node"
  kubectl apply -n "$NS" -f - << EOF2
apiVersion: apps/v1
kind: Deployment
metadata: { name: karpenter-probe }
spec:
  replicas: 1
  selector: { matchLabels: { app: karpenter-probe } }
  template:
    metadata: { labels: { app: karpenter-probe } }
    spec:
      nodeSelector: { karpenter.sh/nodepool: default } # never on the system nodes
      containers:
        - name: sleep
          image: $IMAGE_TOOLS
          command: [ sleep, "3600" ]
          resources: { requests: { cpu: 100m, memory: 64Mi } }
EOF2
  if kubectl -n "$NS" rollout status deployment/karpenter-probe --timeout=6m > /dev/null; then
    node=$(kubectl -n "$NS" get pod -l app=karpenter-probe -o jsonpath='{.items[0].spec.nodeName}')
    type=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.node\.kubernetes\.io/instance-type}')
    capacity=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.karpenter\.sh/capacity-type}')
    pass "Karpenter launched node $node ($type, $capacity)"
  else
    fail_test "no Karpenter node in 6 minutes (kubectl get nodeclaims; kubectl -n kube-system logs deploy/karpenter)"
  fi
fi

# ---------- 5. Access ----------
log "5. Access"
if [ "$(kubectl auth can-i '*' '*' --all-namespaces)" = "yes" ]; then pass "you are cluster admin"; else fail_test "you are not cluster admin"; fi
# A ServiceAccount without any RoleBinding: Kubernetes RBAC denies by default (md 12)
if [ "$(kubectl auth can-i list secrets -n kube-system --as="system:serviceaccount:$NS:default" || true)" = "no" ]; then
  pass "a ServiceAccount without RBAC cannot list secrets in kube-system"
else
  fail_test "the default ServiceAccount of $NS can list secrets in kube-system"
fi

# ---------- 6. Metrics ----------
# metrics-server collects the first values about a minute after it starts: wait up to 2 minutes.
log "6. Metrics: kubectl top nodes"
top=""
for _ in $(seq 1 12); do
  top=$(kubectl top nodes --no-headers 2> /dev/null || true)
  [ -n "$top" ] && break
  sleep 10
done
if [ -n "$top" ]; then
  pass "metrics-server answers ($(wc -l <<< "$top") nodes in kubectl top)"
else
  fail_test "no node metrics in 2 minutes (kubectl get apiservice v1beta1.metrics.k8s.io; kubectl -n kube-system logs deploy/metrics-server)"
fi

# ---------- 7. Observability (only if enable_observability = true) ----------
# kubectl get --raw reaches a service inside the cluster through the API server: no port-forward needed.
if kubectl get namespace monitoring > /dev/null 2>&1; then
  log "7. Observability: Prometheus, Loki, Grafana"
  proxy="/api/v1/namespaces/monitoring/services"

  up=$(kubectl get --raw "$proxy/kube-prometheus-stack-prometheus:9090/proxy/api/v1/targets" 2> /dev/null \
    | grep -o '"health":"up"' | wc -l || true)
  if [ "$up" -gt 0 ]; then
    pass "Prometheus scrapes $up targets"
  else
    fail_test "Prometheus has no target up (kubectl -n monitoring get pods)"
  fi

  logs=""
  for _ in $(seq 1 12); do # Alloy sends the first logs about a minute after it starts: up to 2 minutes
    logs=$(kubectl get --raw "$proxy/loki:3100/proxy/loki/api/v1/label/namespace/values" 2> /dev/null || true)
    grep -q '"kube-system"' <<< "$logs" && break
    sleep 10
  done
  if grep -q '"kube-system"' <<< "$logs"; then
    pass "Loki has logs (kube-system)"
  else
    fail_test "no logs in Loki in 2 minutes (kubectl -n monitoring logs ds/alloy)"
  fi

  health=$(kubectl get --raw "$proxy/kube-prometheus-stack-grafana:80/proxy/api/health" 2> /dev/null || true)
  if grep -q '"database": *"ok"' <<< "$health"; then
    pass "Grafana is up"
  else
    fail_test "Grafana does not answer (kubectl -n monitoring get pods)"
  fi
else
  info "7. Observability: not installed (enable_observability = false), skipped"
fi

# ---------- 8. GitOps (only if enable_gitops = true) ----------
# The ApplicationSet reads gitops.repo_url: no error means Argo CD reaches git and can list the app folders.
if kubectl get namespace argocd > /dev/null 2>&1; then
  log "8. GitOps: Argo CD and the ApplicationSet"
  health=$(kubectl get --raw "/api/v1/namespaces/argocd/services/argo-cd-argocd-server:80/proxy/healthz" 2> /dev/null || true)
  if [ "$health" = "ok" ]; then
    pass "Argo CD answers"
  else
    fail_test "Argo CD does not answer (kubectl -n argocd get pods)"
  fi

  appset_error=""
  for _ in $(seq 1 12); do # the first read of the repo can take a minute: up to 2 minutes
    appset_error=$(kubectl -n argocd get applicationset project-apps \
      -o jsonpath='{.status.conditions[?(@.type=="ErrorOccurred")].status}' 2> /dev/null || true)
    [ -n "$appset_error" ] && break
    sleep 10
  done
  if [ "$appset_error" = "False" ]; then
    apps=$(kubectl -n argocd get applications --no-headers 2> /dev/null | wc -l || true)
    pass "the ApplicationSet reads the repo ($apps applications)"
  else
    fail_test "ApplicationSet error: ${appset_error:-no status} (kubectl -n argocd describe applicationset project-apps)"
  fi
else
  info "8. GitOps: not installed (enable_gitops = false), skipped"
fi

# ---------- Result ----------
log "Result ($(elapsed))"
printf '    %s\n' "${results[@]}"
exit "$failed"