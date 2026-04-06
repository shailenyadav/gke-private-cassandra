# Private GKE Cassandra Blue-Green Deployment

## Overview
This project contains scripts and Kubernetes manifests to provision a **fully private** Google Kubernetes Engine (GKE) cluster and seamlessly deploy Apache Cassandra using a robust **Blue-Green deployment strategy**. The architecture is designed with a "security-first" approach that ensures zero public internet exposure.

## Architecture Highlights
- **Dedicated Custom VPC:** Removes default-allow rules, strictly enforces tightly scoped firewall rules (no `0.0.0.0/0` ingress).
- **Private GKE Nodes:** Worker nodes do not possess public IP addresses. 
- **Internal API Server:** The Kubernetes API is reachable only from authorized internal networks.
- **IAP Bastion Host:** All `kubectl` operations and application updates are tunneled through an `e2-micro` bastion VM inside the VPC, accessible strictly via Google Cloud Identity-Aware Proxy (IAP).
- **Cloud NAT:** Enables essential outbound-only internet access for private GKE nodes (e.g., retrieving container images) without exposing them to inbound internet traffic.

## File & Script Overview

### 1. Cluster Provisioning (`cluster-setup.sh`)
Provisions the custom VPC, subnets, NAT gateways, explicit firewall configurations, and finally the private GKE cluster.
*Must be executed from your local workstation initially.*

### 2. Bastion Setup (`bastion/01-setup-bastion.sh`)
Creates a minimal, hardened bastion VM (no external IP, OS Login enabled) and provisions the dedicated Service Account necessary for orchestrating the cluster.
*Run this after `cluster-setup.sh`.*

### 3. Cassandra Orchestrator (`deploy.sh`)
Manages the application lifecycle and enforces the Blue-Green methodology. Because this cluster's API is private, **this script must be run from the Bastion host**.
- `./deploy.sh setup`: Initializes both Blue and Green slots.
- `./deploy.sh update <blue|green>`: Stages new configurations or images on the idle deployment.
- `./deploy.sh status`: Reports readiness and live traffic mapping for both slots.
- `./deploy.sh teardown`: Carefully destroys Cassandra resources when testing is concluded.

### 4. Cutover Automation (`switch-slot.sh`)
Instantly repoints the primary service connecting `blue` and `green` environments, enabling zero-downtime rollouts and immediate rollbacks.

### 5. Secure Connectivity (`connect.sh`)
Establishes a local, authenticated IAP TCP tunnel traversing the bastion in order to securely reach the Cassandra `ClusterIP` on port `9042`. Use this for local tools like `cqlsh` or Beekeeper Studio.

## Setup Instructions
Before running these scripts, review the **`CONFIG` block** at the top of the relevant bash files and update the placeholder parameters (like region, zone, subnet definitions) as necessary:
- `cluster-setup.sh`
- `bastion/01-setup-bastion.sh`
- `connect.sh`

> **Note on Sensitive Data:** Protective measures are established in this repository; placeholders such as `YOUR_PROJECT_ID ` or generic example emails (e.g., `user@example.com`) are used by default. Be mindful not to commit your actual working Google Cloud Project IDs or private email addresses to public repositories.

## Documentation & References
For further reading, architecture diagrams, or advanced configurations, please go through the documents available in the `../dox/` (or `dox/`) folder in the root repository.
