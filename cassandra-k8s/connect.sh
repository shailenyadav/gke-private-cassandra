#!/usr/bin/env bash
# ============================================================
# connect.sh
# Secure local access to Cassandra running inside private GKE.
#
# Connection path:
#   Your laptop
#     └─▶ gcloud IAP SSH tunnel (HTTPS, authenticated)
#           └─▶ Bastion VM (VPC, no public IP)
#                 └─▶ kubectl port-forward → Cassandra pod (9042)
#
# Usage:
#   ./connect.sh            # tunnel to active Cassandra service
#   ./connect.sh blue       # tunnel directly to cassandra-blue-0 pod
#   ./connect.sh green      # tunnel directly to cassandra-green-0 pod
#   ./connect.sh cqlsh      # tunnel + open cqlsh immediately
#
# Connect any CQL client to:  127.0.0.1:9042
# Ctrl-C closes everything cleanly.
# ============================================================

# NOTE: do NOT use "set -e" at the top level — it causes the script
# to exit the moment any subcommand returns non-zero (e.g. pkill
# finding nothing, netstat finding nothing).  We handle errors
# explicitly with "|| true" instead.
set -uo pipefail

# ══════════════════════════════════════════════════════════════
# CONFIG
# ══════════════════════════════════════════════════════════════
GCP_PROJECT="YOUR_PROJECT_ID "
GCP_ZONE="us-central1-a"
BASTION_NAME="cassandra-bastion"
NAMESPACE="cassandra"
LOCAL_PORT="9042"
REMOTE_PORT="9042"
IAP_LOCAL_PORT="34567"   # ephemeral port for the IAP proxy (not user-facing)
# ══════════════════════════════════════════════════════════════

info() { echo ""; echo "▶ $*"; }
warn() { echo "  ⚠  $*"; }
die()  { echo ""; echo "  ❌ ERROR: $*"; exit 1; }

TARGET="${1:-service}"

command -v gcloud &>/dev/null || die "gcloud CLI not found."
[[ -z "$GCP_PROJECT" ]] && die "Set GCP_PROJECT in the CONFIG block."

case "$TARGET" in
  blue)    REMOTE_RESOURCE="pod/cassandra-blue-0";  LABEL="Blue pod";           OPEN_CQLSH=false ;;
  green)   REMOTE_RESOURCE="pod/cassandra-green-0"; LABEL="Green pod";          OPEN_CQLSH=false ;;
  cqlsh)   REMOTE_RESOURCE="service/cassandra";     LABEL="Active service";     OPEN_CQLSH=true  ;;
  service|*) REMOTE_RESOURCE="service/cassandra";   LABEL="Active service (live slot)"; OPEN_CQLSH=false ;;
esac

echo ""
echo "══════════════════════════════════════════════════════"
echo "  Cassandra — Private GKE IAP Tunnel"
echo "  Route   : laptop → IAP → bastion → kubectl → Cassandra"
echo "  Target  : $LABEL"
echo "  Local   : 127.0.0.1:$LOCAL_PORT"
echo "══════════════════════════════════════════════════════"
echo ""

# ══════════════════════════════════════════════════════════════
# free_local_port() — kill processes holding a LOCAL port.
# Works on Windows/Git Bash (PowerShell), macOS (lsof), Linux (fuser).
# Single quotes are intentional — $PORT is expanded by the outer shell,
# not passed literally into any sub-process pattern.
# ══════════════════════════════════════════════════════════════
free_local_port() {
  local PORT="$1"

  # PowerShell — Windows / Git Bash / MINGW64
  if command -v powershell.exe &>/dev/null; then
    powershell.exe -NoProfile -Command "
      \$conns = Get-NetTCPConnection -LocalPort $PORT -ErrorAction SilentlyContinue
      foreach (\$c in \$conns) {
        \$p = \$c.OwningProcess
        if (\$p -and \$p -ne 0) { Stop-Process -Id \$p -Force -ErrorAction SilentlyContinue }
      }
    " 2>/dev/null || true
  fi

  # lsof — macOS / Linux
  if command -v lsof &>/dev/null; then
    lsof -ti tcp:"$PORT" 2>/dev/null | xargs kill -9 2>/dev/null || true
  fi

  # fuser — Linux
  if command -v fuser &>/dev/null; then
    fuser -k "${PORT}/tcp" 2>/dev/null || true
  fi

  # Kill any ssh process that has -L forwarding on this port (all platforms)
  # BUG FIX: use double-quotes so $PORT is expanded here, not sent as a literal
  # pattern to grep/kill on a remote shell.
  if command -v ps &>/dev/null; then
    ps aux 2>/dev/null \
      | grep -E "ssh.*-L.*${PORT}:|ssh.*-L.*${PORT}[^0-9]" \
      | grep -v grep \
      | awk '{print $2}' \
      | xargs kill -9 2>/dev/null || true
  fi

  # Kill lingering gcloud iap-tunnel processes for this bastion
  if command -v ps &>/dev/null; then
    ps aux 2>/dev/null \
      | grep "start-iap-tunnel" \
      | grep "$BASTION_NAME" \
      | grep -v grep \
      | awk '{print $2}' \
      | xargs kill -9 2>/dev/null || true
  fi
}

