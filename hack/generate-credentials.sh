#!/usr/bin/env bash
# Generate the OpenStack credential resources of a workload cluster namespace from a clouds.yaml.
#
# Usage:
#   ./hack/generate-credentials.sh --clouds-yaml <file> --namespace <ns> [options]
#
# Options:
#   --clouds-yaml <file>   clouds.yaml with the credentials (required)
#   --namespace <ns>       Namespace of the workload clusters (required)
#   --cloud-name <name>    Cloud in the clouds.yaml, must match the variable identityRef.cloudName
#                          (default: openstack)
#   --secret-name <name>   Name of the identity secret, must match the variable identityRef.name
#                          (default: openstack)
#   --cacert <file>        CA certificate of the OpenStack API (optional)
#   --crs-api-version <v>  API version of the ClusterResourceSet, v1beta2 or v1beta1
#                          (default: the newest one served by the management cluster, else v1beta2)
#   -h, --help             Show this help
#
# Generates, for the stacks that read the credentials from a clouds.yaml (openstack/scs from 1-33):
#   - the Namespace
#   - the secret <secret-name> with the clouds.yaml for the Cluster API provider OpenStack
#   - the secret clouds-yaml for the workload cluster (kube-system), delivered by a ClusterResourceSet
#     to all clusters of the namespace that carry the label managed-secret=cloud-config
#     (generate-resources.sh sets it)
#
# Replaces the openstack-csp-helper chart. The ClusterResourceSet CRD has to exist in the management
# cluster: EXP_CLUSTER_RESOURCE_SET=true clusterctl init --infrastructure openstack
#
# Output goes to stdout. Pipe to kubectl apply -f - or redirect to a file. It contains the credentials.
#
# Examples:
#   ./hack/generate-credentials.sh --clouds-yaml clouds.yaml --namespace my-tenant | kubectl apply -f -
#   ./hack/generate-credentials.sh --clouds-yaml clouds.yaml --namespace my-tenant --cacert ca.pem

set -euo pipefail

require_command() {
    local name="$1"

    if ! command -v "$name" >/dev/null 2>&1; then
        echo "$name not found. Please install $name and try again." >&2
        exit 1
    fi
}

usage() {
    sed -n '2,/^$/s/^# \?//p' "$0"
    exit "${1:-1}"
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --clouds-yaml)      [[ $# -ge 2 ]] || { echo "Error: $1 requires a value" >&2; usage; }; CLOUDS_YAML="$2"; shift 2 ;;
            --namespace)        [[ $# -ge 2 ]] || { echo "Error: $1 requires a value" >&2; usage; }; NAMESPACE="$2"; shift 2 ;;
            --cloud-name)       [[ $# -ge 2 ]] || { echo "Error: $1 requires a value" >&2; usage; }; CLOUD_NAME="$2"; shift 2 ;;
            --secret-name)      [[ $# -ge 2 ]] || { echo "Error: $1 requires a value" >&2; usage; }; SECRET_NAME="$2"; shift 2 ;;
            --cacert)           [[ $# -ge 2 ]] || { echo "Error: $1 requires a value" >&2; usage; }; CACERT="$2"; shift 2 ;;
            --crs-api-version)  [[ $# -ge 2 ]] || { echo "Error: $1 requires a value" >&2; usage; }; CRS_API_VERSION="$2"; shift 2 ;;
            -h|--help)          usage 0 ;;
            *)                  echo "Unknown argument: $1" >&2; usage ;;
        esac
    done
}

b64() {
    base64 | tr -d '\n'
}

detect_crs_api_version() {
    local served=""

    if command -v kubectl >/dev/null 2>&1; then
        served=$(kubectl get crd clusterresourcesets.addons.cluster.x-k8s.io \
            -o jsonpath='{range .spec.versions[?(@.served==true)]}{.name}{"\n"}{end}' 2>/dev/null || true)
    fi

    if grep -qx v1beta2 <<<"$served"; then
        echo v1beta2
    elif grep -qx v1beta1 <<<"$served"; then
        echo v1beta1
    else
        echo v1beta2
    fi
}

CLOUDS_YAML=""
NAMESPACE=""
CLOUD_NAME="openstack"
SECRET_NAME="openstack"
CACERT=""
CRS_API_VERSION=""

parse_args "$@"

require_command yq
require_command base64

if [[ -z "$CLOUDS_YAML" || -z "$NAMESPACE" ]]; then
    echo "Error: --clouds-yaml and --namespace are required" >&2
    usage
fi

if [[ ! -f "$CLOUDS_YAML" ]]; then
    echo "Error: clouds.yaml not found: $CLOUDS_YAML" >&2
    exit 1
fi

if [[ -n "$CACERT" && ! -f "$CACERT" ]]; then
    echo "Error: CA certificate not found: $CACERT" >&2
    exit 1
fi

if [[ "$(CLOUD_NAME="$CLOUD_NAME" yq '.clouds | has(strenv(CLOUD_NAME))' "$CLOUDS_YAML")" != "true" ]]; then
    echo "Error: cloud '$CLOUD_NAME' not found in $CLOUDS_YAML. Available:" >&2
    yq '.clouds | keys | .[]' "$CLOUDS_YAML" | sed 's/^/  /' >&2
    echo "Use --cloud-name, and set the variable identityRef.cloudName of the Cluster accordingly." >&2
    exit 1
fi

if [[ -z "$CRS_API_VERSION" ]]; then
    CRS_API_VERSION="$(detect_crs_api_version)"
fi

CLOUDS_B64="$(b64 < "$CLOUDS_YAML")"
CACERT_B64=""
CACERT_INNER=""
CACERT_OUTER=""
if [[ -n "$CACERT" ]]; then
    CACERT_B64="$(b64 < "$CACERT")"
    CACERT_INNER="  cacert: ${CACERT_B64}"
    CACERT_OUTER="  cacert: ${CACERT_B64}"
fi

# The secret as it is created in the workload cluster, wrapped into the resource-set secret
WORKLOAD_SECRET_B64="$(b64 <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: clouds-yaml
  namespace: kube-system
type: Opaque
data:
  clouds.yaml: ${CLOUDS_B64}
${CACERT_INNER}
EOF
)"

cat <<EOF
---
apiVersion: v1
kind: Namespace
metadata:
  name: ${NAMESPACE}
---
apiVersion: v1
kind: Secret
metadata:
  name: ${SECRET_NAME}
  namespace: ${NAMESPACE}
  labels:
    # transfer the secret with clusterctl move
    clusterctl.cluster.x-k8s.io/move: ""
type: Opaque
data:
  clouds.yaml: ${CLOUDS_B64}
${CACERT_OUTER}
---
apiVersion: v1
kind: Secret
metadata:
  name: clouds-yaml-resource-set
  namespace: ${NAMESPACE}
type: addons.cluster.x-k8s.io/resource-set
data:
  clouds-yaml: ${WORKLOAD_SECRET_B64}
---
apiVersion: addons.cluster.x-k8s.io/${CRS_API_VERSION}
kind: ClusterResourceSet
metadata:
  name: clouds-yaml
  namespace: ${NAMESPACE}
spec:
  strategy: Reconcile
  clusterSelector:
    matchLabels:
      managed-secret: cloud-config
  resources:
    - name: clouds-yaml-resource-set
      kind: Secret
EOF
