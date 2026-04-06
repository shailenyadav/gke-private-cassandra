#!/usr/bin/env bash
# ============================================================
# bastion/02-install-tools.sh
# Runs INSIDE the bastion VM (uploaded and executed by 01-setup-bastion.sh).
# Installs: kubectl, gcloud components, cqlsh, and configures
# GKE credentials so kubectl works immediately on login.
#
# Can also be re-run manually after SSH-ing into the bastion
# to upgrade tools or reconfigure cluster credentials:
#   gcloud compute ssh cassandra-bastion --tunnel-through-iap --zone=ZONE
#   ~/install-tools.sh PROJECT ZONE CLUSTER
# ============================================================

set -euo pipefail

GCP_PROJECT="${1:-}"
GCP_ZONE="${2:-}"
GKE_CLUSTER="${3:-}"

info()    { echo ""; echo "▶ $*"; }
success() { echo "  ✅ $*"; }
die()     { echo ""; echo "  ❌ $*"; exit 1; }

[[ -z "$GCP_PROJECT" ]] && die "Usage: $0 <project> <zone> <cluster-name>"
[[ -z "$GCP_ZONE" ]]    && die "Usage: $0 <project> <zone> <cluster-name>"
[[ -z "$GKE_CLUSTER" ]] && die "Usage: $0 <project> <zone> <cluster-name>"

echo ""
echo "════════════════════════════════════════════════════"
echo "  Bastion Tool Installer"
echo "  Project : $GCP_PROJECT"
echo "  Zone    : $GCP_ZONE"
echo "  Cluster : $GKE_CLUSTER"
echo "════════════════════════════════════════════════════"

# ── Update apt ────────────────────────────────────────────────
info "Updating apt..."
sudo apt-get update -qq

# ── Install kubectl ───────────────────────────────────────────
info "Installing kubectl..."
if ! command -v kubectl &>/dev/null; then
  # Use the official Kubernetes apt repo for the latest stable kubectl
  sudo apt-get install -y -qq apt-transport-https ca-certificates curl gnupg

  KUBE_KEYRING="/etc/apt/keyrings/kubernetes-apt-keyring.gpg"
  sudo mkdir -p "$(dirname $KUBE_KEYRING)"
  curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.29/deb/Release.key \
    | sudo gpg --dearmor -o "$KUBE_KEYRING"
  echo "deb [signed-by=$KUBE_KEYRING] https://pkgs.k8s.io/core:/stable:/v1.29/deb/ /" \
    | sudo tee /etc/apt/sources.list.d/kubernetes.list > /dev/null

  sudo apt-get update -qq
  sudo apt-get install -y -qq kubectl
  success "kubectl installed: $(kubectl version --client --short 2>/dev/null || kubectl version --client)"
else
  success "kubectl already installed: $(kubectl version --client --short 2>/dev/null || echo ok)"
fi

# ── Install gke-gcloud-auth-plugin (required for kubectl ↔ GKE) ──
info "Installing gke-gcloud-auth-plugin..."
if ! command -v gke-gcloud-auth-plugin &>/dev/null; then
  sudo apt-get install -y -qq google-cloud-cli-gke-gcloud-auth-plugin
  success "gke-gcloud-auth-plugin installed."
else
  success "gke-gcloud-auth-plugin already present."
fi

# ── Install Python + cqlsh ────────────────────────────────────
info "Installing cqlsh..."
if ! command -v cqlsh &>/dev/null; then
  sudo apt-get install -y -qq python3 python3-pip
  # Debian 12 enforces PEP 668, so we must explicitly allow system package modification
  pip3 install --quiet --break-system-packages cqlsh
  success "cqlsh installed: $(cqlsh --version 2>&1 || echo ok)"
else
  success "cqlsh already installed."
fi

# ── Install useful diagnostic tools ───────────────────────────
info "Installing diagnostic tools (jq, netcat, dnsutils, htop)..."
sudo apt-get install -y -qq jq netcat-openbsd dnsutils htop less
success "Diagnostic tools installed."

# ── Configure GKE credentials ───────────────────────────────────────────
info "Fetching GKE credentials for cluster '$GKE_CLUSTER'..."
export USE_GKE_GCLOUD_AUTH_PLUGIN=True

gcloud container clusters get-credentials "$GKE_CLUSTER" \
  --zone="$GCP_ZONE" \
  --project="$GCP_PROJECT" \
  --internal-ip
