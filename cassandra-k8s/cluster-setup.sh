#!/usr/bin/env bash
# ============================================================
# cluster-setup.sh
# Provisions a FULLY PRIVATE GKE cluster for Cassandra on a
# dedicated custom VPC — no default-VPC permissive rules.
#
# "Fully private" means:
#   ✅ Dedicated custom VPC (no default-allow-ssh/rdp/internal)
#   ✅ GKE worker nodes have NO public IP addresses
#   ✅ Kubernetes API server endpoint is only reachable from
#      inside your VPC (no public internet access to kubectl)
#   ✅ Cloud NAT lets nodes pull images outbound (Artifact Registry)
#      without exposing them to inbound internet traffic
#   ✅ Only 3 tightly scoped firewall rules (IAP, GKE internal,
#      GCP health checks) — no 0.0.0.0/0 ingress anywhere
#
# Architecture after this runs:
#
#   Your laptop
#     └─▶ gcloud IAP tunnel (HTTPS)
#           └─▶ Bastion VM (cassandra-vpc, no public IP)
#                 ├─▶ kubectl → private GKE API server (VPC-only endpoint)
#                 └─▶ Cassandra pods (ClusterIP, VPC-only)
#
# IMPORTANT: Because the API server has no public endpoint,
# ALL kubectl / deploy.sh / switch-slot.sh commands must be run
# FROM THE BASTION, not from your local machine.
# Use: ./bastion/connect-bastion.sh cmd "./deploy.sh setup"
#
# Run order:
#   1. ./cluster-setup.sh          ← this file (run from your laptop)
#   2. ./bastion/01-setup-bastion.sh
#   3. SSH into bastion, then run deploy.sh from there
# ============================================================

set -euo pipefail

# ══════════════════════════════════════════════════════════════
# CONFIG — edit before running
# ══════════════════════════════════════════════════════════════
GCP_PROJECT="YOUR_PROJECT_ID "  # ← your GCP project ID
GCP_REGION="us-central1"
GCP_ZONE="us-central1-a"

CLUSTER_NAME="cassandra-poc-cluster"

NODE_COUNT=2
MACHINE_TYPE="e2-standard-2"

# ── Custom VPC ──────────────────────────────────────────────
# A dedicated VPC removes all default-VPC permissive firewall
# rules (default-allow-ssh, default-allow-rdp, default-allow-internal).
# Only the 3 rules below are created.
VPC_NAME="cassandra-vpc"
SUBNET_NAME="cassandra-subnet"

# Primary CIDR — bastion VM and GKE nodes live here
SUBNET_CIDR="10.10.0.0/24"

# Secondary ranges for GKE (pods and services)
# Must not overlap with SUBNET_CIDR or MASTER_CIDR
POD_CIDR="10.20.0.0/16"          # k8s pod IPs
SERVICE_CIDR="10.30.0.0/20"      # k8s service (ClusterIP) IPs
POD_RANGE_NAME="cassandra-pods"
SVC_RANGE_NAME="cassandra-services"

# /28 CIDR for the GKE control plane peering network.
# Must not overlap with SUBNET_CIDR, POD_CIDR, SERVICE_CIDR.
MASTER_CIDR="172.16.0.0/28"

# ── Cloud NAT ───────────────────────────────────────────────
NAT_ROUTER_NAME="cassandra-nat-router"
NAT_GATEWAY_NAME="cassandra-nat-gateway"

# ── Authorized Networks ─────────────────────────────────────
# Auto-detected from SUBNET_CIDR after VPC creation.
# Override here if needed: BASTION_SUBNET_CIDR="10.10.0.0/24"
BASTION_SUBNET_CIDR=""
# ══════════════════════════════════════════════════════════════

info()    { echo ""; echo "▶ $*"; }
success() { echo "  ✅ $*"; }
warn()    { echo "  ⚠  $*"; }
die()     { echo ""; echo "  ❌ ERROR: $*"; exit 1; }

echo ""
echo "════════════════════════════════════════════════════"
echo "  Private GKE Cluster Setup (Custom VPC)"
echo "  Project : $GCP_PROJECT"
echo "  Cluster : $CLUSTER_NAME"
echo "  VPC     : $VPC_NAME / $SUBNET_NAME ($SUBNET_CIDR)"
echo "  Zone    : $GCP_ZONE"
echo "════════════════════════════════════════════════════"

gcloud config set project "$GCP_PROJECT"

# ── Step 1: Enable required APIs ──────────────────────────────────────────
info "Enabling required GCP APIs..."
gcloud services enable \
  container.googleapis.com \
  compute.googleapis.com \
  iap.googleapis.com \
  artifactregistry.googleapis.com \
  --project="$GCP_PROJECT" \
  --quiet