info "Cleaning up any previous tunnel processes on ports $LOCAL_PORT and $IAP_LOCAL_PORT..."
free_local_port "$LOCAL_PORT"
free_local_port "$IAP_LOCAL_PORT"

# Wait up to 10 s for LOCAL_PORT to become free
PORT_WAIT=0
while netstat -ano 2>/dev/null | grep -qE ":${LOCAL_PORT}[^0-9].*LISTENING|:${LOCAL_PORT}[^0-9].*ESTABLISHED"; do
  PORT_WAIT=$((PORT_WAIT + 1))
  if [[ $PORT_WAIT -ge 10 ]]; then
    warn "Port $LOCAL_PORT still busy after 10 s — proceeding anyway."
    break
  fi
  sleep 1
done

# ── Trap: runs on Ctrl-C, TERM, or normal EXIT ────────────────
# Kills the background iap-tunnel and frees ports so the NEXT
# run can start immediately without hitting "address already in use".
TUNNEL_PID=""
cleanup() {
  local EXIT_CODE=$?
  # Prevent the EXIT trap from firing again if cleanup is called by INT/TERM
  trap - INT TERM EXIT
  echo ""
  echo "  Closing tunnel..."
  if [[ -n "$TUNNEL_PID" ]]; then
    kill "$TUNNEL_PID" 2>/dev/null || true
    wait "$TUNNEL_PID" 2>/dev/null || true
  fi
  free_local_port "$LOCAL_PORT"
  free_local_port "$IAP_LOCAL_PORT"
  echo "  Tunnel closed."
  exit "${EXIT_CODE}"
}
trap cleanup INT TERM EXIT

# ── Step 1: Start gcloud IAP TCP tunnel in background ─────────
# This opens an HTTPS tunnel to Cloud IAP which proxies to the
# bastion's SSH port.  We bind it on IAP_LOCAL_PORT locally.
info "Opening IAP tunnel: 127.0.0.1:${LOCAL_PORT} → bastion → Cassandra..."
echo ""
echo "  Press Ctrl-C to close the tunnel."
echo ""

gcloud compute start-iap-tunnel "$BASTION_NAME" 22 \
  --local-host-port="localhost:${IAP_LOCAL_PORT}" \
  --zone="$GCP_ZONE" \
  --project="$GCP_PROJECT" \
  --quiet 2>/dev/null &
TUNNEL_PID=$!

# Wait for the IAP proxy to start listening on IAP_LOCAL_PORT
IAP_WAIT=0
while ! netstat -ano 2>/dev/null | grep -q ":${IAP_LOCAL_PORT}"; do
  IAP_WAIT=$((IAP_WAIT + 1))
  if [[ $IAP_WAIT -ge 15 ]]; then
    die "IAP tunnel did not start within 15 s. Check gcloud auth and project config."
  fi
  sleep 1
done

# ── Step 2: Determine bastion username ────────────────────────
# BUG FIX: The previous version opened a SECOND separate gcloud SSH
# tunnel just to get the username via "echo $USER". That second tunnel
# competed with our IAP_LOCAL_PORT tunnel and caused the session to
# end prematurely.
#
# Fix: derive the OS Login username from gcloud auth without any SSH.
# gcloud auth list gives us the active account (e.g. user@domain.com).
# OS Login converts it to: <user>_<domain>_<tld>
# We use `gcloud compute os-login describe-profile` which is the
# authoritative source.
BASTION_USER=""
BASTION_USER=$(gcloud compute os-login describe-profile \
  --project="$GCP_PROJECT" \
  --format="value(posixAccounts[0].username)" 2>/dev/null | tr -d '\r\n') || true

