#!/bin/bash
#
# Setup Windows Server 2022 Golden Image for Self-Validation
#
# Creates a ready-to-use Windows Server 2022 golden image using the
# windows-efi-installer Tekton pipeline with a custom autounattend.
# The pipeline output PVC backs a DataSource in a custom namespace
# (validation-os-images), which is created and owned by this tool.
#
# Flow:
#   1. Create the validation-os-images namespace
#   2. Pipeline downloads the ISO and injects our custom autounattend.xml
#   3. Pipeline creates a PVC and boots a VM that installs Windows Server 2022 onto it
#   4. FirstLogonCommands run post-update.ps1 (guest agent, OpenSSH, firewall, cleanup)
#   5. VM shuts down automatically after configuration
#   6. Create a DataSource pointing to the output PVC
#
# Prerequisites:
# - OpenShift Pipelines operator installed
# - ACCEPT_WINDOWS_EULA=true (user must explicitly accept Microsoft EULA)
# - STORAGE_CLASS set to a valid storage class
#
# Optional:
# - WIN_IMAGE_DOWNLOAD_URL: Custom Windows ISO download URL
# - WIN_INSTANCE_TYPE: Instance type (default: u1.large)
#

set -e

readonly SCRIPT_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
source "${SCRIPT_DIR}/../funcs.sh"

GOLDEN_IMAGE_NAMESPACE="${GOLDEN_IMAGE_NAMESPACE:-validation-os-images}"
GOLDEN_IMAGE_NAME="${GOLDEN_IMAGE_NAME:-win2k22}"

# Exit code contract (must stay in sync with entrypoint.sh):
#   0 = success or expected skip (BYOI ready, EULA not set)
#   2 = prerequisite missing (e.g. Pipelines operator not installed) — caller skips gracefully
#   1 = real failure (pipeline ran and failed, timeout, config error) — caller hard-fails
readonly EXIT_WINDOWS_SKIP=2

DEFAULT_WIN_IMAGE_URL="https://software-static.download.prss.microsoft.com/sg/download/888969d5-f34g-4e03-ac9d-1f9786c66749/SERVER_EVAL_x64FRE_en-us.iso"
WIN_IMAGE_URL="${WIN_IMAGE_DOWNLOAD_URL:-${DEFAULT_WIN_IMAGE_URL}}"

PIPELINE_VERSION="${TEKTON_PIPELINE_VERSION:->=v4.21.0}"

DEFAULT_INSTANCE_TYPE="u1.large"
INSTANCE_TYPE="${WIN_INSTANCE_TYPE:-${DEFAULT_INSTANCE_TYPE}}"

# Per-run ConfigMap name — never reuse/delete a fixed customer or prior-run name.
AUTOUNATTEND_CM_NAME="${GOLDEN_IMAGE_NAME}-autounattend-$(date +%s)-$$"
AUTOUNATTEND_CM_UID=""
CREATED_AUTOUNATTEND_CM=false
CREATED_PIPELINE_SA=false
CREATED_MSI_SERVER=false
CREATED_NAMESPACE=false

# Finite deadline for individual oc calls inside long poll loops so a stuck
# apiserver cannot wedge setup past the overall PipelineRun timeout.
readonly OC_REQUEST_TIMEOUT="${OC_REQUEST_TIMEOUT:-30s}"

# OpenSSH MSI file server (serves the MSI over HTTP inside the cluster so the
# Windows VM doesn't need external HTTPS connectivity during first boot).
OPENSSH_MSI_URL="https://github.com/PowerShell/Win32-OpenSSH/releases/download/10.0.0.0p2-Preview/OpenSSH-Win64-v10.0.0.0.msi"
OPENSSH_MSI_FILENAME="OpenSSH-Win64-v10.0.0.0.msi"
# MSI installers are Preview-only (stable releases ship .zip archives only).
# To update: download the new MSI, run (Get-FileHash <file> -Algorithm SHA256).Hash.ToLower(),
# then update OPENSSH_MSI_URL, OPENSSH_MSI_FILENAME and OPENSSH_MSI_HASH here AND
# the matching literals in manifests/windows/golden-image-pipeline.yaml atomically.
OPENSSH_MSI_HASH="ddec9c53864280759cf9f74791cefd387100e3946aa849a1c138a4ed1b96b7d9"
OPENSSH_MSI_SERVER_NAME="openssh-msi-server"

# --- Helper Functions ---

# Log a Windows ISO URL without leaking signed query strings or embedded creds.
sanitize_url_for_log() {
  local url="$1"
  if [ -z "${url}" ]; then
    echo "<empty>"
    return
  fi
  # Strip userinfo, query, and fragment; keep scheme://host/path only.
  local sanitized
  sanitized=$(printf '%s' "${url}" | sed -E 's#^(https?://)([^/@]+@)#\1#; s#[?#].*$##')
  if [ "${sanitized}" == "${url}" ] && [[ "${url}" != *"?"* && "${url}" != *"@"* ]]; then
    echo "${sanitized}"
  else
    echo "${sanitized} <redacted>"
  fi
}

write_windows_setup_state() {
  # Persist ownership so entrypoint EXIT cleanup deletes the whole namespace only
  # when this invocation created it (selective otherwise).
  if [ -z "${RESULTS_DIR:-}" ]; then
    return
  fi
  mkdir -p "${RESULTS_DIR}"
  cat > "${RESULTS_DIR}/.windows_setup_state" <<STATE_EOF
CREATED_GOLDEN_NAMESPACE=${CREATED_NAMESPACE}
GOLDEN_IMAGE_NAMESPACE=${GOLDEN_IMAGE_NAMESPACE}
STATE_EOF
}

