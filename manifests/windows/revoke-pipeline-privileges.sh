#!/bin/bash
#
# Revoke privileged grants left by the customer-managed Windows pipeline path.
# Keeps the golden image (DataSource / PVC / DV) intact.
#
# Run after the PipelineRun reaches a terminal state (Succeeded or Failed).
#
set -euo pipefail

NS="${GOLDEN_IMAGE_NAMESPACE:-validation-os-images}"

echo "Revoking pipeline privileges in namespace ${NS}..."

oc adm policy remove-scc-from-user privileged -z pipeline -n "${NS}" 2>/dev/null || true
oc adm policy remove-role-from-user edit -z pipeline -n "${NS}" 2>/dev/null || true
oc delete rolebinding pipeline-edit -n "${NS}" --ignore-not-found
oc delete clusterrolebinding validation-pipeline-privileged-scc --ignore-not-found
oc delete serviceaccount pipeline -n "${NS}" --ignore-not-found

echo "Removing in-cluster OpenSSH MSI file server..."
oc adm policy remove-scc-from-user anyuid -z openssh-msi-server -n "${NS}" 2>/dev/null || true
oc delete pod openssh-msi-server -n "${NS}" --ignore-not-found --wait=true --timeout=60s 2>/dev/null || true
oc delete service openssh-msi-server -n "${NS}" --ignore-not-found
oc delete serviceaccount openssh-msi-server -n "${NS}" --ignore-not-found

echo "Privileges revoked. DataSource/PVC/DV in ${NS} were left untouched."
echo "Next: STORAGE_CLASS=<sc> $(dirname "$0")/verify-golden-image-ssh.sh"