success "APIs enabled."

# ── Step 2: Create custom VPC ─────────────────────────────────────────────
# custom-subnet-mode means GCP does NOT auto-create subnets in every region
# and does NOT add the permissive default firewall rules.
info "Creating custom VPC: $VPC_NAME..."
if gcloud compute networks describe "$VPC_NAME" \
    --project="$GCP_PROJECT" &>/dev/null; then
  echo "  VPC '$VPC_NAME' already exists — skipping."
else
  gcloud compute networks create "$VPC_NAME" \
    --project="$GCP_PROJECT" \
    --subnet-mode=custom \
    --mtu=1460 \
    --bgp-routing-mode=regional
  success "Custom VPC created: $VPC_NAME"
fi

# ── Step 3: Create subnet with secondary ranges for GKE ───────────────────
# The secondary ranges are required for GKE Alias IP (VPC-native cluster).
# Pods and services get IPs from these ranges — not from the node subnet.
info "Creating subnet: $SUBNET_NAME ($SUBNET_CIDR)..."
if gcloud compute networks subnets describe "$SUBNET_NAME" \
    --region="$GCP_REGION" \
    --project="$GCP_PROJECT" &>/dev/null; then
  echo "  Subnet '$SUBNET_NAME' already exists — skipping."
else
  gcloud compute networks subnets create "$SUBNET_NAME" \
    --project="$GCP_PROJECT" \
    --region="$GCP_REGION" \
    --network="$VPC_NAME" \
    --range="$SUBNET_CIDR" \
    --secondary-range="${POD_RANGE_NAME}=${POD_CIDR},${SVC_RANGE_NAME}=${SERVICE_CIDR}" \
    --enable-private-ip-google-access
  # --enable-private-ip-google-access: allows VMs with no external IP to reach
  # Google APIs (Artifact Registry, Cloud Logging, etc.) without Cloud NAT.
  # Cloud NAT is still needed for non-Google internet (e.g. Docker Hub pulls).
  success "Subnet created: $SUBNET_NAME"
  success "  Primary : $SUBNET_CIDR (nodes + bastion)"
  success "  Pods    : $POD_CIDR ($POD_RANGE_NAME)"
  success "  Services: $SERVICE_CIDR ($SVC_RANGE_NAME)"
fi

# ── Step 4: Firewall rules (minimal — zero 0.0.0.0/0 ingress) ────────────
#
# Rule 1: IAP SSH — only Cloud IAP's IP range can SSH to tagged bastion VM.
#         Source: 35.235.240.0/20 (Google's IAP forwarder range).
#         Target: VMs with tag "bastion" only.
FIREWALL_IAP="cassandra-allow-iap-ssh"
info "Firewall rule 1/3: IAP SSH ($FIREWALL_IAP)..."
if gcloud compute firewall-rules describe "$FIREWALL_IAP" \
    --project="$GCP_PROJECT" &>/dev/null; then
  echo "  Rule already exists — skipping."
else
  gcloud compute firewall-rules create "$FIREWALL_IAP" \
    --project="$GCP_PROJECT" \
    --network="$VPC_NAME" \
    --direction=INGRESS \
    --priority=1000 \
    --action=ALLOW \
    --rules=tcp:22 \
    --source-ranges="35.235.240.0/20" \
    --target-tags="bastion" \
    --description="Allow SSH only via Cloud IAP. No direct internet SSH."
  success "IAP SSH rule created."
fi

# Rule 2: GKE internal — nodes, pods, and services can talk to each other.
#         Source: node subnet + pod CIDR.
#         Target: all instances in the VPC (no tag filter — applies to all nodes).
FIREWALL_INTERNAL="cassandra-allow-gke-internal"
info "Firewall rule 2/3: GKE internal traffic ($FIREWALL_INTERNAL)..."
if gcloud compute firewall-rules describe "$FIREWALL_INTERNAL" \
    --project="$GCP_PROJECT" &>/dev/null; then
  echo "  Rule already exists — skipping."
else
  gcloud compute firewall-rules create "$FIREWALL_INTERNAL" \
    --project="$GCP_PROJECT" \
    --network="$VPC_NAME" \
    --direction=INGRESS \
    --priority=1000 \
    --action=ALLOW \
    --rules=all \
    --source-ranges="${SUBNET_CIDR},${POD_CIDR}" \
    --description="Allow all traffic between GKE nodes and pods. Required for cluster operation."
  success "GKE internal rule created."
fi

