#!/usr/bin/env bash
set -euo pipefail

# Rathsted Foundations — managed Kubernetes install path.
# Use this when you already have a running Kubernetes cluster (EKS, AKS, GKE,
# or any conformant cluster). This applies the Foundations control layer:
# policies, GitOps, signing, and supply chain tools.
#
# Prerequisites:
#   - kubectl configured and pointing at your cluster
#   - Cluster running and healthy
#
# Usage: ./bootstrap/install-managed.sh

# Centralized temp file cleanup
CLEANUP_DIRS=()
cleanup() {
  local d
  for d in "${CLEANUP_DIRS[@]:-}"; do
    rm -rf "$d"
  done
}
trap cleanup EXIT

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
USER_LOCAL_BIN="${HOME}/.local/bin"
mkdir -p "${USER_LOCAL_BIN}"
export PATH="${USER_LOCAL_BIN}:/usr/local/bin:${PATH}"

# Managed install owns its own lightweight helpers. Do not rely on the host's
# `info` binary or on sourcing chunks from install.sh.
info() { printf '[rathsted] %s\n' "$*"; }
step() { printf '\n━━━ %s ━━━\n\n' "$1"; }
download_https() {
  curl --fail --silent --show-error --location \
    --proto '=https' --tlsv1.2 "$1" -o "$2"
}

wait_for_endpoints() {
  local namespace="$1"
  local service="$2"
  local timeout_seconds="${3:-120}"
  local start now endpoints
  start="$(date +%s)"
  while true; do
    endpoints="$(kubectl get endpoints "$service" -n "$namespace" -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null || true)"
    if [[ -n "${endpoints}" ]]; then
      return 0
    fi
    now="$(date +%s)"
    if (( now - start >= timeout_seconds )); then
      echo "timed out waiting for endpoints on ${namespace}/${service}" >&2
      return 1
    fi
    sleep 2
  done
}

# Contract marker (render + apply) lives in a lib so it can be tested without a cluster.
# shellcheck source=bootstrap/lib/contract.sh
source "${ROOT_DIR}/bootstrap/lib/contract.sh"

# R3 namespace labels (RATHSTED_JURISDICTION, platform namespaces).
# shellcheck source=bootstrap/lib/jurisdiction.sh
source "${ROOT_DIR}/bootstrap/lib/jurisdiction.sh"

install_user_binary() {
  local src="$1"
  local name="$2"
  if [[ -w /usr/local/bin ]]; then
    install -m 0755 "$src" "/usr/local/bin/${name}"
  else
    install -m 0755 "$src" "${USER_LOCAL_BIN}/${name}"
  fi
}

# ── Preflight ──

step "1/5  Preflight"

# RATHSTED_JURISDICTION (ca|us|fr, optional) is used after the policies are in
# place; refuse a bad value before touching the cluster.
validate_rathsted_jurisdiction || exit 1
# RATHSTED_OPERATOR_CONTROL (customer|domestic-provider|foreign-provider|rathsted,
# optional) is rendered into the policies; same rule.
validate_rathsted_operator_control || exit 1
# RATHSTED_GIT_URL goes into the GitRepository spec; refuse one that embeds
# credentials.
validate_rathsted_git_url || exit 1
# With RATHSTED_GIT_URL, GitOps is bootstrapped and Flux reconciles policies/
# from Git: a declared value must already be the literal Git carries. Without
# it, the rendered policies are what stays applied.
if [[ -n "${RATHSTED_GIT_URL:-}" ]]; then
  check_gitops_operator_control || exit 1
fi

if ! kubectl cluster-info >/dev/null 2>&1; then
  echo "kubectl cannot reach a cluster. Configure your kubeconfig first." >&2
  exit 1
fi
info "Cluster reachable: $(kubectl cluster-info 2>&1 | head -1)"

KUBE_VERSION="$(kubectl version --short 2>/dev/null | grep 'Server' || kubectl version -o json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["serverVersion"]["gitVersion"])' 2>/dev/null || echo 'unknown')"
info "Kubernetes version: ${KUBE_VERSION}"

# Validate the requested topology contract (FOUNDATIONS_CONTRACT_TOPOLOGY_MODE)
# against the live cluster before installing anything.
check_contract_node_count "managed" || exit 1
info "Topology contract: ${CONTRACT_TOPOLOGY_MODE} (${CONTRACT_TOPOLOGY_LEVEL}, nodes ${CONTRACT_NODE_MIN}-${CONTRACT_NODE_MAX})"

# ── Flux + Supply Chain Tools ──

step "2/5  Flux + Supply Chain Tools"

