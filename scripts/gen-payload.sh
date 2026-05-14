#!/bin/bash
# Generate a HyperFleet cluster payload JSON from setup-infra.sh output.
#
# Reads iam-config.json and infra-config.json from the output directory,
# combines them with sensible defaults, and writes a ready-to-use payload.
#
# The cluster name is also used as the infra-id (and to locate the
# output/<cluster-name>/ directory from setup-infra.sh).
#
# Usage:
#   ./gen-payload.sh <cluster-name> [options]
#
# Options:
#   --infra-id <id>           Override infra-id (default: same as cluster-name)
#   --network <name>          VPC network name (default: from infra-config.json)
#   --subnet <name>           Subnet name (default: from infra-config.json)
#   --endpoint-access <mode>  Private or PublicAndPrivate (default: PublicAndPrivate)
#   --signing-key             Include base64-encoded signing key in spec.signingKey
#   --issuer-base-url <url>   Base URL for OIDC issuer (default: derived from project)
#   --version <ver>           OCP version string for spec.release.version (e.g. 4.18.0)
#   --channel-group <group>   Cincinnati channel group for spec.release.channelGroup
#                             (e.g. stable, fast, candidate, eus). Required by the
#                             version-resolution-adapter to resolve release images.
#   --label <key=value>       Add a label (repeatable)
#   --test-label <value>      Shorthand for --label test=<value>
#   --output <path>           Output file path (default: <cluster-name>-payload.json)
#
# Examples:
#   # Minimal — uses cluster name as infra-id
#   ./gen-payload.sh hctest20
#
#   # Use a different infra-id (e.g. cluster name has hyphens)
#   ./gen-payload.sh hc-test20 --infra-id hctest20
#
#   # Override network (e.g. using MC's existing VPC)
#   ./gen-payload.sh hctest20 \
#     --network dev-mgt-us-c1-vpc --subnet dev-mgt-us-c1-vpc-psc-subnet-0
#
#   # Include version + channelGroup for version-resolution-adapter
#   ./gen-payload.sh hctest20 --version 4.18.0 --channel-group stable
#
#   # Include the signing key so adapter-signing-key uses it instead of generating
#   ./gen-payload.sh hctest20 --signing-key --test-label "e2e-v2"

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ---------------------------------------------------------------------------
# Parse arguments
# ---------------------------------------------------------------------------
CLUSTER_NAME="${1:?Usage: $0 <cluster-name> [options]}"
shift 1

INFRA_ID=""
NETWORK_OVERRIDE=""
SUBNET_OVERRIDE=""
ENDPOINT_ACCESS="PublicAndPrivate"
INCLUDE_SIGNING_KEY=false
ISSUER_BASE_URL=""
RELEASE_VERSION=""
CHANNEL_GROUP=""
OUTPUT_FILE=""
EXTRA_LABELS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --infra-id)        INFRA_ID="$2"; shift 2 ;;
    --network)         NETWORK_OVERRIDE="$2"; shift 2 ;;
    --subnet)          SUBNET_OVERRIDE="$2"; shift 2 ;;
    --endpoint-access) ENDPOINT_ACCESS="$2"; shift 2 ;;
    --signing-key)     INCLUDE_SIGNING_KEY=true; shift ;;
    --issuer-base-url) ISSUER_BASE_URL="$2"; shift 2 ;;
    --version)         RELEASE_VERSION="$2"; shift 2 ;;
    --channel-group)   CHANNEL_GROUP="$2"; shift 2 ;;
    --label)           EXTRA_LABELS+=("$2"); shift 2 ;;
    --test-label)      EXTRA_LABELS+=("test=$2"); shift 2 ;;
    --output)          OUTPUT_FILE="$2"; shift 2 ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

INFRA_ID="${INFRA_ID:-$CLUSTER_NAME}"

# ---------------------------------------------------------------------------
# Locate input files
# ---------------------------------------------------------------------------
INPUT_DIR="${SCRIPT_DIR}/output/${INFRA_ID}"
IAM_CONFIG="${INPUT_DIR}/iam-config.json"
INFRA_CONFIG="${INPUT_DIR}/infra-config.json"
SIGNING_KEY_B64="${INPUT_DIR}/signing-key-base64.txt"

if [[ ! -f "$IAM_CONFIG" ]]; then
  echo "ERROR: ${IAM_CONFIG} not found."
  echo "Run setup-infra.sh first: ./setup-infra.sh ${INFRA_ID} <project-id>"
  exit 1
fi

OUTPUT_FILE="${OUTPUT_FILE:-${SCRIPT_DIR}/${CLUSTER_NAME}-payload.json}"

# ---------------------------------------------------------------------------
# Build payload
# ---------------------------------------------------------------------------
python3 -c "
import json, sys, uuid, os

