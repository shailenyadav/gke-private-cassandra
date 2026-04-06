#!/usr/bin/env bash
# ============================================================
# bastion/setup-registry.sh
# One-time setup: creates a private Artifact Registry repo and
# pushes the Cassandra image into it.
#
# ── Private GKE usage ────────────────────────────────────────
# Because GKE nodes have no public IP, they pull images via
# Cloud NAT → Artifact Registry.  Docker Hub is NEVER contacted
# at pod startup time — all images must be pre-loaded into AR.
#
# Two modes:
#
#   LAPTOP MODE (default):
#     Run from your local machine. Requires Docker to be running.
#     Pulls cassandra image from Docker Hub, pushes to Artifact Registry.
#     Usage:
#       ./bastion/setup-registry.sh               # push cassandra:4.1.4
#       ./bastion/setup-registry.sh 4.1.5         # push a different version
#       ./bastion/setup-registry.sh 4.1.5 --pin   # push + print digest
#
#   BASTION MODE (--from-bastion):
#     Run from inside the bastion VM (via connect-bastion.sh cmd).
#     The bastion uses Cloud NAT to reach Docker Hub, so no Docker
#     on your laptop is needed.
#     Usage:
#       ./bastion/connect-bastion.sh cmd \
#         "./bastion/setup-registry.sh 4.1.4 --from-bastion"
#
# After this runs, GKE nodes pull from your private Artifact Registry
# automatically — no imagePullSecrets, no Docker Hub rate limits.
# ============================================================

set -euo pipefail

# ══════════════════════════════════════════════════════════════
# CONFIG — must match values used in the K8s manifests
# ══════════════════════════════════════════════════════════════
GCP_PROJECT="YOUR_PROJECT_ID "                  # e.g. "my-gcp-project-123"
REGION="us-central1"
REPO_NAME="cassandra-images"
CASSANDRA_VERSION="${1:-4.1.4}" # override with: ./setup-registry.sh 4.1.5

# Parse flags from remaining arguments
FROM_BASTION=false
PIN_DIGEST=false
for arg in "${@:2}"; do
  case "$arg" in
    --from-bastion) FROM_BASTION=true ;;
    --pin)          PIN_DIGEST=true ;;
  esac
done
# ══════════════════════════════════════════════════════════════

info()    { echo ""; echo "▶ $*"; }
success() { echo "  ✅ $*"; }
warn()    { echo "  ⚠  $*"; }
die()     { echo ""; echo "  ❌ ERROR: $*"; exit 1; }

[[ -z "$GCP_PROJECT" ]] && die "Set GCP_PROJECT in the CONFIG block of this script."

REGISTRY="${REGION}-docker.pkg.dev"
FULL_REPO="${REGISTRY}/${GCP_PROJECT}/${REPO_NAME}"
SOURCE_IMAGE="cassandra:${CASSANDRA_VERSION}"
TARGET_IMAGE="${FULL_REPO}/cassandra:${CASSANDRA_VERSION}"

echo ""
echo "════════════════════════════════════════════════════"
echo "  Artifact Registry — Image Push"
echo "  Source  : $SOURCE_IMAGE  (Docker Hub)"
echo "  Target  : $TARGET_IMAGE"
if [[ "$FROM_BASTION" == "true" ]]; then
echo "  Mode    : bastion (bastion pulls via Cloud NAT)"
else
echo "  Mode    : laptop (requires local Docker)"
fi
echo "════════════════════════════════════════════════════"

# ── Guard: check Docker is available in laptop mode ──────────
if [[ "$FROM_BASTION" == "false" ]]; then
  if ! command -v docker &>/dev/null; then
    die "Docker is not installed/running on this machine.
  For a private GKE setup without local Docker, use:
    ./bastion/connect-bastion.sh cmd \\
      \"./bastion/setup-registry.sh $CASSANDRA_VERSION --from-bastion\"
  This runs the push from the bastion VM (which has Cloud NAT internet access)."
  fi
  if ! docker info &>/dev/null; then
    die "Docker daemon is not running. Start Docker Desktop and retry."
  fi
fi

gcloud config set project "$GCP_PROJECT"

# ── Step 1: Enable Artifact Registry API ─────────────────────
info "Enabling Artifact Registry API..."
gcloud services enable artifactregistry.googleapis.com \
  --project="$GCP_PROJECT" --quiet
success "API enabled."

# ── Step 2: Create the repository (idempotent) ────────────────
info "Creating Artifact Registry repository: $REPO_NAME..."
if gcloud artifacts repositories describe "$REPO_NAME" \
    --location="$REGION" \
    --project="$GCP_PROJECT" &>/dev/null; then
  echo "  Repository already exists — skipping creation."
