#!/usr/bin/env bash
# ============================================================
# deploy.sh
# Full Blue-Green deployment orchestrator for Cassandra on GKE.
#
# ⚠  PRIVATE CLUSTER NOTE:
#    With a fully private GKE cluster (--enable-private-endpoint),
#    the Kubernetes API server has NO public endpoint.
#    This script MUST be run from the bastion VM, not your laptop.
#
#    From your laptop:
#      ./bastion/connect-bastion.sh cmd "./deploy.sh setup"
#      ./bastion/connect-bastion.sh cmd "./deploy.sh status"
#      ./bastion/connect-bastion.sh cmd "./deploy.sh update green"
#
#    Or SSH into the bastion interactively and run commands there:
#      ./bastion/connect-bastion.sh
#      (then inside the bastion): ./deploy.sh setup
#
# Usage:
#   ./deploy.sh                    # first-time full setup (applies all files)
#   ./deploy.sh update green       # deploy new image/config to green slot
#   ./deploy.sh update blue        # deploy new image/config to blue slot
#   ./deploy.sh status             # show current state of both slots
#   ./deploy.sh teardown           # remove everything (PoC cleanup)
#
# Typical update workflow:
#   1. Edit 02-cassandra-green.yaml with the new image tag.
#   2. ./deploy.sh update green         ← applies + waits for Ready
#   3. ./switch-slot.sh green           ← cut over (zero downtime)
#   4. ./switch-slot.sh blue            ← instant rollback if needed
# ============================================================

set -euo pipefail

NAMESPACE="cassandra"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Helpers ───────────────────────────────────────────────────────────────
info()    { echo ""; echo "▶ $*"; }
success() { echo "  ✅ $*"; }
warn()    { echo "  ⚠  $*"; }
die()     { echo ""; echo "  ❌ ERROR: $*"; exit 1; }

# ── Private cluster guard ─────────────────────────────────────────────────
# Detects whether the kubeconfig API server is a private IP (10.x / 172.x).
# If kubectl cannot reach it, we're running from a laptop outside the VPC
# and the user needs to run commands from the bastion instead.
check_private_cluster() {
  local server
  server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)

  # If the server URL contains a private IP, this is a private GKE cluster
  if echo "$server" | grep -qE 'https://(10\.|172\.(1[6-9]|2[0-9]|3[01])\.)'; then
    # Try to reach it; if unreachable we're on the wrong machine
    if ! kubectl get nodes --request-timeout=5s &>/dev/null 2>&1; then
      echo ""
      echo "  ❌ PRIVATE GKE CLUSTER DETECTED — cannot reach API server from this machine."
      echo ""
      echo "  This GKE cluster uses --enable-private-endpoint."
      echo "  The Kubernetes API server ($server) is VPC-internal only."
      echo "  kubectl cannot work from your laptop — run deploy.sh from the bastion:"
      echo ""
      echo "    ./bastion/connect-bastion.sh cmd \"./deploy.sh $*\""
      echo ""
      echo "  Or SSH into the bastion interactively:"
      echo "    ./bastion/connect-bastion.sh"
      echo "    (then inside the bastion): ./deploy.sh $*"
      echo ""
      exit 1
    fi
  fi
}

wait_for_statefulset() {
  local name="$1"
  local timeout="${2:-300}"
  info "Waiting for StatefulSet '$name' to be Ready (timeout: ${timeout}s)..."
  if kubectl rollout status statefulset/"$name" \
      -n "$NAMESPACE" \
      --timeout="${timeout}s"; then
    success "$name is Ready."
  else
    die "$name did not become Ready within ${timeout}s. Check: kubectl describe statefulset/$name -n $NAMESPACE"
  fi
}

# ── Commands ──────────────────────────────────────────────────────────────
cmd_setup() {
  check_private_cluster setup
  echo ""
  echo "════════════════════════════════════════════════════"
  echo "  Cassandra on GKE — First-Time Setup"
  echo "════════════════════════════════════════════════════"

  info "Applying Namespace + ConfigMap..."
  kubectl apply -f "$SCRIPT_DIR/00-namespace-configmap.yaml"

  info "Applying Blue StatefulSet + headless Service..."
  kubectl apply -f "$SCRIPT_DIR/01-cassandra-blue.yaml"

  info "Applying Green StatefulSet + headless Service..."
  kubectl apply -f "$SCRIPT_DIR/02-cassandra-green.yaml"

  info "Applying ClusterIP Service + NetworkPolicy (traffic → blue)..."
  kubectl apply -f "$SCRIPT_DIR/03-service.yaml"

  echo ""
  info "Restarting pods to pick up latest probe config..."
  # kubectl apply does NOT restart StatefulSet pods on probe-config-only changes.
  # Force-delete both pods so they recreate immediately with the updated YAML.
  kubectl delete pod cassandra-blue-0 cassandra-green-0 \
    -n "$NAMESPACE" --ignore-not-found --wait=false
  # Give the StatefulSet controller a moment to register the deletions
  sleep 5

  echo ""
  info "Waiting for Blue to be Ready (this takes ~3–5 min on first boot)..."
  wait_for_statefulset "cassandra-blue" 600

  echo ""
  echo "════════════════════════════════════════════════════"
  echo "  ✅ Setup complete!"
  echo ""
  echo "  Active slot : blue"
  echo "  CQL access  : ./connect.sh"
  echo "  Switch      : ./switch-slot.sh green"
  echo "  Status      : ./deploy.sh status"
  echo "════════════════════════════════════════════════════"
}