cluster_name    = sys.argv[1]
infra_id        = sys.argv[2]
endpoint        = sys.argv[3]
network_ovr     = sys.argv[4]
subnet_ovr      = sys.argv[5]
include_key     = sys.argv[6] == 'true'
issuer_base_arg = sys.argv[7]
output_file     = sys.argv[8]
iam_path        = sys.argv[9]
infra_path      = sys.argv[10]
key_path        = sys.argv[11]
release_version = sys.argv[12]
channel_group   = sys.argv[13]
extra_labels    = sys.argv[14:]

# Load IAM config
with open(iam_path) as f:
    iam = json.load(f)

# Load infra config (optional — network values can be overridden)
infra = {}
if os.path.exists(infra_path):
    with open(infra_path) as f:
        infra = json.load(f)

# Resolve values
project_id     = iam.get('projectId', infra.get('projectId', ''))
project_number = iam.get('projectNumber', '')
region         = infra.get('region', 'us-central1')
network        = network_ovr or infra.get('networkName', '')
subnet         = subnet_ovr or infra.get('subnetName', '')

# Derive issuer base URL from the region project ID if not explicitly provided.
# Format: https://oidc.{region-project-id}.dev.gcp-hcp.devshift.net
# The region project ID is extracted from the IAM config's projectId field by
# replacing the 'mgt' segment with 'reg' (the OIDC proxy runs on the region cluster).
issuer_base = issuer_base_arg
if not issuer_base:
    reg_project = project_id.replace('-mgt-', '-reg-')
    issuer_base = f'https://oidc.{reg_project}.dev.gcp-hcp.devshift.net'

# WIF fields from IAM config
pool = iam.get('workloadIdentityPool', {})
sas  = iam.get('serviceAccounts', {})

# Build labels
labels = {'env': 'dev', 'shard': '1'}
for lbl in extra_labels:
    if '=' in lbl:
        k, v = lbl.split('=', 1)
        labels[k] = v

# Build spec
spec = {
    'infraID': infra_id,
    'issuerURL': f'https://hypershift-{infra_id}-oidc' if include_key else f'{issuer_base}/{infra_id}',
    'platform': {
        'type': 'GCP',
        'gcp': {
            'projectID': project_id,
            'region': region,
            'network': network,
            'subnet': subnet,
            'endpointAccess': endpoint,
            'workloadIdentity': {
                'projectNumber': project_number,
                'poolID': pool.get('poolId', ''),
                'providerID': pool.get('providerId', ''),
                'serviceAccountsRef': {
                    'controlPlaneEmail':    sas.get('ctrlplane-op', ''),
                    'nodePoolEmail':        sas.get('nodepool-mgmt', ''),
                    'cloudControllerEmail': sas.get('cloud-controller', ''),
                    'storageEmail':         sas.get('gcp-pd-csi', ''),
                    'imageRegistryEmail':   sas.get('image-registry', ''),
                    'networkEmail':         sas.get('cloud-network', ''),
                },
            },
        },
    },
    # 'clusterID': str(uuid.uuid4()),  # omit to let server use id (UUIDv7, valid RFC4122)
}

# Optionally include release spec (required by version-resolution-adapter)
if release_version or channel_group:
    spec['release'] = {}
    if release_version:
        spec['release']['version'] = release_version
    if channel_group:
        spec['release']['channelGroup'] = channel_group

# Optionally include signing key
if include_key and os.path.exists(key_path):
    with open(key_path) as f:
        spec['signingKey'] = f.read().strip()

payload = {
    'name': cluster_name,
    'labels': labels,
    'spec': spec,
    'kind': 'Cluster',
}

with open(output_file, 'w') as f:
    json.dump(payload, f, indent=2)
    f.write('\n')

print(f'Payload written to: {output_file}')
print(f'  Cluster      : {cluster_name}')
print(f'  Infra ID     : {infra_id}')
print(f'  Project      : {project_id}')
print(f'  Region       : {region}')
print(f'  Network      : {network}')
print(f'  Subnet       : {subnet}')
print(f'  IssuerURL    : {spec[\"issuerURL\"]}')
print(f'  ClusterID    : {spec.get(\"clusterID\", \"(not set - server should generate)\")}')
if release_version or channel_group:
    print(f'  Release      : version={release_version or \"(not set)\"} channelGroup={channel_group or \"(not set)\"}')
if include_key:
    print(f'  SigningKey   : included')
" \
  "$CLUSTER_NAME" \
  "$INFRA_ID" \
  "$ENDPOINT_ACCESS" \
  "$NETWORK_OVERRIDE" \
  "$SUBNET_OVERRIDE" \
  "$INCLUDE_SIGNING_KEY" \
  "$ISSUER_BASE_URL" \
  "$OUTPUT_FILE" \
  "$IAM_CONFIG" \
  "$INFRA_CONFIG" \
  "$SIGNING_KEY_B64" \
  "$RELEASE_VERSION" \
  "$CHANNEL_GROUP" \
  "${EXTRA_LABELS[@]+"${EXTRA_LABELS[@]}"}"
