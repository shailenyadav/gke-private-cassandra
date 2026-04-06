#!/usr/bin/env bash
# ============================================================
# bastion/01-setup-bastion.sh
# Provisions a minimal, hardened GCP bastion VM for Cassandra
# access via Cloud IAP TCP tunneling.
#
# Architecture:
#   Your laptop
#     └─▶ gcloud IAP tunnel (HTTPS, authenticated)
#           └─▶ Bastion VM (no public IP, same VPC as GKE)
#                 └─▶ kubectl exec / port-forward → Cassandra pod
#
# What this script creates:
#   1. A dedicated service account (least-privilege)
#   2. A GCE firewall rule allowing IAP ingress on port 22 only
#   3. An e2-micro VM (free-tier eligible) with no external IP
#   4. IAP tunnel access binding for your user account
#
# Production notes:
#   • OS Login is enabled — SSH keys are managed by GCP IAM,
#     not manually distributed. Add teammates by granting them
#     roles/iap.tunnelResourceAccessor + roles/compute.osLogin.
#   • All bastion SSH sessions appear in Cloud Audit Logs
#     (cloudaudit.googleapis.com/activity) automatically.
#   • The VM has no external IP — it cannot initiate outbound
#     internet connections without Cloud NAT, reducing blast radius.
#   • For production, consider replacing e2-micro with e2-small
#     and enabling Shielded VM options.
#
# Usage:
#   Edit the CONFIG block below, then:
#   ./bastion/01-setup-bastion.sh
# ============================================================

set -euo pipefail

# ══════════════════════════════════════════════════════════════
# CONFIG — edit these before running
# ══════════════════════════════════════════════════════════════
GCP_PROJECT="YOUR_PROJECT_ID "          # e.g. "my-gcp-project-123"
GCP_REGION="us-central1"
GCP_ZONE="us-central1-a"
GKE_CLUSTER_NAME="cassandra-poc-cluster"  # must match CLUSTER_NAME in cluster-setup.sh

# Must match VPC_NAME and SUBNET_NAME in cluster-setup.sh
GKE_NETWORK="cassandra-vpc"
GKE_SUBNETWORK="cassandra-subnet"

BASTION_NAME="cassandra-bastion"
BASTION_SA_NAME="cassandra-bastion-sa"
BASTION_MACHINE_TYPE="e2-micro"   # free-tier eligible; use e2-small for prod

# Google Group — all members get IAP + OS Login access automatically.
# Add/remove teammates by managing the group, not re-running this script.
YOUR_GROUP="YOUR_GROUP_EMAIL_ADDRESS"
YOUR_EMAIL="$YOUR_GROUP"   # alias so the rest of the script works unchanged
# ══════════════════════════════════════════════════════════════

# ── Validation ────────────────────────────────────────────────
info()    { echo ""; echo "▶ $*"; }
success() { echo "  ✅ $*"; }
die()     { echo ""; echo "  ❌ ERROR: $*"; exit 1; }

[[ -z "$GCP_PROJECT" ]]      && die "Set GCP_PROJECT in the CONFIG block."
[[ -z "$GKE_CLUSTER_NAME" ]] && die "Set GKE_CLUSTER_NAME in the CONFIG block."
[[ -z "$YOUR_EMAIL" ]]       && die "Set YOUR_EMAIL in the CONFIG block."

echo ""
echo "════════════════════════════════════════════════════"
echo "  Cassandra Bastion — GCP IAP Setup"
echo "  Project : $GCP_PROJECT"
echo "  Zone    : $GCP_ZONE"
echo "  VM name : $BASTION_NAME"
echo "════════════════════════════════════════════════════"

gcloud config set project "$GCP_PROJECT"

# ── Step 1: Enable required APIs ─────────────────────────────
info "Enabling required GCP APIs..."
gcloud services enable \
  compute.googleapis.com \
  iap.googleapis.com \
  container.googleapis.com \
  --project="$GCP_PROJECT" \
  --quiet
success "APIs enabled."

# ── Step 2: Create a dedicated service account ────────────────
info "Creating bastion service account: $BASTION_SA_NAME..."