# ↑ --internal-ip is REQUIRED for private GKE clusters.
# Without it, kubeconfig points to the public API endpoint (which
# does not exist with --enable-private-endpoint), and kubectl will
# time out even from inside the VPC.

# Persist the env var for future SSH sessions
if ! grep -q "USE_GKE_GCLOUD_AUTH_PLUGIN" ~/.bashrc; then
  echo 'export USE_GKE_GCLOUD_AUTH_PLUGIN=True' >> ~/.bashrc
fi

success "kubeconfig configured for $GKE_CLUSTER."

# ── Verify kubectl can reach the cluster ─────────────────────────────
info "Verifying cluster connectivity..."
if kubectl get nodes --request-timeout=10s &>/dev/null; then
  NODE_COUNT=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)
  success "Cluster reachable — $NODE_COUNT node(s) found."
else
  echo "  ⚠  kubectl cannot reach the cluster yet."
  echo "     For a PRIVATE GKE cluster this means one of:"
  echo "       1. The cluster is still starting up (wait 1-2 min and retry)"
  echo "       2. This bastion's IP is not in the GKE Authorized Networks"
  echo "          Fix: gcloud container clusters update $GKE_CLUSTER \\"
  echo "                 --enable-master-authorized-networks \\"
  echo "                 --master-authorized-networks=\$(curl -s http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/ip -H 'Metadata-Flavor: Google')/32 \\"
  echo "                 --zone=$GCP_ZONE"
  echo "       3. The kubeconfig is missing --internal-ip endpoint"
  echo "          Fix: gcloud container clusters get-credentials $GKE_CLUSTER --zone=$GCP_ZONE --internal-ip"
fi

# ── Write a handy .bashrc alias block ─────────────────────────
info "Adding Cassandra convenience aliases to ~/.bashrc..."

cat >> ~/.bashrc << 'ALIASES'

# ── Cassandra bastion aliases ─────────────────────────────────
alias cass-status='kubectl get pods -n cassandra -l app=cassandra -o wide'
alias cass-live='kubectl get svc cassandra -n cassandra -o jsonpath="{.spec.selector.slot}" && echo'
alias cass-logs-blue='kubectl logs -n cassandra -l slot=blue --tail=100 -f'
alias cass-logs-green='kubectl logs -n cassandra -l slot=green --tail=100 -f'

# Open cqlsh directly inside the live Cassandra pod (no port-forward needed from bastion)
cass-shell() {
  local LIVE_SLOT
  LIVE_SLOT=$(kubectl get svc cassandra -n cassandra \
    -o jsonpath='{.spec.selector.slot}' 2>/dev/null || echo "blue")
  echo "Connecting to cassandra-${LIVE_SLOT}-0 (live slot: $LIVE_SLOT)..."
  kubectl exec -it "cassandra-${LIVE_SLOT}-0" -n cassandra -- cqlsh
}

# Open cqlsh in a specific slot
cass-shell-blue()  { kubectl exec -it cassandra-blue-0  -n cassandra -- cqlsh; }
cass-shell-green() { kubectl exec -it cassandra-green-0 -n cassandra -- cqlsh; }

# Run nodetool on the live slot
cass-nodetool() {
  local LIVE_SLOT
  LIVE_SLOT=$(kubectl get svc cassandra -n cassandra \
    -o jsonpath='{.spec.selector.slot}' 2>/dev/null || echo "blue")
  kubectl exec -it "cassandra-${LIVE_SLOT}-0" -n cassandra -- nodetool "$@"
}

echo ""
echo "  Cassandra bastion ready. Quick commands:"
echo "    cass-status        — show pod health"
echo "    cass-live          — show active slot"
echo "    cass-shell         — open cqlsh on live slot"
echo "    cass-nodetool ring — run nodetool on live slot"
echo ""
ALIASES

success "Aliases written to ~/.bashrc."

# ── Done ─────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════"
echo "  ✅ Bastion setup complete!"
echo ""
echo "  From this bastion, connect to Cassandra with:"
echo "    cass-shell           ← live slot"
echo "    cass-shell-blue      ← directly to blue"
echo "    cass-shell-green     ← directly to green"
echo "    cass-nodetool status ← ring health"
echo "════════════════════════════════════════════════════"
