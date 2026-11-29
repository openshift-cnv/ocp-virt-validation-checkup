#!/bin/bash
#
# Verify that a customer-managed Windows golden image has SSH listening on port 22.
# Do not advertise the image as usable for self-validation until this passes.
#
# Required:
#   STORAGE_CLASS — storage class used for the temporary verify clone
# Optional:
#   GOLDEN_IMAGE_NAMESPACE (default: validation-os-images)
#   GOLDEN_IMAGE_NAME (default: win2k22)
#   WIN_INSTANCE_TYPE (default: u1.large)
#
set -euo pipefail

NS="${GOLDEN_IMAGE_NAMESPACE:-validation-os-images}"
NAME="${GOLDEN_IMAGE_NAME:-win2k22}"
INSTANCE_TYPE="${WIN_INSTANCE_TYPE:-u1.large}"
OC_REQUEST_TIMEOUT="${OC_REQUEST_TIMEOUT:-30s}"

if [ -z "${STORAGE_CLASS:-}" ]; then
  echo "ERROR: STORAGE_CLASS must be set" >&2
  exit 1
fi

DS_READY=$(oc get datasource "${NAME}" -n "${NS}" --request-timeout="${OC_REQUEST_TIMEOUT}" \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
DV_PHASE=$(oc get dv "${NAME}" -n "${NS}" --request-timeout="${OC_REQUEST_TIMEOUT}" \
  -o jsonpath='{.status.phase}' 2>/dev/null || echo "")

if [ "${DS_READY}" != "True" ]; then
  echo "ERROR: DataSource ${NAME} in ${NS} is not Ready" >&2
  exit 1
fi
if [ "${DV_PHASE}" != "Succeeded" ]; then
  echo "ERROR: DataVolume ${NAME} in ${NS} is not Succeeded (phase: ${DV_PHASE:-missing})" >&2
  echo "Annotate the PVC if needed:" >&2
  echo "  oc annotate pvc ${NAME} -n ${NS} cdi.kubevirt.io/storage.populatedFor=${NAME} --overwrite" >&2
  exit 1
fi

clone_size=$(oc get pvc "${NAME}" -n "${NS}" --request-timeout="${OC_REQUEST_TIMEOUT}" \
  -o jsonpath='{.status.capacity.storage}' 2>/dev/null || echo "")
if [ -z "${clone_size}" ]; then
  clone_size=$(oc get pvc "${NAME}" -n "${NS}" --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || echo "")
fi
if [ -z "${clone_size}" ]; then
  clone_size="60Gi"
fi

test_vm_name="win-ssh-verify-$(date +%s)-${RANDOM}"
test_dv_name="${test_vm_name}-dv"
test_vm_uid=""

cleanup_verify_vm() {
  if [ -z "${test_vm_uid}" ]; then
    return
  fi
  local current_uid
  current_uid=$(oc get vm "${test_vm_name}" -n "${NS}" --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{.metadata.uid}' 2>/dev/null || echo "")
  if [ -n "${current_uid}" ] && [ "${current_uid}" == "${test_vm_uid}" ]; then
    echo "Cleaning up test VM..."
    oc delete vm "${test_vm_name}" -n "${NS}" --ignore-not-found --wait=false 2>/dev/null || true
  fi
}
trap cleanup_verify_vm EXIT

echo "Booting test VM '${test_vm_name}' from golden image to verify SSH (clone size ${clone_size})..."
# Capture UID from create output so EXIT cleanup works even if a later get fails.
test_vm_uid=$(oc create -n "${NS}" -o jsonpath='{.metadata.uid}' -f - <<VMEOF
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: ${test_vm_name}
spec:
  runStrategy: Always
  instancetype:
    kind: VirtualMachineClusterInstancetype
    name: ${INSTANCE_TYPE}
  preference:
    kind: VirtualMachineClusterPreference
    name: windows.2k22
  template:
    spec:
      domain:
        devices:
          disks:
            - name: rootdisk
              disk:
                bus: virtio
          interfaces:
            - name: default
              masquerade: {}
              ports:
                - port: 22
        resources: {}
      networks:
        - name: default
          pod: {}
      volumes:
        - name: rootdisk
          dataVolume:
            name: ${test_dv_name}
  dataVolumeTemplates:
    - metadata:
        name: ${test_dv_name}
        annotations:
          cdi.kubevirt.io/cloneType: "copy"
      spec:
        sourceRef:
          kind: DataSource
          name: ${NAME}
          namespace: ${NS}
        storage:
          storageClassName: ${STORAGE_CLASS}
          accessModes: ["ReadWriteOnce"]
          resources:
            requests:
              storage: ${clone_size}
VMEOF
) || {
  echo "ERROR: Failed to create SSH verification VM" >&2
  test_vm_uid=""
  exit 1
}
if [ -z "${test_vm_uid}" ]; then
  echo "ERROR: Create succeeded but returned empty UID for verification VM '${test_vm_name}'" >&2
  oc delete vm "${test_vm_name}" -n "${NS}" --ignore-not-found --wait=false 2>/dev/null || true
  exit 1
fi

dv_timeout=1200
dv_elapsed=0
echo "Waiting for DataVolume '${test_dv_name}' to be ready (up to ${dv_timeout}s)..."
while true; do
  dv_phase=$(oc get dv "${test_dv_name}" -n "${NS}" --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
  if [ "${dv_phase}" == "Succeeded" ]; then
    echo "DataVolume ready after ${dv_elapsed}s"
    break
  fi
  if [ "${dv_phase}" == "Failed" ]; then
    echo "ERROR: DataVolume '${test_dv_name}' failed" >&2
    oc describe dv "${test_dv_name}" -n "${NS}" 2>/dev/null || true
    exit 1
  fi
  if [ ${dv_elapsed} -ge ${dv_timeout} ]; then
    echo "ERROR: DataVolume '${test_dv_name}' not ready within ${dv_timeout}s (phase: ${dv_phase})" >&2
    exit 1
  fi
  sleep 15
  dv_elapsed=$((dv_elapsed + 15))
done

verify_timeout=600
elapsed=0
agent_ready=false
echo "Waiting for test VM guest agent (up to ${verify_timeout}s)..."
while [ ${elapsed} -lt ${verify_timeout} ]; do
  agent_status=$(oc get vmi "${test_vm_name}" -n "${NS}" --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{.status.conditions[?(@.type=="AgentConnected")].status}' 2>/dev/null || echo "")
  if [ "${agent_status}" == "True" ]; then
    agent_ready=true
    echo "Guest agent connected after ${elapsed}s"
    break
  fi
  sleep 15
  elapsed=$((elapsed + 15))
done

if [ "${agent_ready}" != "true" ]; then
  echo "ERROR: Test VM guest agent did not connect within ${verify_timeout}s" >&2
  exit 1
fi

sleep 10

launcher_pod=""
for lp_attempt in 1 2 3; do
  launcher_pod=$(oc get pods -n "${NS}" \
    -l "vm.kubevirt.io/name=${test_vm_name}" \
    --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  [ -n "${launcher_pod}" ] && break
  echo "  Waiting for launcher pod (attempt ${lp_attempt}/3)..."
  sleep 5
done
if [ -z "${launcher_pod}" ]; then
  echo "ERROR: Could not find launcher pod for test VM" >&2
  exit 1
fi

ssh_ok=false
for attempt in 1 2 3 4 5 6; do
  echo "  SSH check attempt ${attempt}/6..."
  if oc exec -n "${NS}" "${launcher_pod}" -c compute -- \
      timeout 10 bash -c "echo '' > /dev/tcp/127.0.0.1/22" 2>/dev/null; then
    ssh_ok=true
    echo "  Port 22 is OPEN — SSH is working!"
    break
  fi
  sleep 15
done

if [ "${ssh_ok}" != "true" ]; then
  echo "ERROR: SSH verification FAILED — port 22 is not open on the golden image" >&2
  exit 1
fi

echo "Customer-managed golden image SSH verification PASSED."