BASTION_SA_EMAIL="${BASTION_SA_NAME}@${GCP_PROJECT}.iam.gserviceaccount.com"

if gcloud iam service-accounts describe "$BASTION_SA_EMAIL" \
    --project="$GCP_PROJECT" &>/dev/null; then
  echo "  Service account already exists — skipping creation."
else
  gcloud iam service-accounts create "$BASTION_SA_NAME" \
    --display-name="Cassandra Bastion Service Account" \
    --project="$GCP_PROJECT"
  success "Service account created: $BASTION_SA_EMAIL"
fi

# Grant the SA the minimum roles needed to call kubectl against GKE
# roles/container.developer  → read/exec pods, port-forward
# roles/logging.logWriter    → write bastion activity to Cloud Logging
for ROLE in roles/container.developer roles/logging.logWriter; do
  gcloud projects add-iam-policy-binding "$GCP_PROJECT" \
    --member="serviceAccount:$BASTION_SA_EMAIL" \
    --role="$ROLE" \
    --quiet
done
success "IAM roles bound to service account."

# ── Step 3: Verify custom VPC exists (created by cluster-setup.sh) ──────────
info "Verifying custom VPC '$GKE_NETWORK' exists..."
if ! gcloud compute networks describe "$GKE_NETWORK" \
    --project="$GCP_PROJECT" &>/dev/null; then
  die "VPC '$GKE_NETWORK' not found. Run ./cluster-setup.sh first to create the VPC, subnet, and firewall rules."
fi
success "VPC '$GKE_NETWORK' found."

# NOTE: The IAP SSH firewall rule (35.235.240.0/20 → bastion:22) was already
# created by cluster-setup.sh as 'cassandra-allow-iap-ssh'. No need to
# re-create it here.

# ── Step 4: Create the bastion VM ────────────────────────────
info "Creating bastion VM: $BASTION_NAME..."

if gcloud compute instances describe "$BASTION_NAME" \
    --zone="$GCP_ZONE" \
    --project="$GCP_PROJECT" &>/dev/null; then
  echo "  VM '$BASTION_NAME' already exists — skipping creation."
else
  gcloud compute instances create "$BASTION_NAME" \
    --project="$GCP_PROJECT" \
    --zone="$GCP_ZONE" \
    --machine-type="$BASTION_MACHINE_TYPE" \
    --network="$GKE_NETWORK" \
    --subnet="$GKE_SUBNETWORK" \
    --no-address \
    --service-account="$BASTION_SA_EMAIL" \
    --scopes="cloud-platform" \
    --image-family="debian-12" \
    --image-project="debian-cloud" \
    --boot-disk-size="20GB" \
    --boot-disk-type="pd-standard" \
    --tags="bastion" \
    --metadata="enable-oslogin=TRUE" \
    --shielded-secure-boot \
    --shielded-vtpm \
    --shielded-integrity-monitoring \
    --description="Cassandra IAP bastion — no public IP, OS Login enabled"
  success "VM created: $BASTION_NAME"
fi

# ── Step 4b: Authorize the bastion's IP on the private GKE API server ──────
# With --enable-private-endpoint, only whitelisted Authorized Networks can
# reach the Kubernetes API server.  We add the bastion VM's exact internal IP
# (/32) so kubectl works from the bastion but nowhere else.
info "Fetching bastion VM internal IP..."
BASTION_IP=$(gcloud compute instances describe "$BASTION_NAME" \
  --zone="$GCP_ZONE" \
  --project="$GCP_PROJECT" \
  --format="value(networkInterfaces[0].networkIP)" | tr -d '\r')

if [[ -z "$BASTION_IP" ]]; then
  warn "Could not detect bastion IP — skipping authorized-networks update."
  warn "Run manually: gcloud container clusters update $GKE_CLUSTER_NAME \\"
  warn "  --master-authorized-networks=<BASTION_IP>/32 --zone=$GCP_ZONE"
