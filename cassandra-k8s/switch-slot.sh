#!/usr/bin/env bash
# ============================================================
# switch-slot.sh
# Atomically flips the Cassandra ClusterIP Service selector
# between Blue and Green — zero downtime, instant rollback.
#
# Usage:
#   ./switch-slot.sh blue    # roll back to blue
#   ./switch-slot.sh green   # cut over to green
#
# What it does:
#   1. Validates the target slot argument.
#   2. Checks the target StatefulSet is Ready before switching.
#   3. Patches the Service selector in a single atomic API call.
#   4. Updates the human-readable annotation on the Service.
#   5. Confirms the switch by reading back the live selector.
# ============================================================

set -euo pipefail

# ── Config ────────────────────────────────────────────────────────────────
NAMESPACE="cassandra"
SERVICE="cassandra"
# ─────────────────────────────────────────────────────────────────────────

TARGET_SLOT="${1:-}"

if [[ -z "$TARGET_SLOT" ]]; then
  echo "Usage: $0 <blue|green>"
  exit 1
fi

if [[ "$TARGET_SLOT" != "blue" && "$TARGET_SLOT" != "green" ]]; then
  echo "ERROR: slot must be 'blue' or 'green', got: $TARGET_SLOT"
  exit 1
fi

STATEFULSET="cassandra-${TARGET_SLOT}"

echo ""
echo "══════════════════════════════════════════════════"
echo "  Cassandra Blue-Green Switch"
echo "  Target slot : $TARGET_SLOT"
echo "  Namespace   : $NAMESPACE"
echo "══════════════════════════════════════════════════"
echo ""

# ── Step 1: Verify the target StatefulSet exists ──────────────────────────
echo "▶ Checking StatefulSet '$STATEFULSET' exists..."
if ! kubectl get statefulset "$STATEFULSET" -n "$NAMESPACE" &>/dev/null; then
  echo "ERROR: StatefulSet '$STATEFULSET' not found in namespace '$NAMESPACE'."
  echo "       Apply the manifest first: kubectl apply -f 0$([ "$TARGET_SLOT" = "blue" ] && echo 1 || echo 2)-cassandra-${TARGET_SLOT}.yaml"
  exit 1
fi

# ── Step 2: Verify the target slot is Ready ───────────────────────────────
echo "▶ Checking '$STATEFULSET' readiness..."

DESIRED=$(kubectl get statefulset "$STATEFULSET" -n "$NAMESPACE" \
  -o jsonpath='{.spec.replicas}')
READY=$(kubectl get statefulset "$STATEFULSET" -n "$NAMESPACE" \
  -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")

if [[ "$READY" != "$DESIRED" ]]; then
  echo ""
  echo "ERROR: '$STATEFULSET' is NOT ready ($READY/$DESIRED replicas ready)."
  echo "       Wait for it to become healthy before switching traffic."
  echo "       Watch progress: kubectl rollout status statefulset/$STATEFULSET -n $NAMESPACE"
  exit 1
fi

echo "  ✓ $STATEFULSET is ready ($READY/$DESIRED replicas)"

# ── Step 3: Determine current active slot ────────────────────────────────
CURRENT_SLOT=$(kubectl get service "$SERVICE" -n "$NAMESPACE" \
  -o jsonpath='{.spec.selector.slot}' 2>/dev/null || echo "unknown")

echo ""
echo "▶ Current active slot : $CURRENT_SLOT"
echo "▶ Switching to        : $TARGET_SLOT"

if [[ "$CURRENT_SLOT" == "$TARGET_SLOT" ]]; then
  echo ""
  echo "  ✓ Service is already pointing at '$TARGET_SLOT'. Nothing to do."
  exit 0
fi

# ── Step 4: Atomic patch — selector + annotation in one call ─────────────
echo ""
echo "▶ Patching Service selector..."

kubectl patch service "$SERVICE" -n "$NAMESPACE" --type='json' \
  -p="[
    {\"op\": \"replace\", \"path\": \"/spec/selector/slot\", \"value\": \"$TARGET_SLOT\"},
    {\"op\": \"replace\", \"path\": \"/metadata/annotations/blue-green~1active-slot\", \"value\": \"$TARGET_SLOT\"}
  ]"

# ── Step 5: Verify the switch ─────────────────────────────────────────────
LIVE_SLOT=$(kubectl get service "$SERVICE" -n "$NAMESPACE" \
  -o jsonpath='{.spec.selector.slot}')

echo ""
if [[ "$LIVE_SLOT" == "$TARGET_SLOT" ]]; then
  echo "══════════════════════════════════════════════════"
  echo "  ✅ Switch complete!"
  echo "  Live slot: $LIVE_SLOT"
  echo "══════════════════════════════════════════════════"
  echo ""
  echo "  To roll back instantly, run:"
  echo "    ./switch-slot.sh $CURRENT_SLOT"
  echo ""
else
  echo "ERROR: Patch applied but live slot reads '$LIVE_SLOT' (expected '$TARGET_SLOT')."
  echo "       Inspect: kubectl get service $SERVICE -n $NAMESPACE -o yaml"
  exit 1
fi