# Rule 3: GCP health checks — required if you use any GCP load balancers
#         or GKE HTTP health checks. Sources are Google's prober ranges.
FIREWALL_HEALTH="cassandra-allow-health-checks"
info "Firewall rule 3/3: GCP health checks ($FIREWALL_HEALTH)..."
if gcloud compute firewall-rules describe "$FIREWALL_HEALTH" \
    --project="$GCP_PROJECT" &>/dev/null; then
  echo "  Rule already exists — skipping."
else
  gcloud compute firewall-rules create "$FIREWALL_HEALTH" \
    --project="$GCP_PROJECT" \
    --network="$VPC_NAME" \
    --direction=INGRESS \
    --priority=1000 \
    --action=ALLOW \
    --rules="tcp:10256,tcp:80,tcp:443" \
    --source-ranges="35.191.0.0/16,130.211.0.0/22" \
    --description="Allow GCP health check probers. Required for GKE node health and LB backends."
  success "Health check rule created."
fi

# ── Step 5: Cloud NAT (outbound internet for private nodes) ───────────────
# Private nodes have no public IP, so they cannot reach the internet directly.
# Cloud NAT provides outbound-only internet access (no inbound allowed).
# Required for: Docker Hub pulls (when using --from-bastion), OS package updates.
# Note: Artifact Registry is reachable without NAT via Private Google Access,
#       but Cloud NAT is needed for Docker Hub (non-Google internet).
info "Creating Cloud NAT router: $NAT_ROUTER_NAME..."
if gcloud compute routers describe "$NAT_ROUTER_NAME" \
    --region="$GCP_REGION" --project="$GCP_PROJECT" &>/dev/null; then
  echo "  Router already exists — skipping."
else
  gcloud compute routers create "$NAT_ROUTER_NAME" \
    --region="$GCP_REGION" \
    --network="$VPC_NAME" \
    --project="$GCP_PROJECT"
  success "Cloud NAT router created."
fi

info "Creating Cloud NAT gateway: $NAT_GATEWAY_NAME..."
if gcloud compute routers nats describe "$NAT_GATEWAY_NAME" \
    --router="$NAT_ROUTER_NAME" \
    --region="$GCP_REGION" \
    --project="$GCP_PROJECT" &>/dev/null; then
  echo "  NAT gateway already exists — skipping."
else
  gcloud compute routers nats create "$NAT_GATEWAY_NAME" \
    --router="$NAT_ROUTER_NAME" \
    --region="$GCP_REGION" \
    --auto-allocate-nat-external-ips \
    --nat-all-subnet-ip-ranges \
    --project="$GCP_PROJECT"
  success "Cloud NAT gateway created. Private nodes can now reach internet outbound."
fi

# ── Step 6: Set authorized networks CIDR (subnet is now known) ────────────
if [[ -z "$BASTION_SUBNET_CIDR" ]]; then
  BASTION_SUBNET_CIDR="$SUBNET_CIDR"
  success "Authorized Networks CIDR: $BASTION_SUBNET_CIDR (from VPC subnet)"
fi

# ── Step 7: Create the private GKE cluster ───────────────────────────────
info "Creating private GKE cluster: $CLUSTER_NAME..."
echo "  This takes 5-10 minutes."

if gcloud container clusters describe "$CLUSTER_NAME" \
    --zone="$GCP_ZONE" --project="$GCP_PROJECT" &>/dev/null; then
  warn "Cluster '$CLUSTER_NAME' already exists — skipping creation."
  info "Ensuring bastion subnet is in authorized networks..."
  gcloud container clusters update "$CLUSTER_NAME" \
    --zone="$GCP_ZONE" \
    --project="$GCP_PROJECT" \
    --enable-master-authorized-networks \
    --master-authorized-networks="$BASTION_SUBNET_CIDR" \
    --quiet
  success "Authorized networks updated: $BASTION_SUBNET_CIDR"