else
  info "Authorizing bastion IP $BASTION_IP/32 on GKE private API server..."
  # Retrieve existing authorized CIDRs so we don't wipe them out
  # - tr -d '\r' strips Windows carriage returns (Git Bash)
  # - tr ';' ',' converts gcloud's array output (semicolon) to comma
  EXISTING_AUTH=$(gcloud container clusters describe "$GKE_CLUSTER_NAME" \
    --zone="$GCP_ZONE" \
    --project="$GCP_PROJECT" \
    --format="value(masterAuthorizedNetworksConfig.cidrBlocks[].cidrBlock)" \
    2>/dev/null | tr -d '\r' | tr ';' ',' | tr '\n' ',' | sed 's/,$//' || true)

  if [[ -n "$EXISTING_AUTH" ]]; then
    MERGED_CIDRS="${EXISTING_AUTH},${BASTION_IP}/32"
  else
    MERGED_CIDRS="${BASTION_IP}/32"
  fi

  gcloud container clusters update "$GKE_CLUSTER_NAME" \
    --zone="$GCP_ZONE" \
    --project="$GCP_PROJECT" \
    --enable-master-authorized-networks \
    --master-authorized-networks="$MERGED_CIDRS" \
    --quiet
  success "Authorized Networks updated: $MERGED_CIDRS"
fi

# ── Step 5: Grant your account IAP tunnel access ──────────────
info "Granting IAP tunnel access to $YOUR_EMAIL..."

gcloud projects add-iam-policy-binding "$GCP_PROJECT" \
  --member="group:$YOUR_EMAIL" \
  --role="roles/iap.tunnelResourceAccessor" \
  --quiet

# OS Login role lets the group members actually log in via SSH
gcloud projects add-iam-policy-binding "$GCP_PROJECT" \
  --member="group:$YOUR_EMAIL" \
  --role="roles/compute.osLogin" \
  --quiet

success "IAP + OS Login access granted to group: $YOUR_EMAIL."

# ── Step 6: Install tools on the bastion ─────────────────────
info "Uploading tool-installer to bastion..."

# Wait for the VM's SSH to be ready (OS Login can take ~30s on first boot)
echo "  Waiting 30s for VM to initialise..."
sleep 30

gcloud compute scp \
  "$(dirname "$0")/02-install-tools.sh" \
  "${BASTION_NAME}:/tmp/install-tools.sh" \
  --tunnel-through-iap \
  --zone="$GCP_ZONE" \
  --project="$GCP_PROJECT" \
  --quiet

gcloud compute ssh "$BASTION_NAME" \
  --tunnel-through-iap \
  --zone="$GCP_ZONE" \
  --project="$GCP_PROJECT" \
  --quiet \
  --command="chmod +x /tmp/install-tools.sh && /tmp/install-tools.sh '$GCP_PROJECT' '$GCP_ZONE' '$GKE_CLUSTER_NAME' && rm -f /tmp/install-tools.sh"

success "Tools installed on bastion."

# ── Done ──────────────────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════"
echo "  ✅ Bastion setup complete!"
echo ""
echo "  Bastion VM : $BASTION_NAME"
echo "  Network    : $GKE_NETWORK / $GKE_SUBNETWORK"
echo "  Access     : IAP only (no public IP)"
echo ""
echo "  Access group : $YOUR_GROUP"
echo "  All members of this group can SSH to the bastion via IAP."
echo ""
echo "  Connect now:"
echo "    ./bastion/connect-bastion.sh"
echo ""
echo "  ── Team access management ──────────────────────────"
echo "  To add a teammate: add them to the Google Group"
echo "    https://groups.google.com/g/cassandra-team"
echo ""
echo "  To grant access to an individual (outside the group):"
echo "    gcloud projects add-iam-policy-binding $GCP_PROJECT \\"
echo "      --member='user:newuser@example.com' \\"
echo "      --role='roles/iap.tunnelResourceAccessor'"
echo "    gcloud projects add-iam-policy-binding $GCP_PROJECT \\"
echo "      --member='user:newuser@example.com' \\"
echo "      --role='roles/compute.osLogin'"
echo "════════════════════════════════════════════════════"