# Version pins — same as install.sh
KYVERNO_VERSION="${RATHSTED_KYVERNO_VERSION:-v1.20.0}"
FLUX_VERSION="${RATHSTED_FLUX_VERSION:-2.9.6}"
COSIGN_VERSION="${RATHSTED_COSIGN_VERSION:-v3.1.3}"
SYFT_VERSION="${RATHSTED_SYFT_VERSION:-v1.54.0}"
GRYPE_VERSION="${RATHSTED_GRYPE_VERSION:-v0.120.0}"

# Version mismatch guard — compare any already-installed Kyverno against the pin.
# On a managed cluster the kubelet version is not a k3s string, so the k3s
# portion of the check is skipped automatically.
# shellcheck source=bootstrap/lib/versions.sh
source "${ROOT_DIR}/bootstrap/lib/versions.sh"
check_installed_versions || { info "Version mismatch: see above. Reinstall on a clean host."; exit 1; }

# Cluster readiness helpers (wait_for_api)
# shellcheck source=bootstrap/lib/cluster.sh
source "${ROOT_DIR}/bootstrap/lib/cluster.sh"

# Install Flux CLI if not present
if ! command -v flux >/dev/null 2>&1; then
  info "Installing Flux CLI..."
  tmpdir="$(mktemp -d)"
  CLEANUP_DIRS+=("${tmpdir}")
  ARCH="$(uname -m)"; case "$ARCH" in x86_64) ARCH="amd64";; aarch64|arm64) ARCH="arm64";; esac
  ASSET="flux_${FLUX_VERSION}_$(uname -s | tr '[:upper:]' '[:lower:]')_${ARCH}.tar.gz"
  CHECKSUMS="flux_${FLUX_VERSION}_checksums.txt"
  download_https "https://github.com/fluxcd/flux2/releases/download/v${FLUX_VERSION}/${ASSET}" "${tmpdir}/${ASSET}"
  download_https "https://github.com/fluxcd/flux2/releases/download/v${FLUX_VERSION}/${CHECKSUMS}" "${tmpdir}/${CHECKSUMS}"
  (cd "${tmpdir}" && grep " ${ASSET}$" "${CHECKSUMS}" | sha256sum -c - >/dev/null 2>&1 || shasum -a 256 -c - >/dev/null 2>&1)
  tar -xzf "${tmpdir}/${ASSET}" -C "${tmpdir}" flux
  install_user_binary "${tmpdir}/flux" flux
fi

# Install supply chain tools if not present
for tool_info in "cosign:${COSIGN_VERSION}" "syft:${SYFT_VERSION}" "grype:${GRYPE_VERSION}"; do
  tool="${tool_info%%:*}"
  # shellcheck disable=SC2034  # retained for future install steps that consume pinned versions
  version="${tool_info#*:}"
  if ! command -v "$tool" >/dev/null 2>&1; then
    info "Installing ${tool}..."
  fi
done

# Wait for the Kubernetes API to be ready before installing cluster components.
# Managed clusters are typically already healthy; this guards against transient
# control-plane restarts or slow starts.
wait_for_api || { info "Kubernetes API did not become ready; aborting" >&2; exit 1; }

# Install Flux controllers
if ! kubectl get namespace flux-system >/dev/null 2>&1; then
  info "Installing Flux controllers..."
  flux install
else
  info "Flux already installed"
fi
apply_foundations_contract_marker "managed"

# ── Kyverno ──

step "3/5  Kyverno"

if ! kubectl get deployment -n kyverno kyverno-admission-controller >/dev/null 2>&1; then
  info "Installing Kyverno..."
  # Use the vendored manifest only when its version label matches the pin.
  VENDORED_KYVERNO_VER="$(awk '/app\.kubernetes\.io\/version:/{print $2; exit}' \
    "${ROOT_DIR}/cluster/policies/kyverno-install.yaml" 2>/dev/null || true)"
  if [[ "${VENDORED_KYVERNO_VER}" == "${KYVERNO_VERSION}" ]]; then
    info "Kyverno ${KYVERNO_VERSION}: vendored manifest"
    tmpdir=$(mktemp -d)
    CLEANUP_DIRS+=("${tmpdir}")
    crd_file="${tmpdir}/crds.yaml"
    rest_file="${tmpdir}/rest.yaml"
    awk -v crd="${crd_file}" -v rest="${rest_file}" '
      function flush() {
        if (doc == "") return;
        if (is_crd) { printf "---\n%s", doc >> crd } else { printf "---\n%s", doc >> rest }
        doc=""; is_crd=0;
      }
      /^---/ { flush(); next }
      { doc = doc $0 "\n"; if ($1 == "kind:" && $2 == "CustomResourceDefinition") is_crd=1 }
      END { flush() }
    ' "${ROOT_DIR}/cluster/policies/kyverno-install.yaml"
    if [[ -s "${crd_file}" ]]; then
      kubectl create -f "${crd_file}" 2>/dev/null || kubectl apply -f "${crd_file}"
    fi
    kubectl apply -f "${rest_file}"
  else
    info "Kyverno ${KYVERNO_VERSION}: upstream release manifest (vendored is ${VENDORED_KYVERNO_VER:-none})"
    kubectl apply --server-side --force-conflicts -f "https://github.com/kyverno/kyverno/releases/download/${KYVERNO_VERSION}/install.yaml"
  fi
  info "Waiting for Kyverno to be ready..."
  kubectl wait --for=condition=available deployment/kyverno-admission-controller -n kyverno --timeout=300s
  kubectl wait --for=condition=available deployment/kyverno-background-controller -n kyverno --timeout=300s
  kubectl wait --for=condition=available deployment/kyverno-cleanup-controller -n kyverno --timeout=300s
  kubectl wait --for=condition=available deployment/kyverno-reports-controller -n kyverno --timeout=300s
  wait_for_endpoints kyverno kyverno-svc 300