else
  gcloud container clusters create "$CLUSTER_NAME" \
    --zone="$GCP_ZONE" \
    --project="$GCP_PROJECT" \
    --num-nodes="$NODE_COUNT" \
    --machine-type="$MACHINE_TYPE" \
    --network="$VPC_NAME" \
    --subnetwork="$SUBNET_NAME" \
    \
    `# ── VPC-native (Alias IP) — uses our named secondary ranges ────────` \
    --enable-ip-alias \
    --cluster-secondary-range-name="$POD_RANGE_NAME" \
    --services-secondary-range-name="$SVC_RANGE_NAME" \
    `# Pods and services get IPs from our dedicated CIDR ranges,` \
    `# not from the node subnet. Required for VPC-native clusters.` \
    \
    `# ── Private cluster flags ────────────────────────────────────────` \
    --enable-private-nodes \
    `# Nodes get no public IPs. All node traffic exits via Cloud NAT.` \
    \
    --enable-private-endpoint \
    `# API server has NO public endpoint. kubectl only works from inside VPC.` \
    `# All kubectl commands must run from the bastion.` \
    \
    --master-ipv4-cidr="$MASTER_CIDR" \
    `# /28 CIDR for the control plane peering network.` \
    `# Must not overlap with SUBNET_CIDR, POD_CIDR, or SERVICE_CIDR.` \
    \
    `# ── Authorized Networks ──────────────────────────────────────────` \
    --enable-master-authorized-networks \
    --master-authorized-networks="$BASTION_SUBNET_CIDR" \
    `# Only the bastion subnet can reach the private API server.` \
    `# 01-setup-bastion.sh will also pin the bastion VM's exact /32 IP.` \
    \
    `# ── Security hardening ───────────────────────────────────────────` \
    --enable-shielded-nodes \
    --shielded-secure-boot \
    --shielded-integrity-monitoring \
    \
    `# ── Workload Identity: pods authenticate to GCP APIs without SA keys ─` \
    --workload-pool="${GCP_PROJECT}.svc.id.goog" \
    \
    `# ── Logging & monitoring (modern flags — required on GKE 1.35+) ──────` \
    --logging=SYSTEM,WORKLOAD \
    --monitoring=SYSTEM,API_SERVER \
    \
    `# ── Node image: containerd runtime (no Docker daemon) ────────────` \
    --image-type="COS_CONTAINERD" \
    \
    `# ── Disable legacy endpoints ─────────────────────────────────────` \
    --no-enable-legacy-authorization \
    --no-enable-basic-auth \
    --metadata=disable-legacy-endpoints=true

  success "Private GKE cluster created."
fi

# ── Step 8: Configure kubectl credentials ───────────────────────────────
# --internal-ip is REQUIRED: writes the VPC-internal API server endpoint.
# Without it, kubeconfig points to the non-existent public endpoint.
info "Fetching cluster credentials (with --internal-ip)..."
gcloud container clusters get-credentials "$CLUSTER_NAME" \
  --zone="$GCP_ZONE" \
  --project="$GCP_PROJECT" \
  --internal-ip

success "kubeconfig written to ~/.kube/config (points to private API server)"

# ── Step 9: Verify (must be run from inside VPC / bastion) ───────────────
info "Attempting cluster connectivity check..."
if kubectl get nodes --request-timeout=8s &>/dev/null; then
  NODE_COUNT_ACTUAL=$(kubectl get nodes --no-headers | wc -l)
  success "Cluster reachable — $NODE_COUNT_ACTUAL node(s) found."
else
  echo ""
  warn "kubectl cannot reach the cluster from this machine."
  echo ""
  echo "  This is EXPECTED with a fully private GKE cluster."
  echo "  --enable-private-endpoint means the API server has NO public IP."
  echo "  All kubectl commands must come from inside the VPC (bastion VM)."
  echo ""
  echo "  Authorized Networks: $BASTION_SUBNET_CIDR"
  echo "  (only this subnet can reach the private Kubernetes API server)"
  echo ""
  echo "  Next step: provision the bastion, then all kubectl runs from there:"
  echo "    ./bastion/01-setup-bastion.sh"
  echo "    ./bastion/connect-bastion.sh cmd \"kubectl get nodes\""
fi

# ── Done ──────────────────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════"
echo "  ✅ Private cluster setup complete!"
echo ""
echo "  Custom VPC: $VPC_NAME"
echo "    Subnet   : $SUBNET_NAME ($SUBNET_CIDR)"
echo "    Pods     : $POD_CIDR"
echo "    Services : $SERVICE_CIDR"
echo ""
echo "  Firewall rules (only these 3, no 0.0.0.0/0 ingress):"
echo "    • $FIREWALL_IAP       — IAP SSH (35.235.240.0/20 → bastion:22)"
echo "    • $FIREWALL_INTERNAL  — GKE internal (nodes ↔ pods)"
echo "    • $FIREWALL_HEALTH    — GCP health checks"
echo ""
echo "  What's private:"
echo "    • GKE nodes   — no public IPs"
echo "    • API server  — VPC-internal endpoint only"
echo "    • Cassandra   — ClusterIP + NetworkPolicy"
echo "    • Bastion VM  — no public IP, IAP-only SSH"
echo ""
echo "  Next steps:"
echo "    1. ./bastion/01-setup-bastion.sh"
echo "    2. ./bastion/connect-bastion.sh"
echo "       (then from bastion): ./deploy.sh setup"
echo "    3. From your laptop:  ./connect.sh"
echo "       (auto-tunnels through IAP → Cassandra 9042)"
echo "════════════════════════════════════════════════════"