cleanup_pipeline_sa() {
  if [ "${CREATED_PIPELINE_SA}" != "true" ]; then
    return
  fi
  # Skip revoke only when the PipelineRun still exists and is in progress.
  # Empty status from NotFound / API failure must not leave privileged grants.
  if [ -n "${PIPELINE_RUN_NAME:-}" ]; then
    local attempt
    local pr_exists=false
    local pr_cond_status=""
    local query_ok=false
    for attempt in 1 2 3; do
      local get_err
      get_err=$(oc get pipelinerun "${PIPELINE_RUN_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
        --request-timeout="${OC_REQUEST_TIMEOUT}" -o name 2>&1) && {
        pr_exists=true
        pr_cond_status=$(oc get pipelinerun "${PIPELINE_RUN_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
          --request-timeout="${OC_REQUEST_TIMEOUT}" \
          -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' 2>/dev/null || echo "")
        query_ok=true
        break
      }
      if echo "${get_err}" | grep -qiE 'not found|NotFound'; then
        pr_exists=false
        query_ok=true
        break
      fi
      [ "${attempt}" -lt 3 ] && sleep 2
    done
    if [ "${pr_exists}" == "true" ] && [ "${query_ok}" == "true" ]; then
      if [ -z "${pr_cond_status}" ] || [ "${pr_cond_status}" == "Unknown" ]; then
        echo "Pipeline still running — skipping SA cleanup to avoid disruption."
        return
      fi
    elif [ "${query_ok}" != "true" ]; then
      echo "WARNING: Could not confirm PipelineRun status after retries; revoking pipeline SA privileges anyway."
      echo "  Manual fallback if needed: oc adm policy remove-scc-from-user privileged -z pipeline -n ${GOLDEN_IMAGE_NAMESPACE}"
    fi
  fi
  echo "Cleaning up pipeline service account permissions..."
  oc adm policy remove-scc-from-user privileged -z pipeline -n "${GOLDEN_IMAGE_NAMESPACE}" 2>/dev/null || true
  oc adm policy remove-role-from-user edit -z pipeline -n "${GOLDEN_IMAGE_NAMESPACE}" 2>/dev/null || true
  local SA_LABEL
  SA_LABEL=$(oc get sa pipeline -n "${GOLDEN_IMAGE_NAMESPACE}" \
    --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{.metadata.labels.app}' 2>/dev/null || echo "")
  if [ "${SA_LABEL}" == "ocp-virt-validation" ]; then
    oc delete serviceaccount pipeline -n "${GOLDEN_IMAGE_NAMESPACE}" 2>/dev/null || true
  fi
}

# Delete a failed/aborted PipelineRun and its fixed-name storage before retrying.
# Returns 0 when the PipelineRun is positively NotFound and storage is cleared; 1 otherwise.
# A generic oc-get failure (timeout/auth) is NOT treated as deletion — do not touch disks then.
cleanup_failed_pipelinerun_for_retry() {
  local prn="$1"
  echo "Deleting PipelineRun ${prn} before retry..."
  oc delete pipelinerun "${prn}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
    --ignore-not-found --wait=true --timeout=60s \
    --request-timeout="${OC_REQUEST_TIMEOUT}" || true
  local pr_confirmed_gone=false
  local check_attempt
  for check_attempt in 1 2 3; do
    local get_err=""
    if get_err=$(oc get pipelinerun "${prn}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
        --request-timeout="${OC_REQUEST_TIMEOUT}" -o name 2>&1); then
      # Still present
      :
    elif echo "${get_err}" | grep -qiE 'not found|NotFound'; then
      pr_confirmed_gone=true
      break
    else
      echo "ERROR: Could not confirm PipelineRun ${prn} deletion (lookup failed: ${get_err})."
      echo "Aborting retry without deleting ISO/root disks — they may still be in use."
      return 1
    fi
    [ "${check_attempt}" -lt 3 ] && sleep 10
  done
  if [ "${pr_confirmed_gone}" != "true" ]; then
    echo "ERROR: PipelineRun ${prn} still exists after deletion. Aborting retry to avoid overlapping storage."
    return 1
  fi
  echo "Cleaning up incomplete ISO/root disks from the failed attempt..."
  oc delete dv "${GOLDEN_IMAGE_NAME}-iso" -n "${GOLDEN_IMAGE_NAMESPACE}" \
    --ignore-not-found --wait=true --timeout=60s --request-timeout="${OC_REQUEST_TIMEOUT}" || true
  oc delete dv "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
    --ignore-not-found --wait=true --timeout=60s --request-timeout="${OC_REQUEST_TIMEOUT}" || true
  oc delete pvc "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
    --ignore-not-found --wait=true --timeout=60s --request-timeout="${OC_REQUEST_TIMEOUT}" || true

  # Confirm fixed-name storage is gone before the next attempt.
  local leftover
  for leftover in \
      "dv/${GOLDEN_IMAGE_NAME}-iso" \
      "dv/${GOLDEN_IMAGE_NAME}" \
      "pvc/${GOLDEN_IMAGE_NAME}"; do
    local kind="${leftover%%/*}"
    local obj="${leftover#*/}"
    local leftover_err=""
    if leftover_err=$(oc get "${kind}" "${obj}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
        --request-timeout="${OC_REQUEST_TIMEOUT}" -o name 2>&1); then
      echo "ERROR: ${leftover} still exists after cleanup. Aborting retry."
      return 1
    elif ! echo "${leftover_err}" | grep -qiE 'not found|NotFound'; then
      echo "ERROR: Could not confirm ${leftover} deletion (${leftover_err}). Aborting retry."
      return 1
    fi
  done
  return 0
}

# Capacity for a verify-clone DataVolume: at least the source PVC request/capacity.
golden_image_clone_size() {
  local size
  size=$(oc get pvc "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
    --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{.status.capacity.storage}' 2>/dev/null || echo "")
  if [ -z "${size}" ]; then
    size=$(oc get pvc "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
      --request-timeout="${OC_REQUEST_TIMEOUT}" \
      -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || echo "")
  fi
  if [ -z "${size}" ]; then
    size="60Gi"
  fi
  echo "${size}"
}

cleanup_autounattend_cm() {
  # Only delete the ConfigMap this run created — never remove a customer's BYOI file
  # or another run's object (UID precondition).
  if [ "${CREATED_AUTOUNATTEND_CM}" != "true" ]; then
    return
  fi
  if [ -n "${AUTOUNATTEND_CM_UID}" ]; then
    local current_uid
    current_uid=$(oc get configmap "${AUTOUNATTEND_CM_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
      --request-timeout="${OC_REQUEST_TIMEOUT}" \
      -o jsonpath='{.metadata.uid}' 2>/dev/null || echo "")
    if [ -z "${current_uid}" ] || [ "${current_uid}" != "${AUTOUNATTEND_CM_UID}" ]; then
      echo "Autounattend ConfigMap identity changed or missing — skipping delete."
      return
    fi
  fi
  oc delete configmap "${AUTOUNATTEND_CM_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
    --ignore-not-found 2>/dev/null || true
}

cleanup_namespace() {
  if [ "${CREATED_NAMESPACE}" == "true" ]; then
    cleanup_golden_image_resources "${GOLDEN_IMAGE_NAMESPACE}"
  else
    echo "Namespace was not created by this run — cleaning up labeled resources only."
    cleanup_golden_image_resources "${GOLDEN_IMAGE_NAMESPACE}" selective
  fi
}

# Deletes MSI server resources we created. Requires either CREATED_MSI_SERVER=true
# (this run) or "force" (drop leftovers from a previous run in a tool-managed ns).
# Never deletes unlabeled / customer-owned resources.
cleanup_msi_server() {
  if [ "${CREATED_MSI_SERVER}" != "true" ] && [ "${1:-}" != "force" ]; then
    return
  fi
  local ns_label
  ns_label=$(oc get namespace "${GOLDEN_IMAGE_NAMESPACE}" -o jsonpath='{.metadata.labels.app}' 2>/dev/null || echo "")
  if [ "${ns_label}" != "ocp-virt-validation" ]; then
    return
  fi
  local label
  label=$(oc get pod "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" -o jsonpath='{.metadata.labels.app}' 2>/dev/null || echo "")
  if [ "${label}" == "ocp-virt-validation" ]; then
    oc delete pod "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" --ignore-not-found --wait=true --timeout=60s 2>/dev/null || true
  fi
  label=$(oc get service "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" -o jsonpath='{.metadata.labels.app}' 2>/dev/null || echo "")
  if [ "${label}" == "ocp-virt-validation" ]; then
    oc delete service "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" --ignore-not-found 2>/dev/null || true
  fi
  label=$(oc get serviceaccount "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" -o jsonpath='{.metadata.labels.app}' 2>/dev/null || echo "")
  if [ "${label}" == "ocp-virt-validation" ]; then
    oc adm policy remove-scc-from-user anyuid -z "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" 2>/dev/null || true
    oc delete serviceaccount "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" --ignore-not-found 2>/dev/null || true
  fi
}

start_msi_file_server() {
  local svc_url="http://${OPENSSH_MSI_SERVER_NAME}.${GOLDEN_IMAGE_NAMESPACE}.svc.cluster.local:8080/${OPENSSH_MSI_FILENAME}"
  echo "Starting in-cluster MSI file server (${svc_url})..."

  cleanup_msi_server force

  # Dedicated SA with anyuid only (UID 1001). No edit role, no API token in the pod.
  echo "Creating MSI file server service account..."
  if ! oc create serviceaccount "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}"; then
    echo "ERROR: Failed to create MSI file server service account"
    return 1
  fi
  # Label before setting CREATED_MSI_SERVER. This function runs under `if !`, so
  # set -e is off — an unchecked label failure would leave an unlabeled SA that
  # cleanup skips, blocking the next run from recreating it.
  if ! oc label serviceaccount "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" app=ocp-virt-validation --overwrite; then
    echo "ERROR: Failed to label MSI file server service account"
    oc delete serviceaccount "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" --ignore-not-found || true
    return 1
  fi
  CREATED_MSI_SERVER=true
  if ! oc adm policy add-scc-to-user anyuid -z "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}"; then
    echo "ERROR: Failed to grant anyuid SCC to MSI file server service account"
    return 1
  fi

  # The initContainer downloads the MSI from GitHub over HTTPS. This works because the
  # WinHTTP/TLS issue only affects Windows during OOBE — Linux containers have no problem.
  if ! oc apply -n "${GOLDEN_IMAGE_NAMESPACE}" -f - <<MSIEOF
apiVersion: v1
kind: Pod
metadata:
  name: ${OPENSSH_MSI_SERVER_NAME}
  labels:
    app: ocp-virt-validation
    openssh-msi-server: "true"
spec:
  restartPolicy: Always
  serviceAccountName: ${OPENSSH_MSI_SERVER_NAME}
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1001
    fsGroup: 1001
  initContainers:
  - name: download
    image: registry.access.redhat.com/ubi9/ubi
    command:
    - sh
    - -c
    - |
      set -e
      curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors --connect-timeout 30 --max-time 120 -o /data/${OPENSSH_MSI_FILENAME} ${OPENSSH_MSI_URL}
      actual=\$(sha256sum /data/${OPENSSH_MSI_FILENAME} | awk '{print \$1}')
      if [ "\$actual" != "${OPENSSH_MSI_HASH}" ]; then
        echo "MSI hash mismatch: \$actual"
        exit 1
      fi
      echo "Downloaded \$(stat -c%s /data/${OPENSSH_MSI_FILENAME}) bytes"
    securityContext:
      allowPrivilegeEscalation: false
      capabilities:
        drop: ["ALL"]
    resources:
      requests:
        memory: 64Mi
        cpu: 50m
      limits:
        memory: 256Mi
        cpu: 200m
    volumeMounts:
    - name: data
      mountPath: /data
  containers:
  - name: server
    image: registry.access.redhat.com/ubi9/ubi
    command: ['python3', '-m', 'http.server', '8080', '--directory', '/data']
    ports:
    - containerPort: 8080
    securityContext:
      allowPrivilegeEscalation: false
      capabilities:
        drop: ["ALL"]
    resources:
      requests:
        memory: 32Mi
        cpu: 10m
      limits:
        memory: 64Mi
        cpu: 100m
    readinessProbe:
      httpGet:
        path: /
        port: 8080
      initialDelaySeconds: 5
      periodSeconds: 5
    volumeMounts:
    - name: data
      mountPath: /data
  volumes:
  - name: data
    emptyDir: {}
MSIEOF
  then
    echo "ERROR: Failed to create MSI file server Pod"
    return 1
  fi

  if ! oc apply -n "${GOLDEN_IMAGE_NAMESPACE}" -f - <<SVCEOF
apiVersion: v1
kind: Service
metadata:
  name: ${OPENSSH_MSI_SERVER_NAME}
  labels:
    app: ocp-virt-validation
    openssh-msi-server: "true"
spec:
  selector:
    openssh-msi-server: "true"
  ports:
  - port: 8080
    targetPort: 8080
SVCEOF
  then
    echo "ERROR: Failed to create MSI file server Service"
    return 1
  fi

  echo "Waiting for MSI file server to be ready..."
  if ! oc wait --for=condition=Ready "pod/${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" --timeout=1200s; then
    echo "ERROR: MSI file server did not become ready in 1200s"
    oc logs "${OPENSSH_MSI_SERVER_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" --all-containers 2>/dev/null || true
    return 1
  fi
  echo "MSI file server is ready (serving at ${svc_url})"
}

verify_ssh_on_golden_image() {
  local test_vm_name="win-ssh-verify-$(date +%s)-${RANDOM}"
  local test_dv_name="${test_vm_name}-dv"
  local test_vm_uid=""
  local clone_size
  clone_size=$(golden_image_clone_size)
  cleanup_verify_vm() {
    if [ -z "${test_vm_uid}" ]; then
      return
    fi
    local current_uid
    current_uid=$(oc get vm "${test_vm_name}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
      --request-timeout="${OC_REQUEST_TIMEOUT}" \
      -o jsonpath='{.metadata.uid}' 2>/dev/null || echo "")
    if [ -n "${current_uid}" ] && [ "${current_uid}" == "${test_vm_uid}" ]; then
      echo "Cleaning up test VM..."
      oc delete vm "${test_vm_name}" -n "${GOLDEN_IMAGE_NAMESPACE}" --wait=false 2>/dev/null || true
    fi
  }
  trap cleanup_verify_vm RETURN
  echo "Booting test VM '${test_vm_name}' from golden image to verify SSH (clone size ${clone_size})..."

  # Capture UID from create output so cleanup works even if a later get fails.
  test_vm_uid=$(oc create -n "${GOLDEN_IMAGE_NAMESPACE}" -o jsonpath='{.metadata.uid}' -f - <<VMEOF
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: ${test_vm_name}
  labels:
    app: ocp-virt-validation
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
          name: ${GOLDEN_IMAGE_NAME}
          namespace: ${GOLDEN_IMAGE_NAMESPACE}
        storage:
          storageClassName: ${STORAGE_CLASS}
          accessModes: ["ReadWriteOnce"]
          resources:
            requests:
              storage: ${clone_size}
VMEOF
) || {
    echo "ERROR: Failed to create SSH verification VM"
    test_vm_uid=""
    return 1
  }
  if [ -z "${test_vm_uid}" ]; then
    echo "ERROR: Create succeeded but returned empty UID for verification VM '${test_vm_name}'"
    # Best-effort delete by name — we know create returned success for this unique name.
    oc delete vm "${test_vm_name}" -n "${GOLDEN_IMAGE_NAMESPACE}" --wait=false 2>/dev/null || true
    return 1
  fi

  local dv_timeout=1200
  local dv_elapsed=0
  local dv_phase=""
  echo "Waiting for DataVolume '${test_dv_name}' to be ready (up to ${dv_timeout}s)..."
  while true; do
    dv_phase=$(oc get dv "${test_dv_name}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    if [ "${dv_phase}" == "Succeeded" ]; then
      echo "DataVolume ready after ${dv_elapsed}s"
      break
    fi
    if [ "${dv_phase}" == "Failed" ]; then
      echo "ERROR: DataVolume '${test_dv_name}' entered terminal failure phase: ${dv_phase}"
      oc describe dv "${test_dv_name}" -n "${GOLDEN_IMAGE_NAMESPACE}" 2>/dev/null || true
      return 1
    fi
    if [ ${dv_elapsed} -ge ${dv_timeout} ]; then
      echo "ERROR: DataVolume '${test_dv_name}' did not become ready within ${dv_timeout}s (phase: ${dv_phase})"
      oc describe dv "${test_dv_name}" -n "${GOLDEN_IMAGE_NAMESPACE}" 2>/dev/null || true
      return 1
    fi
    sleep 15
    dv_elapsed=$((dv_elapsed + 15))
    if [ $((dv_elapsed % 60)) -eq 0 ]; then
      echo "DataVolume phase: ${dv_phase} (${dv_elapsed}/${dv_timeout}s elapsed)"
    fi
  done

  local verify_timeout=600
  local elapsed=0
  local agent_ready=false
  echo "Waiting for test VM guest agent (up to ${verify_timeout}s)..."
  while [ ${elapsed} -lt ${verify_timeout} ]; do
    local agent_status
    agent_status=$(oc get vmi "${test_vm_name}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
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
    echo "ERROR: Test VM guest agent did not connect within ${verify_timeout}s"
    return 1
  fi

  # Give sshd a few seconds to start after boot
  sleep 10

  local launcher_pod=""
  local lp_attempt
  for lp_attempt in 1 2 3; do
    launcher_pod=$(oc get pods -n "${GOLDEN_IMAGE_NAMESPACE}" \
      -l "vm.kubevirt.io/name=${test_vm_name}" \
      --request-timeout="${OC_REQUEST_TIMEOUT}" \
      -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    [ -n "${launcher_pod}" ] && break
    echo "  Waiting for launcher pod (attempt ${lp_attempt}/3)..."
    sleep 5
  done
  if [ -z "${launcher_pod}" ]; then
    echo "ERROR: Could not find launcher pod for test VM"
    echo "  Pods in namespace:"
    oc get pods -n "${GOLDEN_IMAGE_NAMESPACE}" --no-headers 2>/dev/null || true
    return 1
  fi
  echo "Found launcher pod: ${launcher_pod}"

  local ssh_ok=false
  local attempt
  for attempt in 1 2 3 4 5 6; do
    echo "  SSH check attempt ${attempt}/6 on 127.0.0.1:22 (via compute container)..."
    if oc exec -n "${GOLDEN_IMAGE_NAMESPACE}" "${launcher_pod}" -c compute -- \
        timeout 10 bash -c "echo '' > /dev/tcp/127.0.0.1/22" 2>/dev/null; then
      ssh_ok=true
      echo "  Port 22 is OPEN — SSH is working!"
      break
    fi
    echo "  Port 22 not ready yet, waiting 15s..."
    sleep 15
  done

  if [ "${ssh_ok}" == "true" ]; then
    echo "SSH verification PASSED"
    return 0
  else
    echo "ERROR: SSH verification FAILED — port 22 is not open on the golden image"
    echo "OpenSSH was likely not installed during Windows setup."
    echo "Check the post-update.ps1 transcript (C:\\post-update.log) inside the golden image for details."
    return 1
  fi
}

dump_windows_debug_info() {
  echo "=== Windows Setup Debug Info ==="

  if oc get namespace "${GOLDEN_IMAGE_NAMESPACE}" &>/dev/null; then
    echo "--- PipelineRuns ---"
    oc get pipelinerun -n "${GOLDEN_IMAGE_NAMESPACE}" 2>/dev/null || true

    if [ -n "${PIPELINE_RUN_NAME:-}" ]; then
      echo "--- PipelineRun ${PIPELINE_RUN_NAME} conditions ---"
      oc get pipelinerun "${PIPELINE_RUN_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
        -o jsonpath='{.status.conditions}' 2>/dev/null | jq . || true
    fi

    echo "--- TaskRuns ---"
    oc get taskrun -n "${GOLDEN_IMAGE_NAMESPACE}" \
      -o custom-columns='NAME:.metadata.name,STATUS:.status.conditions[0].reason,MESSAGE:.status.conditions[0].message' \
      2>/dev/null || true

    echo "--- Events (last 20) ---"
    oc get events -n "${GOLDEN_IMAGE_NAMESPACE}" \
      --sort-by='.lastTimestamp' 2>/dev/null | tail -20 || true
  else
    echo "Namespace ${GOLDEN_IMAGE_NAMESPACE} does not exist — no resources to dump"
  fi

  echo "=== End Debug Info ==="
}

# CouldntGetPipeline/CouldntGetTask is terminal for a PipelineRun; callers
# delete and recreate via this helper.
create_windows_pipelinerun() {
  local output
  local stderr
  local exit_code
  local temp_err
  temp_err=$(mktemp)

  output=$(oc create -n "${GOLDEN_IMAGE_NAMESPACE}" -o name -f - 2>"$temp_err" <<EOF
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: win2022-golden-
  labels:
    app: ocp-virt-validation
spec:
  timeouts:
    pipeline: "3h"
  pipelineRef:
    resolver: hub
    params:
      - name: catalog
        value: redhat-pipelines
      - name: type
        value: artifact
      - name: kind
        value: pipeline
      - name: name
        value: windows-efi-installer
      - name: version
        value: "${PIPELINE_VERSION}"
  params:
    - name: winImageDownloadURL
      value: "${WIN_IMAGE_URL}"
    - name: acceptEula
      value: "${ACCEPT_WINDOWS_EULA}"
    - name: baseDvName
      value: "${GOLDEN_IMAGE_NAME}"
    - name: instanceTypeName
      value: "${INSTANCE_TYPE}"
    - name: instanceTypeKind
      value: "VirtualMachineClusterInstancetype"
    - name: preferenceName
      value: "windows.2k22"
    - name: autounattendConfigMapName
      value: "${AUTOUNATTEND_CM_NAME}"
    - name: isoDVName
      value: "${GOLDEN_IMAGE_NAME}-iso"
  taskRunSpecs:
    - pipelineTaskName: modify-windows-iso-file
      podTemplate:
        securityContext:
          fsGroup: 107
          runAsUser: 107
EOF
)
  exit_code=$?
  stderr=$(cat "$temp_err" 2>/dev/null)
  rm -f "$temp_err"

  if [ ${exit_code} -ne 0 ] || [ -z "${output}" ]; then
    if [ -n "${stderr}" ]; then
      echo "ERROR: Failed to create PipelineRun: ${stderr}" >&2
    else
      echo "ERROR: Failed to create PipelineRun" >&2
    fi
    return 1
  fi

  echo "${output}" | cut -d/ -f2
}

# Query PipelineRun Succeeded condition with transient error handling.
# Prints "COND_STATUS|REASON" on stdout (COND_STATUS is True/False/Unknown/Pending).
# Returns 0 when the API query succeeded, 1 after exhausted transient failures
# (prints "QUERY_ERROR|Unknown").
get_pipelinerun_condition() {
  local prn=$1
  local max_retries=3
  local retry=0
  local backoff=2

  while [ ${retry} -lt ${max_retries} ]; do
    local cond_output
    local exit_code
    cond_output=$(oc get pipelinerun "${prn}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
      --request-timeout="${OC_REQUEST_TIMEOUT}" \
      -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}{"|"}{.status.conditions[?(@.type=="Succeeded")].reason}' \
      2>/dev/null)
    exit_code=$?

    if [ ${exit_code} -eq 0 ]; then
      # Empty condition → not reconciled yet
      if [ -z "${cond_output}" ] || [ "${cond_output}" == "|" ]; then
        echo "Pending|"
      else
        # Ensure we always have a STATUS|REASON shape
        case "${cond_output}" in
          *"|"*) echo "${cond_output}" ;;
          *) echo "${cond_output}|" ;;
        esac
      fi
      return 0
    fi

    retry=$((retry + 1))
    if [ ${retry} -lt ${max_retries} ]; then
      echo "WARNING: Transient API error querying PipelineRun (attempt ${retry}/${max_retries}), retrying in ${backoff}s..." >&2
      sleep ${backoff}
      backoff=$((backoff * 2))
    fi
  done

  echo "QUERY_ERROR|Unknown"
  return 1
}

wait_for_pipelinerun() {
  local prn=$1
  local max_attempts=$2
  local timeout=$3
  local attempt=$4

  local POLL_INTERVAL=60
  local CONSECUTIVE_ERROR_DURATION=0
  local START_TS
  START_TS=$(date +%s)

  while true; do
    local NOW_TS ELAPSED
    NOW_TS=$(date +%s)
    ELAPSED=$((NOW_TS - START_TS))
    if [ ${ELAPSED} -ge ${timeout} ]; then
      break
    fi

    local COND_RAW COND_STATUS COND_REASON
    COND_RAW=$(get_pipelinerun_condition "${prn}") || true
    COND_STATUS="${COND_RAW%%|*}"
    COND_REASON="${COND_RAW#*|}"

    case "${COND_STATUS}" in
      "True")
        echo "Pipeline completed successfully! (reason: ${COND_REASON:-Succeeded})"
        return 0
        ;;
      "False")
        case "${COND_REASON}" in
          "CouldntGetPipeline"|"CouldntGetTask")
            echo "WARNING: Artifact Hub resolver failed (reason: ${COND_REASON}) on attempt ${attempt}/${max_attempts}."
            return 1
            ;;
          *)
            echo "ERROR: Pipeline failed with terminal condition False (reason: ${COND_REASON:-unknown})"
            oc get pipelinerun "${prn}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
              --request-timeout="${OC_REQUEST_TIMEOUT}" -o yaml 2>/dev/null | tail -50 || true
            return 2
            ;;
        esac
        ;;
      "QUERY_ERROR")
        CONSECUTIVE_ERROR_DURATION=$((CONSECUTIVE_ERROR_DURATION + POLL_INTERVAL))
        echo "[${ELAPSED}s] Status: Unable to query (transient API error, ${CONSECUTIVE_ERROR_DURATION}s consecutive)"
        if [ ${CONSECUTIVE_ERROR_DURATION} -gt 300 ]; then
          echo "ERROR: Persistent API connectivity issue (${CONSECUTIVE_ERROR_DURATION}s of consecutive failures). Aborting."
          return 3
        fi
        ;;
      *)
        # Pending / Unknown / in-progress reasons — keep polling
        CONSECUTIVE_ERROR_DURATION=0
        local CURRENT_TASK
        CURRENT_TASK=$(oc get pipelinerun "${prn}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
          --request-timeout="${OC_REQUEST_TIMEOUT}" \
          -o jsonpath='{.status.childReferences[-1].name}' 2>/dev/null || echo "starting")
        echo "[${ELAPSED}s] Status: ${COND_STATUS:-Pending} (reason: ${COND_REASON:-n/a}), Current: ${CURRENT_TASK}"
        ;;
    esac

    sleep ${POLL_INTERVAL}
  done

  echo "ERROR: Timeout waiting for Windows installation (${timeout}s exceeded)"
  return 4
}