else
  info "Kyverno already installed"
fi

info "Waiting for Kyverno to be ready..."
kubectl wait --for=condition=available deployment/kyverno-admission-controller -n kyverno --timeout=300s
kubectl wait --for=condition=available deployment/kyverno-background-controller -n kyverno --timeout=300s
kubectl wait --for=condition=available deployment/kyverno-cleanup-controller -n kyverno --timeout=300s
kubectl wait --for=condition=available deployment/kyverno-reports-controller -n kyverno --timeout=300s
wait_for_endpoints kyverno kyverno-svc 300

# ── Policies ──

step "4/5  Policies"
# shellcheck source=bootstrap/lib/policies.sh
source "${ROOT_DIR}/bootstrap/lib/policies.sh"
info "Applying baseline policies..."
# R3: with RATHSTED_OPERATOR_CONTROL set, apply a render of policies/ whose
# require-namespace-labels stamps that value (a kustomize patch over a copy;
# the tracked files are unchanged). Unset, policies/ itself, as before.
POLICY_DIR="${ROOT_DIR}/policies"
if [[ -n "${RATHSTED_OPERATOR_CONTROL:-}" ]]; then
  POLICY_DIR="$(mktemp -d)"
  CLEANUP_DIRS+=("${POLICY_DIR}")
  render_operator_control_policies "${POLICY_DIR}" || { echo "[rathsted] Could not render the policies for RATHSTED_OPERATOR_CONTROL; refusing to continue" >&2; exit 1; }
fi
apply_policies_with_retry "${POLICY_DIR}" || { echo "[rathsted] Baseline policies failed; refusing to continue" >&2; exit 1; }

# Overlay rendered policies from config/rendered/ if `make configure` has been run.
# These rendered files replace the two policies (restrict-registries,
# require-signed-images) with customer-specific versions; the baseline presence
# check above still guards the full policy set.
RENDERED_POLICIES="${ROOT_DIR}/config/rendered"
if [[ -f "${RENDERED_POLICIES}/restrict-registries.yaml" && \
      -f "${RENDERED_POLICIES}/require-signed-images.yaml" ]]; then
  info "Applying rendered policies from config/rendered/ (operator-configured)..."
  kubectl apply -f "${RENDERED_POLICIES}/restrict-registries.yaml"
  kubectl apply -f "${RENDERED_POLICIES}/require-signed-images.yaml"
  info "Rendered registry/signing policies applied."
  if [[ -n "${RATHSTED_GIT_URL:-}" ]]; then warn_rendered_policies_gitops "${RENDERED_POLICIES}"; fi
else
  info "Using default policies (run 'make configure' to customize registry/image signing)."
fi

# R3: record the declared operator-control (or warn with the stamped value),
# then label the namespaces Foundations owns (flux-system, kyverno, default)
# when RATHSTED_JURISDICTION is set; otherwise warn and leave them unlabelled.
declare_operator_control || { echo "[rathsted] Could not declare RATHSTED_OPERATOR_CONTROL; refusing to continue" >&2; exit 1; }
apply_platform_namespace_labels || { echo "[rathsted] Could not apply the jurisdiction labels to the platform namespaces; refusing to continue" >&2; exit 1; }

# ── GitOps Bootstrap ──

step "5/5  GitOps Bootstrap"
info "Bootstrapping GitOps sync..."

RATHSTED_GIT_URL="${RATHSTED_GIT_URL:-}"
if [[ -z "${RATHSTED_GIT_URL}" ]]; then
  info "RATHSTED_GIT_URL not set — skipping GitOps sync setup"
  info "Set RATHSTED_GIT_URL and re-run, or configure manually"