else
  gcloud artifacts repositories create "$REPO_NAME" \
    --repository-format=docker \
    --location="$REGION" \
    --project="$GCP_PROJECT" \
    --description="Private Cassandra images for GKE blue-green deployment"
  success "Repository created: $FULL_REPO"
fi

# ── Step 3: Grant GKE node SA read access ─────────────────────
# GKE nodes use the Compute Engine default SA to pull images.
# We grant it Artifact Registry Reader on this specific repo.
info "Granting GKE node service account read access to the registry..."

PROJECT_NUMBER=$(gcloud projects describe "$GCP_PROJECT" \
  --format="value(projectNumber)")
COMPUTE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"

gcloud artifacts repositories add-iam-policy-binding "$REPO_NAME" \
  --location="$REGION" \
  --project="$GCP_PROJECT" \
  --member="serviceAccount:${COMPUTE_SA}" \
  --role="roles/artifactregistry.reader" \
  --quiet

success "Read access granted to: $COMPUTE_SA"

# ── Step 4: Install Docker on bastion if running in bastion mode ──
if [[ "$FROM_BASTION" == "true" ]]; then
  if ! command -v docker &>/dev/null; then
    info "Installing Docker on bastion (one-time)..."
    sudo apt-get update -qq
    sudo apt-get install -y -qq ca-certificates curl gnupg lsb-release
    sudo mkdir -p /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/debian/gpg \
      | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
      https://download.docker.com/linux/debian $(lsb_release -cs) stable" \
      | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
    sudo apt-get update -qq
    sudo apt-get install -y -qq docker-ce docker-ce-cli containerd.io
    sudo usermod -aG docker "$USER"
    success "Docker installed. You may need to re-login for group changes to take effect."
    # Use sudo docker for this session since group hasn't refreshed
    DOCKER_CMD="sudo docker"
  else
    DOCKER_CMD="docker"
  fi
else
  DOCKER_CMD="docker"
fi

# ── Step 5: Configure Docker auth for Artifact Registry ───────
info "Configuring Docker to authenticate with $REGISTRY..."
gcloud auth configure-docker "$REGISTRY" --quiet
success "Docker auth configured."

# ── Step 6: Pull from Docker Hub ─────────────────────────────
info "Pulling $SOURCE_IMAGE from Docker Hub..."
$DOCKER_CMD pull "$SOURCE_IMAGE"
success "Pull complete."

# ── Step 7: Re-tag and push to Artifact Registry ──────────────
info "Tagging as $TARGET_IMAGE..."
$DOCKER_CMD tag "$SOURCE_IMAGE" "$TARGET_IMAGE"

info "Pushing to Artifact Registry..."
$DOCKER_CMD push "$TARGET_IMAGE"
success "Push complete: $TARGET_IMAGE"

# ── Step 8: Optionally print the digest for manifest pinning ──
if [[ "$PIN_DIGEST" == "true" ]]; then
  echo ""
  info "Fetching image digest for manifest pinning..."
  DIGEST=$(gcloud artifacts docker images describe \
    "${TARGET_IMAGE}" \
    --format="value(image_summary.digest)" \
    --project="$GCP_PROJECT" 2>/dev/null || \
    $DOCKER_CMD inspect --format='{{index .RepoDigests 0}}' "$TARGET_IMAGE" | cut -d@ -f2)

  PINNED_IMAGE="${FULL_REPO}/cassandra@${DIGEST}"

  echo ""
  echo "  ┌─────────────────────────────────────────────────────────────┐"
  echo "  │  Pinned image reference (paste into your YAML manifests):   │"
  echo "  │                                                             │"
  echo "  │  image: ${PINNED_IMAGE}"
  echo "  │                                                             │"
  echo "  │  This digest is immutable — the image cannot be silently    │"
  echo "  │  overwritten. Recommended for production deployments.       │"
  echo "  └─────────────────────────────────────────────────────────────┘"
fi

# ── Done ─────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════"
echo "  ✅ Done! Update your manifests:"
echo ""
echo "  In 01-cassandra-blue.yaml and 02-cassandra-green.yaml,"
echo "  replace YOUR_PROJECT with: $GCP_PROJECT"
echo ""
echo "  The image line should read:"
echo "    image: ${TARGET_IMAGE}"
echo ""
echo "  For private GKE: nodes pull via Cloud NAT → Artifact Registry."
echo "  No imagePullSecrets needed (Workload Identity handles auth)."
echo ""
echo "  To pin to an immutable digest (recommended for prod):"
echo "    ./bastion/setup-registry.sh $CASSANDRA_VERSION --pin"
echo "════════════════════════════════════════════════════"