run_pipeline() {
  CREATED_PIPELINE_SA=false
  echo "Ensuring pipeline service account exists..."
  if ! oc get sa pipeline -n "${GOLDEN_IMAGE_NAMESPACE}" &>/dev/null; then
    echo "Creating pipeline service account..."
    oc create serviceaccount pipeline -n "${GOLDEN_IMAGE_NAMESPACE}" 2>/dev/null || true
    oc label serviceaccount pipeline -n "${GOLDEN_IMAGE_NAMESPACE}" app=ocp-virt-validation --overwrite
  fi
  echo "Granting pipeline service account privileged SCC and edit role..."
  oc adm policy add-scc-to-user privileged -z pipeline -n "${GOLDEN_IMAGE_NAMESPACE}"
  CREATED_PIPELINE_SA=true
  oc adm policy add-role-to-user edit -z pipeline -n "${GOLDEN_IMAGE_NAMESPACE}"

  if [ -z "${STORAGE_CLASS}" ]; then
    echo "ERROR: STORAGE_CLASS is not set"
    exit 1
  fi

  echo "Using storage class: ${STORAGE_CLASS}"
  if [ -n "${WIN_IMAGE_DOWNLOAD_URL:-}" ]; then
    echo "Using Windows ISO URL: $(sanitize_url_for_log "${WIN_IMAGE_URL}") (custom)"
  else
    echo "Using Windows ISO URL: default Microsoft evaluation ISO"
  fi
  echo "Using instance type: ${INSTANCE_TYPE}"

  if ! start_msi_file_server; then
    echo "FATAL: MSI file server failed to start — cannot proceed"
    exit 1
  fi

  create_autounattend_configmap

  echo ""
  echo "=== Running Windows Server 2022 Installation Pipeline ==="

  local MAX_HUB_ATTEMPTS=3
  local HUB_BACKOFF_SECONDS=30
  local TIMEOUT_SECONDS=10800

  local attempt
  for attempt in $(seq 1 ${MAX_HUB_ATTEMPTS}); do
    if ! PIPELINE_RUN_NAME=$(create_windows_pipelinerun); then
      if [ "${attempt}" -lt "${MAX_HUB_ATTEMPTS}" ]; then
        echo "Retrying PipelineRun creation in ${HUB_BACKOFF_SECONDS}s..."
        sleep ${HUB_BACKOFF_SECONDS}
        continue
      fi
      echo "ERROR: Failed to create PipelineRun after ${MAX_HUB_ATTEMPTS} attempts"
      exit 1
    fi

    if [ -z "${PIPELINE_RUN_NAME}" ]; then
      if [ "${attempt}" -lt "${MAX_HUB_ATTEMPTS}" ]; then
        echo "Retrying PipelineRun creation in ${HUB_BACKOFF_SECONDS}s..."
        sleep ${HUB_BACKOFF_SECONDS}
        continue
      fi
      echo "ERROR: Failed to create PipelineRun after ${MAX_HUB_ATTEMPTS} attempts"
      exit 1
    fi

    echo "Created PipelineRun: ${PIPELINE_RUN_NAME}"
    echo "Waiting for Windows installation to complete (this may take up to 3 hours)..."

    # Capture wait status without `if !` — negation would force $? to 0.
    local WAIT_STATUS=0
    wait_for_pipelinerun "${PIPELINE_RUN_NAME}" "${MAX_HUB_ATTEMPTS}" "${TIMEOUT_SECONDS}" "${attempt}" || WAIT_STATUS=$?

    case ${WAIT_STATUS} in
      0)
        # Success, exit the retry loop
        break
        ;;
      1)
        # Artifact Hub resolver failed, retry if attempts remain
        if [ "${attempt}" -lt "${MAX_HUB_ATTEMPTS}" ]; then
          if ! cleanup_failed_pipelinerun_for_retry "${PIPELINE_RUN_NAME}"; then
            exit 1
          fi
          sleep ${HUB_BACKOFF_SECONDS}
          continue
        fi
        # All attempts exhausted
        echo "ERROR: Failed to resolve pipeline/tasks from Artifact Hub after ${MAX_HUB_ATTEMPTS} attempts."
        echo "The Tekton hub resolver fetches the windows-efi-installer pipeline from artifacthub.io."
        echo "This can be a transient network error. Verify connectivity with:"
        echo "  curl -fsS -o /dev/null -w '%{http_code}\\n' https://artifacthub.io/api/v1/packages/tekton-pipeline/redhat-pipelines/windows-efi-installer"
        echo "If Artifact Hub is unreachable, provide your own golden image (BYOI) instead of using ACCEPT_WINDOWS_EULA."
        echo "See: disconnected/README.md"
        exit ${EXIT_WINDOWS_SKIP}
        ;;
      2)
        # Pipeline failed (not transient), abort immediately
        exit 1
        ;;
      3)
        # Persistent API connectivity issue (transient), retry if attempts remain
        if [ "${attempt}" -lt "${MAX_HUB_ATTEMPTS}" ]; then
          if ! cleanup_failed_pipelinerun_for_retry "${PIPELINE_RUN_NAME}"; then
            exit 1
          fi
          sleep ${HUB_BACKOFF_SECONDS}
          continue
        fi
        exit 1
        ;;
      4)
        # Installation timeout (permanent failure for this attempt)
        if [ "${attempt}" -lt "${MAX_HUB_ATTEMPTS}" ]; then
          echo "Windows installation timed out on attempt ${attempt}/${MAX_HUB_ATTEMPTS}. Cleaning up resources and retrying..."
          if ! cleanup_failed_pipelinerun_for_retry "${PIPELINE_RUN_NAME}"; then
            exit 1
          fi
          sleep ${HUB_BACKOFF_SECONDS}
          continue
        fi
        exit 1
        ;;
    esac
  done

  for attempt in 1 2 3; do
    if oc label pvc "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" app=ocp-virt-validation --overwrite; then
      break
    fi
    [ "${attempt}" -lt 3 ] && echo "WARNING: Failed to label PVC (attempt ${attempt}/3), retrying in 5s..." && sleep 5
  done
  if [ "$(oc get pvc "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" -o jsonpath='{.metadata.labels.app}')" != "ocp-virt-validation" ]; then
    echo "ERROR: Failed to label PVC '${GOLDEN_IMAGE_NAME}' -- cleanup cannot identify tool-created resources."
    exit 1
  fi

  # The pipeline fills the disk via a VM, so CDI never marks the DV as Succeeded
  # (it stays PendingPopulation). Annotate the PVC with the DataVolume *name*
  # (cdi.kubevirt.io/storage.populatedFor compares against the DV name, not UID).
  local annotated=false
  local attempt
  for attempt in 1 2 3; do
    if oc annotate pvc "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
      --request-timeout="${OC_REQUEST_TIMEOUT}" \
      "cdi.kubevirt.io/storage.populatedFor=${GOLDEN_IMAGE_NAME}" --overwrite 2>/dev/null; then
      annotated=true
      break
    fi
    [ "${attempt}" -lt 3 ] && echo "WARNING: Failed to annotate PVC (attempt ${attempt}/3), retrying in 5s..." && sleep 5 || true
  done
  if [ "${annotated}" != "true" ]; then
    echo "ERROR: Failed to annotate PVC '${GOLDEN_IMAGE_NAME}' with storage.populatedFor=${GOLDEN_IMAGE_NAME} after 3 attempts"
    exit 1
  fi

  echo "Waiting for DataVolume '${GOLDEN_IMAGE_NAME}' to reach Succeeded..."
  local dv_phase=""
  local dv_wait
  for dv_wait in $(seq 1 60); do
    dv_phase=$(oc get dv "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
      --request-timeout="${OC_REQUEST_TIMEOUT}" \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    if [ "${dv_phase}" == "Succeeded" ]; then
      echo "DataVolume '${GOLDEN_IMAGE_NAME}' is Succeeded"
      break
    fi
    echo "  DataVolume phase: ${dv_phase:-unknown} (attempt ${dv_wait}/60)"
    sleep 10
  done
  if [ "${dv_phase}" != "Succeeded" ]; then
    echo "ERROR: DataVolume '${GOLDEN_IMAGE_NAME}' did not reach Succeeded after annotation (phase: ${dv_phase:-unknown})"
    exit 1
  fi
}