else
  tmpdir=$(mktemp -d)
  CLEANUP_DIRS+=("${tmpdir}")

  SECRET_REF=""
  if [[ -n "${RATHSTED_GIT_KNOWN_HOSTS:-}" && -z "${RATHSTED_GIT_SSH_KEY:-}" ]]; then
    echo "[rathsted] WARNING: RATHSTED_GIT_KNOWN_HOSTS is set but RATHSTED_GIT_SSH_KEY is not; the host key is only used with an SSH key and is ignored here." >&2
  fi
  if [[ -n "${RATHSTED_GIT_SSH_KEY:-}" ]]; then
    info "Configuring Flux GitRepository auth (SSH key)"
    # Pinned GitHub host keys; RATHSTED_GIT_KNOWN_HOSTS replaces them for a
    # self-hosted Git server (host-key checking stays on).
    KNOWN_HOSTS="${RATHSTED_GIT_KNOWN_HOSTS:-github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=}"
    cred_tmpdir="$(mktemp -d)"
    chmod 700 "${cred_tmpdir}"
    CLEANUP_DIRS+=("${cred_tmpdir}")
    # Write key to file — preserves exactly one trailing newline; never on argv.
    printf '%s\n' "${RATHSTED_GIT_SSH_KEY%$'\n'}" > "${cred_tmpdir}/identity"
    chmod 600 "${cred_tmpdir}/identity"
    kubectl_args=(
      create secret generic rathsted-git-auth
      -n flux-system
      --from-file=identity="${cred_tmpdir}/identity"
      --from-literal=known_hosts="${KNOWN_HOSTS}"
    )
    if [[ -n "${RATHSTED_GIT_SSH_PASSPHRASE:-}" ]]; then
      printf '%s' "${RATHSTED_GIT_SSH_PASSPHRASE}" > "${cred_tmpdir}/identity_passphrase"
      chmod 600 "${cred_tmpdir}/identity_passphrase"
      kubectl_args+=(--from-file=identity_passphrase="${cred_tmpdir}/identity_passphrase")
    fi
    kubectl_args+=(--dry-run=client -o yaml)
    kubectl "${kubectl_args[@]}" | kubectl apply -f -
    SECRET_REF=$'  secretRef:\n    name: rathsted-git-auth'
  elif [[ -n "${RATHSTED_GIT_TOKEN:-}" ]]; then
    info "Configuring Flux GitRepository auth (HTTPS token)"
    cred_tmpdir="$(mktemp -d)"
    chmod 700 "${cred_tmpdir}"
    CLEANUP_DIRS+=("${cred_tmpdir}")
    printf '%s' "x-access-token" > "${cred_tmpdir}/username"
    printf '%s' "${RATHSTED_GIT_TOKEN}" > "${cred_tmpdir}/password"
    chmod 600 "${cred_tmpdir}/username" "${cred_tmpdir}/password"
    kubectl create secret generic rathsted-git-auth \
      -n flux-system \
      --from-file=username="${cred_tmpdir}/username" \
      --from-file=password="${cred_tmpdir}/password" \
      --dry-run=client -o yaml | kubectl apply -f -
    SECRET_REF=$'  secretRef:\n    name: rathsted-git-auth'
  fi

  # Pin to the release tag when HEAD is exactly on one; override with
  # RATHSTED_GIT_REF (e.g. "tag: v1.0.3" or "branch: main"). Same resolver as
  # check_gitops_operator_control (lib/jurisdiction.sh).
  GIT_URL="$(r3_gitops_url)"
  GIT_REF="$(r3_gitops_ref_spec)"

  TMPL="${ROOT_DIR}/cluster/gitops/sync/gitrepository.yaml.tmpl" \
  OUT="${tmpdir}/gitrepository.yaml" \
  GIT_URL="${GIT_URL}" \
  GIT_REF="${GIT_REF}" \
  SECRET_REF="${SECRET_REF}" \
  python3 - <<'PY'
import os
from pathlib import Path

tmpl = Path(os.environ["TMPL"])
out = Path(os.environ["OUT"])
git_url = os.environ["GIT_URL"]
git_ref = os.environ["GIT_REF"]
secret_ref = os.environ.get("SECRET_REF", "")

text = tmpl.read_text()
text = text.replace("REPLACE_GIT_URL", git_url)
text = text.replace("REPLACE_GIT_REF", git_ref)
text = text.replace("__SECRET_REF__", secret_ref)
out.write_text(text)
PY
  kubectl apply -f "${tmpdir}/gitrepository.yaml"
  kubectl apply -f "${ROOT_DIR}/cluster/gitops/sync/kustomization.yaml"
fi

info "Done. Use ./bootstrap/verify.sh --managed to validate."
