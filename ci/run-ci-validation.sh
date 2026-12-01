#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

echo "=== Cleaning ocp-virt-validation namespace ==="
oc delete namespace ocp-virt-validation || true

# Build and push image only if OCP_VIRT_VALIDATION_IMAGE is not defined
if [ -z "${OCP_VIRT_VALIDATION_IMAGE:-}" ]; then
  echo "=== OCP_VIRT_VALIDATION_IMAGE not defined, building and pushing image ==="
  OCP_VIRT_VALIDATION_IMAGE=$("${SCRIPT_DIR}/build-and-push-image.sh" | tail -n 1)
  export OCP_VIRT_VALIDATION_IMAGE
else
  echo "=== Using provided image: ${OCP_VIRT_VALIDATION_IMAGE} ==="
fi

# Set environment variables with defaults
DRY_RUN="${DRY_RUN:-true}"
OCP_VIRT_VALIDATION_TIMEOUT="${OCP_VIRT_VALIDATION_TIMEOUT:-10m}"
ACCEPT_WINDOWS_EULA="${ACCEPT_WINDOWS_EULA:-false}"

echo "=== Generating and applying validation checkup manifests ==="
DRY_RUN="${DRY_RUN}" \
OCP_VIRT_VALIDATION_IMAGE="${OCP_VIRT_VALIDATION_IMAGE}" \
ACCEPT_WINDOWS_EULA="${ACCEPT_WINDOWS_EULA}" \
  ${REPO_ROOT}/manifests/run/generate.sh | oc apply -f -

echo "=== Waiting for job to complete (timeout: ${OCP_VIRT_VALIDATION_TIMEOUT}) ==="
JOB_COMPLETE=false
if oc wait --for=condition=complete --timeout="${OCP_VIRT_VALIDATION_TIMEOUT}" job -n ocp-virt-validation -l app=ocp-virt-validation; then
  JOB_COMPLETE=true
else
  echo "Warning: Job did not reach Complete within ${OCP_VIRT_VALIDATION_TIMEOUT}"
  echo "Job status:"
  oc get job -n ocp-virt-validation -l app=ocp-virt-validation -o wide || true
  echo ""
  echo "Job describe:"
  oc describe job -n ocp-virt-validation -l app=ocp-virt-validation || true
  echo ""
  echo "Pods:"
  oc get pods -n ocp-virt-validation -o wide || true
  echo ""
  echo "Pod describe:"
  oc describe pods -n ocp-virt-validation -l app=ocp-virt-validation || true
  echo ""
  echo "Pod logs:"
  oc logs -n ocp-virt-validation -l app=ocp-virt-validation --all-containers --tail=200 || true
  echo ""
  echo "ConfigMaps:"
  oc get configmap -n ocp-virt-validation || true
fi

echo "=== Getting timestamp from job ==="
TIMESTAMP=$(oc -n ocp-virt-validation get job --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].spec.template.spec.containers[?(@.name=="ocp-virt-validation-checkup")].env[?(@.name=="TIMESTAMP")].value}')
echo "> Timestamp: ${TIMESTAMP}"

if [ -z "${TIMESTAMP}" ]; then
  echo "Error: TIMESTAMP is empty, cannot verify results"
  exit 1
fi

CM_NAME="ocp-virt-validation-${TIMESTAMP}"

# Source of truth is the results ConfigMap. A late SIGTERM can leave the Job
# Failed/BackoffLimitExceeded even after a fully green summary was published.
if [ "${JOB_COMPLETE}" != "true" ]; then
  echo "=== Job not Complete; checking whether results ConfigMap was published ==="
  if ! oc get configmap "${CM_NAME}" -n ocp-virt-validation &>/dev/null; then
    echo "Error: Job failed and ConfigMap '${CM_NAME}' was not found"
    exit 1
  fi
  echo "> Found ConfigMap '${CM_NAME}' after non-Complete Job; continuing with result verification"
else
  echo "=== Verifying job completed successfully ==="
  JOB_STATUS=$(oc get job -n ocp-virt-validation -l app=ocp-virt-validation -o jsonpath='{.items[0].status.conditions[?(@.type=="Complete")].status}')
  if [ "${JOB_STATUS}" != "True" ]; then
    echo "Error: Job did not complete successfully"
    echo "Job status:"
    oc get job -n ocp-virt-validation -l app=ocp-virt-validation -o yaml
    exit 1
  fi

  echo "=== Verifying pod completed successfully ==="
  POD_STATUS=$(oc get pod -n ocp-virt-validation -l app=ocp-virt-validation -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)
  if [ "${POD_STATUS}" != "Succeeded" ]; then
    echo "Warning: Pod phase is '${POD_STATUS:-unknown}' after Complete Job; continuing because ConfigMap is authoritative"
  else
    echo "> Job and pod completed successfully"
  fi
fi

echo "=== Verifying configMap results ==="
"${SCRIPT_DIR}/verify-configmap.sh" "${CM_NAME}"

echo "=== Downloading result artifacts ==="
TIMESTAMP="${TIMESTAMP}" "${SCRIPT_DIR}/download-results.sh"

echo "=== Verifying result artifacts ==="
"${SCRIPT_DIR}/verify-results.sh" "${REPO_ROOT}/_out"

echo "=== Validation checkup completed successfully ==="