cmd_update() {
  local slot="${1:-}"
  if [[ -z "$slot" || ( "$slot" != "blue" && "$slot" != "green" ) ]]; then
    die "Usage: $0 update <blue|green>"
  fi
  check_private_cluster "update $slot"

  local manifest
  if [[ "$slot" == "blue" ]]; then
    manifest="$SCRIPT_DIR/01-cassandra-blue.yaml"
  else
    manifest="$SCRIPT_DIR/02-cassandra-green.yaml"
  fi

  echo ""
  echo "════════════════════════════════════════════════════"
  echo "  Updating Cassandra — slot: $slot"
  echo "════════════════════════════════════════════════════"

  # Detect which slot is currently live
  LIVE=$(kubectl get svc cassandra -n "$NAMESPACE" \
    -o jsonpath='{.spec.selector.slot}' 2>/dev/null || echo "unknown")

  if [[ "$LIVE" == "$slot" ]]; then
    warn "You are about to update the LIVE slot ($slot)."
    warn "It is safer to update the idle slot. Continue? [y/N]"
    read -r CONFIRM
    [[ "$CONFIRM" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }
  fi

  info "Applying updated manifest: $manifest"
  kubectl apply -f "$manifest"

  info "Also re-applying ConfigMap in case it changed..."
  kubectl apply -f "$SCRIPT_DIR/00-namespace-configmap.yaml"

  wait_for_statefulset "cassandra-${slot}" 360

  echo ""
  echo "════════════════════════════════════════════════════"
  echo "  ✅ '$slot' is Ready and idle (not yet live)."
  echo ""
  echo "  Smoke-test it:  ./connect.sh $slot"
  echo "  Cut over:       ./switch-slot.sh $slot"
  echo "  Stay on $LIVE:  (do nothing)"
  echo "════════════════════════════════════════════════════"
}

cmd_status() {
  check_private_cluster status
  echo ""
  echo "════════════════════════════════════════════════════"
  echo "  Cassandra Blue-Green Status"
  echo "════════════════════════════════════════════════════"

  LIVE=$(kubectl get svc cassandra -n "$NAMESPACE" \
    -o jsonpath='{.spec.selector.slot}' 2>/dev/null || echo "unknown")
  echo ""
  echo "  Active (live) slot : $LIVE"
  echo ""

  for slot in blue green; do
    DESIRED=$(kubectl get statefulset "cassandra-${slot}" -n "$NAMESPACE" \
      -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "?")
    READY=$(kubectl get statefulset "cassandra-${slot}" -n "$NAMESPACE" \
      -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
    IMAGE=$(kubectl get statefulset "cassandra-${slot}" -n "$NAMESPACE" \
      -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo "?")

    MARKER=""
    [[ "$slot" == "$LIVE" ]] && MARKER=" ◀ LIVE"

    echo "  ── $slot${MARKER}"
    echo "     Image  : $IMAGE"
    echo "     Ready  : $READY / $DESIRED"
    echo ""
  done

  echo "  Pods:"
  kubectl get pods -n "$NAMESPACE" \
    -l app=cassandra \
    --no-headers \
    -o custom-columns="NAME:.metadata.name,READY:.status.containerStatuses[0].ready,STATUS:.status.phase,SLOT:.metadata.labels.slot,AGE:.metadata.creationTimestamp" \
    2>/dev/null || echo "  (no pods found)"

  echo "════════════════════════════════════════════════════"
}

cmd_teardown() {
  check_private_cluster teardown
  echo ""
  warn "This will DELETE all Cassandra resources in namespace '$NAMESPACE',"
  warn "including PersistentVolumeClaims (your data will be lost)."
  echo ""
  read -r -p "  Type 'yes' to confirm teardown: " CONFIRM
  [[ "$CONFIRM" == "yes" ]] || { echo "Aborted."; exit 0; }

  echo ""
  info "Deleting all resources in namespace '$NAMESPACE'..."
  kubectl delete namespace "$NAMESPACE" --ignore-not-found

  echo ""
  success "Teardown complete. GKE Persistent Disks may still exist — check:"
  echo "         gcloud compute disks list --filter='name~cassandra'"
}

# ── Entrypoint ────────────────────────────────────────────────────────────
COMMAND="${1:-setup}"

case "$COMMAND" in
  setup)    cmd_setup ;;
  update)   cmd_update "${2:-}" ;;
  status)   cmd_status ;;
  teardown) cmd_teardown ;;
  *)
    echo "Usage: $0 {setup|update <blue|green>|status|teardown}"
    exit 1
    ;;
esac