# Fallback: derive from active gcloud account email
if [[ -z "$BASTION_USER" ]]; then
  ACTIVE_ACCOUNT=$(gcloud config get-value account 2>/dev/null | tr -d '\r\n') || true
  if [[ -n "$ACTIVE_ACCOUNT" ]]; then
    # OS Login format: replace @ and . with underscores, lowercase
    BASTION_USER=$(echo "$ACTIVE_ACCOUNT" \
      | tr '[:upper:]' '[:lower:]' \
      | sed 's/@/_/g; s/\./_/g')
  fi
fi

[[ -z "$BASTION_USER" ]] && die "Could not determine bastion username. Run: gcloud auth login"

BASTION_SSH_KEY="$HOME/.ssh/google_compute_engine"

# ── Step 3: SSH through the IAP proxy → kubectl port-forward ──
# -L forwards localhost:LOCAL_PORT → 127.0.0.1:LOCAL_PORT on bastion.
# kubectl port-forward on bastion then connects that to the Cassandra pod.
# The SSH session stays alive (blocking) until the user hits Ctrl-C.
#
# BUG FIX: The remote pkill previously used SINGLE quotes:
#   pkill -f 'kubectl port-forward.*${LOCAL_PORT}'
# Single quotes prevent shell expansion, so ${LOCAL_PORT} was sent
# as a literal string to the bastion — pkill matched nothing and the
# old kubectl kept holding the port.
# Fix: use a heredoc so the LOCAL_PORT variable is expanded locally
# before being sent to the bastion.
ssh \
  -i "$BASTION_SSH_KEY" \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null \
  -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=3 \
  -o ExitOnForwardFailure=yes \
  -p "$IAP_LOCAL_PORT" \
  -L "${LOCAL_PORT}:127.0.0.1:${LOCAL_PORT}" \
  "${BASTION_USER}@localhost" \
  bash -s << REMOTE_SCRIPT
set -uo pipefail

source ~/.bashrc 2>/dev/null || true

# Verify kubectl can reach the private API server
if ! kubectl get nodes --request-timeout=5s &>/dev/null; then
  echo ""
  echo "  ❌ ERROR: kubectl cannot reach the GKE API server from the bastion."
  echo "     Fix: run ./bastion/01-setup-bastion.sh again"
  exit 1
fi

# Discover active slot for the live service
if [[ "$REMOTE_RESOURCE" == "service/cassandra" ]]; then
  LIVE_SLOT=\$(kubectl get svc cassandra -n $NAMESPACE \
    -o jsonpath='{.spec.selector.slot}' 2>/dev/null || echo "blue")
  echo "  Active slot  : \$LIVE_SLOT"
fi

echo "  Port-forward : $REMOTE_RESOURCE → 127.0.0.1:$LOCAL_PORT"
echo "  Tunnel ready : connect your CQL client to 127.0.0.1:$LOCAL_PORT"
echo ""

# BUG FIX: Kill orphaned kubectl port-forward holding LOCAL_PORT on the bastion.
# $LOCAL_PORT is expanded HERE (by the local shell building the heredoc),
# so the bastion receives the real port number (e.g. 9042), not a literal
# variable name. This actually kills the old process now.
pkill -f "kubectl port-forward.*$LOCAL_PORT" 2>/dev/null || true
sleep 1

# Start fresh kubectl port-forward — foreground, runs until SSH closes
exec kubectl port-forward $REMOTE_RESOURCE \
  ${LOCAL_PORT}:${REMOTE_PORT} \
  -n $NAMESPACE \
  --address=127.0.0.1
REMOTE_SCRIPT

# ── Optional: open cqlsh (if requested) ───────────────────────
if [[ "$OPEN_CQLSH" == "true" ]]; then
  echo ""
  info "Tunnel open. Opening cqlsh..."
  if command -v cqlsh &>/dev/null; then
    cqlsh 127.0.0.1 "$LOCAL_PORT"
  else
    echo "  ℹ  cqlsh not found locally."
    echo "     Use: ./bastion/connect-bastion.sh cqlsh"
    echo "  Or install: pip3 install cqlsh"
  fi
fi

echo ""
echo "  Port-forward closed."