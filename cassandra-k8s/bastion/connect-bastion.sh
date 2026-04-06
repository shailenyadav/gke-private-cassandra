#!/usr/bin/env bash
# ============================================================
# bastion/connect-bastion.sh
# Opens an IAP-authenticated SSH tunnel to the bastion VM.
# Run this from your LOCAL machine.
#
# Modes:
#   ./bastion/connect-bastion.sh           — interactive SSH shell
#   ./bastion/connect-bastion.sh shell     — same as above
#   ./bastion/connect-bastion.sh cqlsh     — SSH + immediately open cqlsh on live slot
#   ./bastion/connect-bastion.sh port      — SSH port-forward 9042→9042
#                                            (use when you want local cqlsh/app access)
#   ./bastion/connect-bastion.sh cmd "..."  — run a one-off command on bastion
#
# How it works:
#   gcloud compute ssh --tunnel-through-iap
#     • Your local gcloud CLI opens an HTTPS connection to the
#       Cloud IAP endpoint — no SSH port needs to be open publicly.
#     • IAP authenticates you via your Google account (gcloud auth).
#     • A temporary SSH certificate is issued automatically by OS Login.
#     • The bastion VM has NO external IP — unreachable from the internet.
#
# Production usage:
#   • Share access by granting colleagues IAP + OS Login roles:
#       gcloud projects add-iam-policy-binding PROJECT \
#         --member='user:colleague@example.com' \
#         --role='roles/iap.tunnelResourceAccessor'
#       gcloud projects add-iam-policy-binding PROJECT \
#         --member='user:colleague@example.com' \
#         --role='roles/compute.osLogin'
#   • All sessions appear in Cloud Audit Logs automatically.
#   • To revoke access, remove the IAM binding — effective immediately.
# ============================================================

set -euo pipefail

# ══════════════════════════════════════════════════════════════
# CONFIG — must match values in 01-setup-bastion.sh
# ══════════════════════════════════════════════════════════════
GCP_PROJECT="YOUR_PROJECT_ID "          # e.g. "my-gcp-project-123"
GCP_ZONE="us-central1-a"
BASTION_NAME="cassandra-bastion"
LOCAL_CQL_PORT="9042"   # local port when using "port" mode
# ══════════════════════════════════════════════════════════════

info() { echo ""; echo "▶ $*"; }
die()  { echo ""; echo "  ❌ ERROR: $*"; exit 1; }

[[ -z "$GCP_PROJECT" ]] && die "Set GCP_PROJECT in the CONFIG block of this script."

MODE="${1:-shell}"

# ── Common IAP SSH flags ──────────────────────────────────────
IAP_FLAGS=(
  --tunnel-through-iap
  --zone="$GCP_ZONE"
  --project="$GCP_PROJECT"
)

echo ""
echo "════════════════════════════════════════════════════"
echo "  Cassandra Bastion — IAP Connect"
echo "  Bastion : $BASTION_NAME"
echo "  Mode    : $MODE"
echo "════════════════════════════════════════════════════"

case "$MODE" in

  # ── Interactive shell ───────────────────────────────────────
  shell|"")
    info "Opening interactive SSH session via IAP..."
    echo "  Type 'cass-shell' once connected for a CQL prompt."
    echo "  Type 'cass-status' to see pod health."
    echo ""
    gcloud compute ssh "$BASTION_NAME" "${IAP_FLAGS[@]}"
    ;;

  # ── SSH + open cqlsh immediately ────────────────────────────
  cqlsh)
    info "Connecting to Cassandra via bastion (IAP → kubectl exec → cqlsh)..."
    echo ""
    gcloud compute ssh "$BASTION_NAME" "${IAP_FLAGS[@]}" \
      --command="source ~/.bashrc 2>/dev/null; cass-shell"
    ;;

  # ── Port-forward 9042 to localhost ──────────────────────────
  port)
    info "Setting up port-forward: localhost:${LOCAL_CQL_PORT} → Cassandra via bastion..."
    echo ""
    echo "  After the tunnel opens, connect any CQL client to:"
    echo "    127.0.0.1:${LOCAL_CQL_PORT}"
    echo ""
    echo "  Press Ctrl-C to close the tunnel."
    echo ""

    # Kill any existing listener on the local port
    EXISTING=$(lsof -ti tcp:"$LOCAL_CQL_PORT" 2>/dev/null || true)
    if [[ -n "$EXISTING" ]]; then
      echo "  ⚠  Killing existing process on port $LOCAL_CQL_PORT (PID $EXISTING)..."
      kill "$EXISTING" 2>/dev/null || true
      sleep 1
    fi

    # Two-hop tunnel:
    #   localhost:9042
    #     → SSH over IAP to bastion
    #       → kubectl port-forward on bastion → Cassandra pod
    #
    # The bastion runs kubectl port-forward in the background,
    # listening on 127.0.0.1:9042, which we then forward locally.
    gcloud compute ssh "$BASTION_NAME" "${IAP_FLAGS[@]}" \
      --ssh-flag="-L ${LOCAL_CQL_PORT}:127.0.0.1:${LOCAL_CQL_PORT}" \
      --command="
        set -e
        source ~/.bashrc 2>/dev/null || true
        LIVE_SLOT=\$(kubectl get svc cassandra -n cassandra \
          -o jsonpath='{.spec.selector.slot}' 2>/dev/null || echo blue)
        echo 'Live slot: '\$LIVE_SLOT
        echo 'Starting kubectl port-forward on bastion...'
        kubectl port-forward service/cassandra ${LOCAL_CQL_PORT}:9042 \
          -n cassandra
      "
    ;;

  # ── One-off remote command ────────────────────────────────────
  cmd)
    REMOTE_CMD="${2:-}"
    [[ -z "$REMOTE_CMD" ]] && die "Usage: $0 cmd \"<command to run on bastion>\""
    info "Syncing latest manifests to bastion..."
    # Workaround for Windows SCP: copy to absolute /tmp/ then move to homedir
    gcloud compute scp *.yaml *.sh "$BASTION_NAME:/tmp/" "${IAP_FLAGS[@]}" --quiet 2>/dev/null || true
    
    info "Running on bastion: $REMOTE_CMD"
    echo ""
    gcloud compute ssh "$BASTION_NAME" "${IAP_FLAGS[@]}" --quiet \
      --command="
        mkdir -p ~/cassandra-k8s
        mv /tmp/*.yaml /tmp/*.sh ~/cassandra-k8s/ 2>/dev/null || true
        cd ~/cassandra-k8s
        chmod +x *.sh
        source ~/.bashrc 2>/dev/null
        $REMOTE_CMD
      "
    ;;

  *)
    echo "Usage: $0 {shell|cqlsh|port|cmd \"...\"}"; exit 1 ;;
esac