# NOTE: Keep autounattend.xml and post-update.ps1 in sync with
# manifests/windows/golden-image-pipeline.yaml (ConfigMap data blocks)
create_autounattend_configmap() {
  echo "Creating custom autounattend ConfigMap '${AUTOUNATTEND_CM_NAME}' for Windows Server 2022..."
  # Do not delete any pre-existing ConfigMap — this name is unique per run.
  oc create -n "${GOLDEN_IMAGE_NAMESPACE}" -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${AUTOUNATTEND_CM_NAME}
  labels:
    app: ocp-virt-validation
data:
  autounattend.xml: |
    <?xml version="1.0" encoding="utf-8"?>
    <unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
      <settings pass="windowsPE">
        <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <SetupUILanguage>
            <UILanguage>en-US</UILanguage>
          </SetupUILanguage>
          <InputLocale>0409:00000409</InputLocale>
          <SystemLocale>en-US</SystemLocale>
          <UILanguage>en-US</UILanguage>
          <UserLocale>en-US</UserLocale>
        </component>
        <component name="Microsoft-Windows-PnpCustomizationsWinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <DriverPaths>
            <PathAndCredentials wcm:action="add" wcm:keyValue="1">
              <Path>E:\\</Path>
            </PathAndCredentials>
          </DriverPaths>
        </component>
        <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <DiskConfiguration>
            <WillShowUI>Never</WillShowUI>
            <Disk wcm:action="add">
              <CreatePartitions>
                  <CreatePartition wcm:action="add">
                      <Order>1</Order>
                      <Type>EFI</Type>
                      <Size>100</Size>
                  </CreatePartition>
                  <CreatePartition wcm:action="add">
                      <Order>2</Order>
                      <Type>MSR</Type>
                      <Size>16</Size>
                  </CreatePartition>
                  <CreatePartition wcm:action="add">
                      <Order>3</Order>
                      <Type>Primary</Type>
                      <Extend>true</Extend>
                  </CreatePartition>
              </CreatePartitions>
              <ModifyPartitions>
                <ModifyPartition wcm:action="add">
                    <Order>1</Order>
                    <PartitionID>1</PartitionID>
                    <Label>EFI</Label>
                    <Format>FAT32</Format>
                </ModifyPartition>
                <ModifyPartition wcm:action="add">
                    <Order>2</Order>
                    <PartitionID>3</PartitionID>
                    <Label>Windows</Label>
                    <Letter>C</Letter>
                    <Format>NTFS</Format>
                </ModifyPartition>
              </ModifyPartitions>
              <DiskID>0</DiskID>
              <WillWipeDisk>true</WillWipeDisk>
            </Disk>
          </DiskConfiguration>
          <ImageInstall>
            <OSImage>
              <InstallFrom>
                <MetaData wcm:action="add">
                  <Key>/Image/Index</Key>
                  <Value>2</Value>
                </MetaData>
              </InstallFrom>
              <InstallTo>
                <DiskID>0</DiskID>
                <PartitionID>3</PartitionID>
              </InstallTo>
            </OSImage>
          </ImageInstall>
          <UserData>
            <AcceptEula>true</AcceptEula>
          </UserData>
        </component>
      </settings>
      <settings pass="specialize">
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <ComputerName>*</ComputerName>
        </component>
        <component name="Microsoft-Windows-Deployment" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <RunSynchronous>
            <RunSynchronousCommand wcm:action="add">
              <Order>1</Order>
              <Path>reg add "HKLM\\SYSTEM\\CurrentControlSet\\Control\\Network\\NewNetworkWindowOff" /f</Path>
              <Description>Suppress network location dialog</Description>
            </RunSynchronousCommand>
          </RunSynchronous>
        </component>
      </settings>
      <settings pass="oobeSystem">
        <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <InputLocale>0409:00000409</InputLocale>
          <SystemLocale>en-US</SystemLocale>
          <UILanguage>en-US</UILanguage>
          <UILanguageFallback>en-US</UILanguageFallback>
          <UserLocale>en-US</UserLocale>
        </component>
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <UserAccounts>
            <AdministratorPassword>
              <Value>Administrator</Value>
              <PlainText>true</PlainText>
            </AdministratorPassword>
          </UserAccounts>
          <AutoLogon>
            <Enabled>true</Enabled>
            <Password>
              <Value>Administrator</Value>
              <PlainText>true</PlainText>
            </Password>
            <Username>Administrator</Username>
          </AutoLogon>
          <TimeZone>UTC</TimeZone>
          <OOBE>
            <HideEULAPage>true</HideEULAPage>
            <HideLocalAccountScreen>true</HideLocalAccountScreen>
            <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
            <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
            <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
            <NetworkLocation>Work</NetworkLocation>
            <ProtectYourPC>3</ProtectYourPC>
          </OOBE>
          <FirstLogonCommands>
            <SynchronousCommand wcm:action="add">
              <Order>1</Order>
              <CommandLine>PowerShell -ExecutionPolicy Bypass -NoProfile F:\\post-update.ps1</CommandLine>
              <Description>Install SSH and configure system</Description>
            </SynchronousCommand>
          </FirstLogonCommands>
        </component>
      </settings>
    </unattend>
  post-update.ps1: |
    Start-Transcript -Path "C:\\post-update.log" -Force
    \$sshInstalled = \$false
    try {
      # Install QEMU guest agent (with timeout to avoid hangs)
      \$gaJob = Start-Job { \$p = Start-Process msiexec -Wait -PassThru -ArgumentList "/i E:\\guest-agent\\qemu-ga-x86_64.msi /qn /norestart"; \$p.ExitCode }
      if (-not (Wait-Job \$gaJob -Timeout 120)) {
        Stop-Job \$gaJob; Remove-Job \$gaJob -Force
        Write-Host "WARNING: QEMU guest agent installer timed out after 120s -- continuing"
      } else {
        \$exitCode = Receive-Job \$gaJob; Remove-Job \$gaJob
        if (\$exitCode -ne 0 -and \$exitCode -ne 3010) {
          Write-Host "WARNING: QEMU guest agent installer exited \$exitCode -- continuing"
        }
      }

      # Disable Windows Firewall first (ensures VM is reachable regardless of SSH outcome)
      Set-NetFirewallProfile -Profile Domain,Public,Private -Enabled False -ErrorAction Stop

      # Wait for network connectivity before OpenSSH install (DHCP + DNS can take time during OOBE)
      Write-Host "Waiting for network connectivity..."
      \$netReady = \$false
      for (\$i = 0; \$i -lt 30; \$i++) {
        \$addrs = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
          Where-Object { \$_.IPAddress -ne '127.0.0.1' -and \$_.PrefixOrigin -ne 'WellKnown' }
        if (\$addrs) {
          Write-Host "IPv4 address acquired: \$(\$addrs[0].IPAddress) on \$(\$addrs[0].InterfaceAlias)"
          try {
            [System.Net.Dns]::GetHostAddresses('github.com') | Out-Null
            Write-Host "DNS resolution verified"
            \$netReady = \$true
            break
          } catch {
            Write-Host "  DNS not ready yet (attempt \$i)..."
          }
        } else {
          Write-Host "  No IPv4 address yet (attempt \$i)..."
        }
        Start-Sleep -Seconds 5
      }
      if (-not \$netReady) {
        Write-Host "WARNING: Network not fully ready after 150s -- OpenSSH online methods may fail"
      }

      # Install OpenSSH server with fallback methods
      try {
        Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 -LimitAccess -ErrorAction Stop
        Write-Host "OpenSSH installed via local capability store (-LimitAccess)"
      } catch {
        Write-Host "OpenSSH local install (-LimitAccess) failed: \$(\$_). Trying online method (300s timeout)..."
        try {
          \$job = Start-Job { Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 -ErrorAction Stop }
          if (-not (Wait-Job \$job -Timeout 300)) {
            Stop-Job \$job; Remove-Job \$job -Force
            throw "Add-WindowsCapability online timed out after 300s"
          }
          Receive-Job \$job -ErrorAction Stop; Remove-Job \$job
          Write-Host "OpenSSH installed via Windows Update (online)"
        } catch {
          Write-Host "OpenSSH online install failed: \$(\$_). Trying MSI download fallback..."
          try {
            \$msi = "\$env:TEMP\\${OPENSSH_MSI_FILENAME}"
            \$downloaded = \$false
            # MSI installers are Preview-only (stable releases ship .zip archives only).
            # When updating, change the cluster/GitHub MSI URLs and \$expectedHash atomically.
            # Verify: (Get-FileHash OpenSSH-Win64-v10.0.0.0.msi -Algorithm SHA256).Hash.ToLower()
            \$expectedHash = '${OPENSSH_MSI_HASH}'
            # Try in-cluster file server first (plain HTTP, avoids WinHTTP/TLS issues during first boot).
            \$clusterUrl = 'http://${OPENSSH_MSI_SERVER_NAME}.${GOLDEN_IMAGE_NAMESPACE}.svc.cluster.local:8080/${OPENSSH_MSI_FILENAME}'
            Write-Host "Trying in-cluster MSI server: \$clusterUrl"
            \$curlArgs = @('-L', '--fail', '-o', \$msi, '--retry', '3', '--retry-delay', '5', '--retry-all-errors', '--connect-timeout', '30', '--max-time', '120', \$clusterUrl)
            \$curlProc = Start-Process -FilePath 'curl.exe' -ArgumentList \$curlArgs -Wait -PassThru -NoNewWindow
            if (\$curlProc.ExitCode -eq 0) {
              \$actualHash = (Get-FileHash \$msi -Algorithm SHA256).Hash.ToLower()
              if (\$actualHash -ne \$expectedHash) {
                Write-Host "In-cluster MSI hash mismatch (got \$actualHash). Trying GitHub..."
                Remove-Item \$msi -Force -ErrorAction SilentlyContinue
              } else {
                Write-Host "Downloaded MSI from in-cluster server (hash verified)"
                \$downloaded = \$true
              }
            } else {
              Write-Host "In-cluster download failed (curl exit \$(\$curlProc.ExitCode)). Falling back to GitHub via curl.exe..."
            }
            if (-not \$downloaded) {
              \$extUrl = '${OPENSSH_MSI_URL}'
              \$curlArgs = @('-L', '--fail', '-o', \$msi, '--retry', '3', '--retry-delay', '5', '--retry-all-errors', '--connect-timeout', '30', '--max-time', '120', \$extUrl)
              \$curlProc = Start-Process -FilePath 'curl.exe' -ArgumentList \$curlArgs -Wait -PassThru -NoNewWindow
              if (\$curlProc.ExitCode -ne 0) {
                throw "curl.exe download failed with exit code \$(\$curlProc.ExitCode)"
              }
              \$actualHash = (Get-FileHash \$msi -Algorithm SHA256).Hash.ToLower()
              if (\$actualHash -ne \$expectedHash) {
                throw "GitHub MSI hash mismatch (got \$actualHash, expected \$expectedHash)"
              }
              Write-Host "Downloaded MSI from GitHub via curl.exe (hash verified)"
            }
            \$msiProc = Start-Process msiexec -PassThru -ArgumentList @('/i', \$msi, '/qn', '/norestart')
            if (-not \$msiProc.WaitForExit(120000)) {
              taskkill.exe /PID \$msiProc.Id /T /F | Out-Null
              throw "OpenSSH MSI installer timed out after 120s"
            }
            \$msiExit = \$msiProc.ExitCode
            if (\$msiExit -ne 0 -and \$msiExit -ne 3010) {
              throw "OpenSSH MSI installer failed with exit code \$msiExit"
            }
            Write-Host "OpenSSH installed via MSI (exit code: \$msiExit)"
          } catch {
            throw "FATAL: All OpenSSH installation methods failed. Last error: \$(\$_)"
          }
        }
      }

      Set-Service -Name sshd -StartupType Automatic -ErrorAction Stop
      Start-Service sshd -ErrorAction Stop
      \$sshdStatus = (Get-Service sshd).Status
      if (\$sshdStatus -ne 'Running') {
        throw "FATAL: sshd service is not running (status: \$sshdStatus)"
      }
      Write-Host "OpenSSH sshd service is running and set to auto-start"
      \$sshInstalled = \$true


      # Suppress network location wizard and set profile
      New-Item -Path "HKLM:\SYSTEM\CurrentControlSet\Control\Network\NewNetworkWindowOff" -Force | Out-Null
      Set-NetConnectionProfile -InterfaceAlias "Ethernet" -NetworkCategory Private -ErrorAction SilentlyContinue

      # Disable Server Manager auto-launch
      Set-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\ServerManager" -Name DoNotOpenServerManagerAtLogon -Value 1

      # Cleanup for smaller image (with timeouts to avoid hangs)
      Vssadmin delete shadows /all /quiet 2>\$null
      Remove-Item -Path \$env:Temp -Recurse -Force -ErrorAction SilentlyContinue
      powercfg -h off 2>\$null

      # DISM can hang -- run with a timeout
      \$dismJob = Start-Job { dism.exe /online /Cleanup-Image /StartComponentCleanup }
      if (-not (Wait-Job \$dismJob -Timeout 300)) {
        Stop-Job \$dismJob
        Remove-Job \$dismJob -Force
      } else {
        Remove-Job \$dismJob
      }

      # Rename cached unattend.xml to prevent sysprep issues
      if (Test-Path "C:\\Windows\\Panther\\unattend.xml") {
        Rename-Item "C:\\Windows\\Panther\\unattend.xml" "C:\\Windows\\Panther\\unattend.install.xml"
      }

      # Eject CD
      try { (New-Object -COMObject Shell.Application).NameSpace(17).ParseName("F:").InvokeVerb("Eject") } catch {}
    }
    finally {
      # Disable Windows Update to prevent it from blocking shutdown
      Stop-Service wuauserv -Force -ErrorAction SilentlyContinue
      Set-Service wuauserv -StartupType Disabled -ErrorAction SilentlyContinue
      if (-not \$sshInstalled) {
        Write-Host "ERROR: post-update.ps1 finished WITHOUT OpenSSH installed"
      }
      Stop-Transcript -ErrorAction SilentlyContinue
      Stop-Computer -Force
    }
EOF

  AUTOUNATTEND_CM_UID=$(oc get configmap "${AUTOUNATTEND_CM_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
    --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{.metadata.uid}' 2>/dev/null || echo "")
  if [ -z "${AUTOUNATTEND_CM_UID}" ]; then
    echo "ERROR: Failed to read UID of autounattend ConfigMap '${AUTOUNATTEND_CM_NAME}'"
    oc delete configmap "${AUTOUNATTEND_CM_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" --ignore-not-found 2>/dev/null || true
    return 1
  fi
  CREATED_AUTOUNATTEND_CM=true
  echo "Created autounattend ConfigMap '${AUTOUNATTEND_CM_NAME}' (uid=${AUTOUNATTEND_CM_UID})"
}

# --- Main Script ---

echo "=== Windows Server 2022 Golden Image Setup ==="
echo "Using golden image name: ${GOLDEN_IMAGE_NAME}"

# BYOI / reuse path: DataSource Ready.
DS_READY=$(oc get datasource "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
  --request-timeout="${OC_REQUEST_TIMEOUT}" \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
if [ "${DS_READY}" == "True" ]; then
  DS_LABEL="$(oc get datasource "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
    --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{.metadata.labels.app}' 2>/dev/null || true)"
  if [ "${DS_LABEL}" == "ocp-virt-validation" ]; then
    echo "DataSource '${GOLDEN_IMAGE_NAME}' already exists and is Ready (previous tool run)."
    echo "Skipping golden image setup — using existing image."
    echo ""
    echo "=== Windows Server 2022 Golden Image Ready ==="
    echo "DataSource: ${GOLDEN_IMAGE_NAME} (namespace: ${GOLDEN_IMAGE_NAMESPACE})"
    exit 0
  fi
  # Retry DV lookup so a transient API miss is not treated as missing.
  DV_PHASE=""
  for _dv_attempt in 1 2 3; do
    DV_PHASE=$(oc get dv "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
      --request-timeout="${OC_REQUEST_TIMEOUT}" \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    [ -n "${DV_PHASE}" ] && break
    [ "${_dv_attempt}" -lt 3 ] && sleep 2
  done
  if [ "${DV_PHASE}" != "Succeeded" ]; then
    echo "WARNING: BYOI DataSource '${GOLDEN_IMAGE_NAME}' is Ready but DataVolume is not Succeeded (phase: ${DV_PHASE:-missing})."
    echo "The Windows test fixture requires a Succeeded DataVolume named '${GOLDEN_IMAGE_NAME}' in '${GOLDEN_IMAGE_NAMESPACE}'."
    echo "Import or create that DataVolume (see manifests/windows/golden-image.yaml Method 2)."
    echo "Skipping Windows tests only; other suites will continue."
    exit ${EXIT_WINDOWS_SKIP}
  fi
  echo "DataSource '${GOLDEN_IMAGE_NAME}' already exists and is Ready (BYOI, DataVolume Succeeded)."
  echo "Skipping golden image setup — using existing image."
  echo ""
  echo "=== Windows Server 2022 Golden Image Ready ==="
  echo "DataSource: ${GOLDEN_IMAGE_NAME} (namespace: ${GOLDEN_IMAGE_NAMESPACE})"
  exit 0
fi

# Tool-managed path: EULA required to download and create the image
if [ "${ACCEPT_WINDOWS_EULA}" != "true" ]; then
  echo "ACCEPT_WINDOWS_EULA is not set to 'true' and no existing Ready DataSource found."
  echo "Skipping Windows golden image setup."
  echo ""
  echo "To enable Windows tests, either:"
  echo "  - Set ACCEPT_WINDOWS_EULA=true (tool will download and install Windows from Microsoft)"
  echo "  - Provide a BYOI image: apply manifests/windows/golden-image.yaml (Method 2 DataVolume),"
  echo "    ensure DataSource is Ready and DataVolume '${GOLDEN_IMAGE_NAME}' is Succeeded."
  echo "    Do NOT apply manifests/windows/golden-image-pipeline.yaml unless you explicitly accept the EULA."
  exit 0
fi

echo "Microsoft EULA accepted by user"

# Set trap early so dump_windows_debug_info fires for real failures.
# Exit ${EXIT_WINDOWS_SKIP} (prerequisite missing) is a routine skip — skip the dump.
trap 'exit_code=$?; [ $exit_code -ne 0 ] && [ $exit_code -ne '"${EXIT_WINDOWS_SKIP}"' ] && dump_windows_debug_info; cleanup_pipeline_sa; cleanup_autounattend_cm; cleanup_msi_server; if [ $exit_code -ne 0 ]; then cleanup_namespace; fi' EXIT

echo "Checking if OpenShift Pipelines operator is installed..."
if ! oc get crd pipelines.tekton.dev &>/dev/null; then
  echo "WARNING: OpenShift Pipelines operator is not installed."
  echo "Cannot create Windows golden image without OpenShift Pipelines."
  echo "Windows tests will be skipped. All other test suites will run normally."
  echo ""
  echo "To enable Windows tests, install the OpenShift Pipelines operator from OperatorHub:"
  echo "  1. Go to OperatorHub in the OpenShift Console"
  echo "  2. Search for 'Red Hat OpenShift Pipelines'"
  echo "  3. Install the operator"
  exit ${EXIT_WINDOWS_SKIP}
fi
echo "OpenShift Pipelines operator is installed"

# Tool-managed: create namespace, RBAC, run pipeline, create DataSource, cleanup on completion

echo "Ensuring namespace ${GOLDEN_IMAGE_NAMESPACE} exists..."
if ! oc get namespace "${GOLDEN_IMAGE_NAMESPACE}" &>/dev/null; then
  echo "Creating namespace ${GOLDEN_IMAGE_NAMESPACE}..."
  oc create namespace "${GOLDEN_IMAGE_NAMESPACE}"
  oc label namespace "${GOLDEN_IMAGE_NAMESPACE}" app=ocp-virt-validation --overwrite
  CREATED_NAMESPACE=true
else
  echo "Namespace ${GOLDEN_IMAGE_NAMESPACE} already exists"
  NS_LABEL=$(oc get namespace "${GOLDEN_IMAGE_NAMESPACE}" -o jsonpath='{.metadata.labels.app}' 2>/dev/null || echo "")
  if [ "${NS_LABEL}" != "ocp-virt-validation" ]; then
    echo "ERROR: Namespace '${GOLDEN_IMAGE_NAMESPACE}' exists but is not tool-managed (missing app=ocp-virt-validation label)."
    echo "Cannot run automated Windows setup in a customer-owned namespace."
    echo ""
    echo "To resolve, either:"
    echo "  - Wait for the BYOI DataSource to become Ready (tool will detect and reuse it)"
    echo "  - Delete the namespace before using ACCEPT_WINDOWS_EULA=true"
    exit 1
  fi
fi
write_windows_setup_state

oc label namespace "${GOLDEN_IMAGE_NAMESPACE}" pod-security.kubernetes.io/enforce=privileged --overwrite

echo "Ensuring CDI clone RBAC exists..."
cat <<'RBAC_EOF' | oc apply -n "${GOLDEN_IMAGE_NAMESPACE}" -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: os-images.kubevirt.io:view
  labels:
    app: ocp-virt-validation
rules:
- apiGroups: [""]
  resources: [persistentvolumeclaims, persistentvolumeclaims/status]
  verbs: [get, list, watch]
- apiGroups: [snapshot.storage.k8s.io]
  resources: [volumesnapshots, volumesnapshots/status]
  verbs: [get, list, watch]
- apiGroups: [cdi.kubevirt.io]
  resources: [datavolumes]
  verbs: [get, list, watch]
- apiGroups: [cdi.kubevirt.io]
  resources: [datavolumes/source]
  verbs: [create]
- apiGroups: [cdi.kubevirt.io]
  resources: [datasources]
  verbs: [get, list, watch]
- apiGroups: [""]
  resources: [namespaces]
  verbs: [get, list, watch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: os-images.kubevirt.io:view
  labels:
    app: ocp-virt-validation
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: os-images.kubevirt.io:view
subjects:
- apiGroup: rbac.authorization.k8s.io
  kind: Group
  name: system:authenticated
- apiGroup: rbac.authorization.k8s.io
  kind: Group
  name: system:serviceaccounts
RBAC_EOF

if oc get pvc "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" &>/dev/null; then
  echo "Found leftover PVC from a previous run — deleting and rebuilding."
  oc delete pvc "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" --wait=true
fi
run_pipeline

# Create DataSource pointing to the PVC
echo ""
echo "=== Configuring DataSource ==="

echo "Creating DataSource '${GOLDEN_IMAGE_NAME}'..."
DS_APPLIED=false
for attempt in 1 2 3; do
  if oc apply -n "${GOLDEN_IMAGE_NAMESPACE}" -f - <<DSEOF
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataSource
metadata:
  name: ${GOLDEN_IMAGE_NAME}
  labels:
    app: ocp-virt-validation
spec:
  source:
    pvc:
      name: ${GOLDEN_IMAGE_NAME}
      namespace: ${GOLDEN_IMAGE_NAMESPACE}
DSEOF
  then
    DS_APPLIED=true
    break
  fi
  [ "${attempt}" -lt 3 ] && echo "WARNING: Failed to apply DataSource (attempt ${attempt}/3), retrying in 10s..." && sleep 10
done
if [ "${DS_APPLIED}" != "true" ]; then
  echo "ERROR: Failed to create DataSource after 3 attempts"
  exit 1
fi

echo "Waiting for DataSource to become Ready..."
for i in $(seq 1 60); do
  DS_READY=$(oc get datasource "${GOLDEN_IMAGE_NAME}" -n "${GOLDEN_IMAGE_NAMESPACE}" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
  if [ "${DS_READY}" == "True" ]; then
    echo "DataSource '${GOLDEN_IMAGE_NAME}' is Ready"
    break
  fi
  echo "  Not ready yet (attempt ${i}/60), waiting 10s..."
  sleep 10
done

if [ "${DS_READY}" != "True" ]; then
  echo "ERROR: DataSource '${GOLDEN_IMAGE_NAME}' is not Ready after 10 minutes"
  echo "The PVC exists but the DataSource failed to reconcile."
  echo "Check with: oc get datasource ${GOLDEN_IMAGE_NAME} -n ${GOLDEN_IMAGE_NAMESPACE} -o yaml"
  exit 1
fi

# Cleanup pipeline resources (SA, autounattend CM, MSI server) — these are safe to remove
# before verification since they're only needed during the pipeline run.
cleanup_pipeline_sa
cleanup_autounattend_cm
cleanup_msi_server

echo ""
echo "=== Verifying Golden Image ==="
# Run verify while EXIT trap is still armed so dump_windows_debug_info fires on failure.
if ! verify_ssh_on_golden_image; then
  echo ""
  echo "FATAL: Golden image SSH verification failed."
  exit 1
fi

# Image verified — clear trap and do final cleanup
trap - EXIT

echo ""
echo "=== Windows Server 2022 Golden Image Setup Complete ==="
echo "DataSource: ${GOLDEN_IMAGE_NAME} (namespace: ${GOLDEN_IMAGE_NAMESPACE})"
echo "PVC:        ${GOLDEN_IMAGE_NAME}"
echo ""
echo "Login: Administrator / Administrator"
echo "SSH:   Enabled on port 22"
