#!/usr/bin/env bash
# test-policy-controllers.sh: container-level policies deny non-compliant Pod
# controllers at admission, not only their Pods, without a cluster.
#
# Found 2026-11-18: disallow-privileged, drop-all-capabilities, require-seccomp
# and require-readonly-rootfs iterate request.object.spec.containers with
# foreach; disallow-host-namespaces and restrict-hostpath match spec.hostNetwork
# and spec.volumes with conditional anchors. Each listed Pod and the
# controllers in one rule, which turns Kyverno autogen off, so on a Deployment
# the foreach list is empty and the anchors find nothing: a privileged,
# hostNetwork Deployment was admitted and only its Pods were denied later, by
# the ReplicaSet controller.
#
# Since the move to Kyverno's CEL policy types (Foundations 3.0) each check
# is a ValidatingPolicy that matches Pod only, with spec.autogen.podControllers
# for DaemonSet, Deployment, Job, StatefulSet and CronJob, plus a
# <policy>-replicationcontrollers twin that reads a ReplicationController's
# template (autogen does not cover ReplicationController).
#
# kyverno test (CLI 1.19 and 1.20) reports an expected result whose policy
# produced no response as Pass/Excluded, so tests/kyverno/controllers/kyverno-test.yaml
# alone cannot catch a policy that never runs. This script counts real
# responses from kyverno apply:
#
#   1. each bad-* fixture (Pod, Deployment, StatefulSet, DaemonSet, Job,
#      CronJob, ReplicationController) fails every policy of every file above:
#      <policy> for Pod and the autogen controllers, <policy>-replicationcontrollers
#      for ReplicationController
#   1b. each badinit-* fixture (compliant main container, violating
#      initContainer) fails every policy of the four container-level files
#      under the same names, so dropping initContainers from a policy fails
#      the check
#   2. each good-* fixture passes every policy: the pass count equals policies
#      x fixtures, so a policy that is skipped or never evaluated fails the check
#   3. each file holds, per policy, one Pod-only policy with autogen for
#      daemonsets, deployments, jobs, statefulsets and cronjobs, and one
#      <policy>-replicationcontrollers policy matching replicationcontrollers
#      only (ReplicaSet is in Kyverno's resourceFilters)
#   5. the platform-namespace exclusion reads the controller's own namespace:
#      a controller whose pod template claims metadata.namespace: kube-system
#      (spoof-*) fails every pod policy its bad-* original fails, and a
#      bad-deployment in flux-system or kube-system gets no result at all
#   6. each <name>-replicationcontrollers twin equals its base policy apart
#      from the name, the autogen block, the resource (replicationcontrollers)
#      and the template path (object.spec.template.spec): a fix to one cannot
#      silently skip the other
#   7. restrict-ephemeral-containers (kubectl debug goes through the
#      pods/ephemeralcontainers subresource, which a pods rule does not match
#      and which would turn autogen off if added to the Pod policies): one
#      ValidatingPolicy, Deny, background off, no autogen, UPDATE on
#      pods/ephemeralcontainers only, listed in the kustomization; it loads on
#      this CLI and changes no other policy's verdict. The CLI cannot send a
#      subresource request, so its own verdict is proven on a cluster.
#   8. every policy that matches pods, replicationcontrollers or
#      pods/ephemeralcontainers (the ImageValidatingPolicy and the make
#      configure templates included) excludes the platform namespaces with the
#      same namespaceSelector block
#   9. require-signed-images (and its template) use the 30s webhook timeout
#  10. every policy name fits a 63-byte label name (Kyverno labels reports with it)
#   4. the controller manifests Foundations ships (examples, the app-runtime
#      profile, the GitOps demo app, plus EXTRA_MANIFESTS) are admitted by
#      these policies with the repo's PolicyExceptions (plus EXTRA_EXCEPTIONS);
#      only exceptions in the kyverno namespace count (Kyverno ignores the
#      others, kyverno apply does not) and any other fails the check; the
#      exception set is load-bearing: some policy admits the manifests only
#      with it
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RES="${ROOT}/tests/kyverno/controllers/resources"

PASS=0
FAIL=0

GREEN='\033[32m' RED='\033[31m' BOLD='\033[1m' RESET='\033[0m'
[[ -t 1 ]] || { GREEN='' RED='' BOLD='' RESET=''; }

pass() { printf '%b✓%b %s\n' "$GREEN" "$RESET" "$1"; PASS=$((PASS + 1)); }
fail() { printf '%b✗%b %s\n' "$RED" "$RESET" "$1" >&2; FAIL=$((FAIL + 1)); }

command -v kyverno >/dev/null 2>&1 || { echo "kyverno CLI not found" >&2; exit 1; }

# policy file (without .yaml) and the Pod policies it holds
POLICIES=(
  "disallow-privileged:disallow-privileged"
  "drop-all-capabilities:drop-all-capabilities-require-drop-all,drop-all-capabilities-restrict-added"
  "require-seccomp:require-seccomp"
  "require-readonly-rootfs:require-readonly-rootfs"
  "disallow-host-namespaces:disallow-host-namespaces"
  "restrict-hostpath:restrict-hostpath"
)
# fixture suffix and kind
KINDS=(pod:Pod deployment:Deployment statefulset:StatefulSet daemonset:DaemonSet job:Job cronjob:CronJob
  replicationcontroller:ReplicationController)
AUTOGEN="[daemonsets, deployments, jobs, statefulsets, cronjobs]"

# the policy that evaluates kind $1 for Pod policy $2
policy_for() {
  case "$1" in
    ReplicationController) printf '%s-replicationcontrollers' "$2" ;;
    *) printf '%s' "$2" ;;
  esac
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

for entry in "${POLICIES[@]}"; do
  policy="${entry%%:*}"
  IFS=',' read -r -a rules <<<"${entry#*:}"
  file="${ROOT}/policies/${policy}.yaml"

  # 3. per Pod policy: Pod-only match with autogen, and a ReplicationController
  # twin (grep, no PyYAML: the public CI runner does not install it)
  n="${#rules[@]}"
  names_ok=1
  for r in "${rules[@]}"; do
    grep -qxF "  name: ${r}" "$file" && grep -qxF "  name: ${r}-replicationcontrollers" "$file" || names_ok=0
  done
  if [[ "$names_ok" -eq 1 ]] \
    && [[ "$(grep -c '^kind: ValidatingPolicy$' "$file")" -eq $((2 * n)) ]] \
    && [[ "$(grep -cxF '      controllers: '"${AUTOGEN}" "$file")" -eq "$n" ]] \
    && [[ "$(grep -cxF '        resources: [pods]' "$file")" -eq "$n" ]] \
    && [[ "$(grep -cxF '        resources: [replicationcontrollers]' "$file")" -eq "$n" ]] \
    && [[ "$(grep -cE '^ +resources: \[' "$file")" -eq $((2 * n)) ]]
  then pass "${policy}: each policy matches Pod only with autogen ${AUTOGEN}, plus a -replicationcontrollers twin"
  else fail "${policy}: each policy must match Pod only with autogen ${AUTOGEN} and have a -replicationcontrollers twin"; fi

  qualities=(bad good)
  # container-level policies: badinit-* fixtures (compliant main container,
  # violating initContainer) must be denied too
  case "$policy" in disallow-host-namespaces|restrict-hostpath) ;; *) qualities+=(badinit) ;; esac
  for quality in "${qualities[@]}"; do
    args=()
    for k in "${KINDS[@]}"; do args+=(-r "${RES}/${quality}-${k%%:*}.yaml"); done
    out="${WORK}/${policy}-${quality}.txt"
    kyverno apply "$file" "${args[@]}" --remove-color >"$out" 2>&1 || true
    summary="$(grep -E '^pass: [0-9]+, fail: [0-9]+' "$out" || true)"
    if [[ -z "$summary" ]]; then
      fail "${policy} ${quality}: kyverno apply printed no summary"
      sed 's/^/    /' "$out" >&2
      continue
    fi
    npass="$(sed -E 's/^pass: ([0-9]+), fail: ([0-9]+).*/\1/' <<<"$summary")"
    nfail="$(sed -E 's/^pass: ([0-9]+), fail: ([0-9]+).*/\2/' <<<"$summary")"
    want=$(( ${#rules[@]} * ${#KINDS[@]} ))

    if [[ "$quality" == good ]]; then
      if [[ "$nfail" -eq 0 && "$npass" -eq "$want" ]]; then
        pass "${policy}: compliant Pod and controllers admitted (${npass}/${want} rule passes)"
      else
        fail "${policy}: compliant fixtures want ${want} passes, 0 fails; got ${summary}"
      fi
      continue
    fi

    # 1. bad, badinit: every (kind, policy) pair fails under its policy name
    if [[ "$nfail" -ne "$want" ]]; then
      fail "${policy}: non-compliant fixtures want ${want} fails; got ${summary}"
    fi
    for k in "${KINDS[@]}"; do
      kind="${k#*:}"
      name="${quality}-${k%%:*}"
      for r in "${rules[@]}"; do
        pn="$(policy_for "$kind" "$r")"
        # kyverno apply prints one line per failing (policy, resource)
        if grep -qxF "policy ${pn} -> resource default/${kind}/${name} failed:" "$out"; then
          pass "${policy}: ${kind} ${name} denied by ${pn}"
        else
          fail "${policy}: ${kind} ${name} not denied by ${pn}"
        fi
      done
    done
  done
done

# 5. platform-namespace exclusion, over every pod ValidatingPolicy file
pod_files=()
for f in "${ROOT}"/policies/*.yaml; do
  grep -q '^kind: ValidatingPolicy$' "$f" && grep -qxF '        resources: [pods]' "$f" && pod_files+=("$f")
done
fails_for() { # apply output, namespace/kind/name -> the failing policy names, sorted
  sed -n "s|^policy \([^ ]*\) -> resource ${2} failed:\$|\1|p" "$1" | sort -u | tr '\n' ' '
}
out="${WORK}/spoof.txt"
kyverno apply "${pod_files[@]}" -r "${RES}/bad-deployment.yaml" -r "${RES}/bad-cronjob.yaml" \
  -r "${RES}/spoof-deployment.yaml" -r "${RES}/spoof-cronjob.yaml" --remove-color >"$out" 2>&1 || true
for k in Deployment:deployment CronJob:cronjob; do
  want="$(fails_for "$out" "default/${k%%:*}/bad-${k#*:}")"
  got="$(fails_for "$out" "default/${k%%:*}/spoof-${k#*:}")"
  if [[ -n "$want" && "$got" == "$want" ]]; then
    pass "spoof-${k#*:} (template namespace kube-system) denied by the same ${#pod_files[@]}-file policy set as bad-${k#*:}: ${got}"
  else fail "spoof-${k#*:}: denied by '${got}', bad-${k#*:} by '${want}' (the exclusion must read the controller's namespace)"; fi
done
for ns in flux-system kube-system; do
  out="${WORK}/platform-${ns}.txt"
  kyverno apply "${pod_files[@]}" -r "${RES}/platform-${ns}-deployment.yaml" --remove-color >"$out" 2>&1 || true
  summary="$(grep -E '^pass: [0-9]+, fail: [0-9]+' "$out" || true)"
  if [[ "$summary" == "pass: 0, fail: 0, warn: 0, error: 0,"* ]]; then
    pass "bad-deployment in ${ns}: no pod policy evaluates it (${summary})"
  else fail "bad-deployment in ${ns} is evaluated: ${summary:-no summary} $(grep -E 'failed:$' "$out" | head -3 | tr '\n' ' ')"; fi
done

# 6. ReplicationController twins equal their base (stdlib only: the public CI
# runner has no PyYAML)
twin_out="$(python3 - "${ROOT}"/policies/*.yaml <<'PY'
import re, sys
for f in sys.argv[1:]:
    docs, need = {}, []
    for d in open(f).read().split("\n---\n"):
        m = re.search(r"(?m)^  name: (\S+)$", d)
        if m:
            docs[m.group(1)] = "\n".join(l for l in d.strip("\n").splitlines() if not l.startswith("#"))
            # every Pod ValidatingPolicy needs a twin, except require-probes
            # (the legacy policy did not cover ReplicationController)
            if (re.search(r"(?m)^kind: ValidatingPolicy$", d) and re.search(r"(?m)^        resources: \[pods\]$", d)
                    and m.group(1) != "require-probes"):
                need.append(m.group(1))
    for base in need:
        if base + "-replicationcontrollers" not in docs:
            print(f"FAIL {f.rsplit('/', 1)[-1]}: {base} has no {base}-replicationcontrollers twin")
    for name in sorted(docs):
        if not name.endswith("-replicationcontrollers"):
            continue
        base = name[: -len("-replicationcontrollers")]
        if base not in docs:
            print(f"FAIL {f}: {name} has no base policy {base}"); continue
        want = docs[base].replace(f"  name: {base}\n", f"  name: {name}\n", 1)
        want = re.sub(r"(?m)^  autogen:\n    podControllers:\n      controllers: \[[^]]*\]\n", "", want)
        want = want.replace("        resources: [pods]", "        resources: [replicationcontrollers]")
        want = re.sub(r"object\.spec\b(?!\.template)", "object.spec.template.spec", want)
        print(("OK " if want == docs[name] else "FAIL ") + f"{f.rsplit('/', 1)[-1]}: {name}")
PY
)"
n_ok="$(grep -c '^OK ' <<<"$twin_out" || true)"
if [[ "$n_ok" -eq 10 ]] && ! grep -q '^FAIL ' <<<"$twin_out"; then
  pass "${n_ok} -replicationcontrollers twins equal their base policy (name, autogen, resource, template path aside)"
else fail "ReplicationController twins: ${n_ok} of 10 equal their base; $(grep '^FAIL ' <<<"$twin_out" | tr '\n' ' ')"; fi

# 7. restrict-ephemeral-containers
EPH="${ROOT}/policies/restrict-ephemeral-containers.yaml"
eph_static="$(python3 - "$EPH" "${ROOT}/policies/kustomization.yaml" <<'PY'
import os, re, sys
f, kust = sys.argv[1], sys.argv[2]
if not os.path.exists(f):
    print("FAIL policies/restrict-ephemeral-containers.yaml does not exist"); sys.exit()
t = "\n".join(l for l in open(f).read().splitlines() if not l.lstrip().startswith("#"))
want = {
    "one document": t.count("\nkind: ") + t.startswith("kind: ") == 1 and "\n---\n" not in t,
    "kind ValidatingPolicy": re.search(r"(?m)^kind: ValidatingPolicy$", t),
    "name restrict-ephemeral-containers": re.search(r"(?m)^  name: restrict-ephemeral-containers$", t),
    "validationActions [Deny]": re.search(r"(?m)^  validationActions:\n    - Deny$", t),
    "background off": re.search(r"(?m)^    background:\n      enabled: false$", t),
    "no autogen": "autogen:" not in t,
    "one resourceRule": len(re.findall(r"(?m)^      - apiGroups:", t)) == 1,
    "UPDATE only": re.search(r"(?m)^        operations: \[UPDATE\]$", t),
    "pods/ephemeralcontainers only": re.search(r"(?m)^        resources: \[pods/ephemeralcontainers\]$", t),
    "denies any ephemeral container": "object.spec.?ephemeralContainers.orValue([]).size() == 0" in t,
    "listed in policies/kustomization.yaml": re.search(r"(?m)^  - restrict-ephemeral-containers\.yaml$", open(kust).read()),
}
for k, ok in want.items():
    print(("OK " if ok else "FAIL ") + k)
PY
)"
if ! grep -q '^FAIL ' <<<"$eph_static"; then
  pass "restrict-ephemeral-containers: $(grep -c '^OK ' <<<"$eph_static") static checks (Deny, background off, no autogen, UPDATE pods/ephemeralcontainers only, listed)"
else fail "restrict-ephemeral-containers: $(grep '^FAIL ' <<<"$eph_static" | sed 's/^FAIL //' | tr '\n' ';')"; fi
if [[ -f "$EPH" ]]; then
  out="${WORK}/eph-load.txt"
  kyverno apply "$EPH" -r "${RES}/bad-pod.yaml" --remove-color >"$out" 2>&1 || true
  if grep -qE '^pass: 0, fail: 0, warn: 0, error: 0,' "$out" && ! grep -qiE '^error|failed to load|panic:' "$out"; then
    pass "restrict-ephemeral-containers loads on this CLI and matches no plain Pod request"
  else fail "restrict-ephemeral-containers does not load cleanly: $(head -3 "$out" | tr '\n' ' ')"; fi
  others=()
  for f in "${ROOT}"/policies/*.yaml; do
    case "${f##*/}" in kustomization.yaml|require-signed-images.yaml|restrict-ephemeral-containers.yaml) continue ;; esac
    others+=("$f")
  done
  rargs=(-r "${RES}/bad-pod.yaml" -r "${RES}/bad-deployment.yaml" -r "${RES}/bad-cronjob.yaml" -r "${RES}/good-pod.yaml" -r "${RES}/bad-replicationcontroller.yaml")
  kyverno apply "${others[@]}" "${rargs[@]}" --remove-color 2>&1 | grep -E 'failed:$|^pass: ' | sort >"${WORK}/eph-without.txt" || true
  kyverno apply "${others[@]}" "$EPH" "${rargs[@]}" --remove-color 2>&1 | grep -E 'failed:$|^pass: ' | sort >"${WORK}/eph-with.txt" || true
  if [[ -s "${WORK}/eph-without.txt" ]] && cmp -s "${WORK}/eph-without.txt" "${WORK}/eph-with.txt"; then
    pass "adding restrict-ephemeral-containers changes no other policy's verdict ($(grep '^pass: ' "${WORK}/eph-with.txt"))"
  else fail "restrict-ephemeral-containers changes other verdicts: $(diff "${WORK}/eph-without.txt" "${WORK}/eph-with.txt" | head -4 | tr '\n' ' ')"; fi
fi

# 9. image verification gets the longest webhook timeout: the first
# signature check after Kyverno starts fetches the Sigstore trust root and
# took over the 10s default on a kind cluster, denying a signed image.
to_bad=""
for f in "${ROOT}/policies/require-signed-images.yaml" "${ROOT}/policies/templates/require-signed-images.yaml.tmpl"; do
  grep -qE '^  webhookConfiguration:$' "$f" && grep -qE '^    timeoutSeconds: 30$' "$f" || to_bad+=" ${f##*/}"
done
if [[ -z "$to_bad" ]]; then pass "require-signed-images (policy and template) set webhookConfiguration.timeoutSeconds: 30"
else fail "webhookConfiguration.timeoutSeconds: 30 missing in:${to_bad}"; fi

# 10. Kyverno labels each report with vpol.kyverno.io/<policy name>; a label
# name is at most 63 bytes, and one longer name makes the reports controller
# reject every report it is in (all background results were lost on a kind
# cluster with a 72-character twin name).
long_names="$(for f in "${ROOT}"/policies/*.yaml "${ROOT}"/policies/templates/*; do
  awk '/^---/{m=0} /^metadata:/{m=1;next} m&&/^  name:/{print $2; m=0}' "$f"
done | awk 'length($0) > 63')"
if [[ -z "$long_names" ]]; then pass "every policy name fits a 63-byte label name (Kyverno report labels)"
else fail "policy names over 63 bytes: $(tr '\n' ' ' <<<"$long_names")"; fi

# 8. one namespaceSelector for every policy that matches pods or their controllers
sel_out="$(python3 - "${ROOT}"/policies/*.yaml "${ROOT}"/policies/templates/* <<'PY'
import re, sys
SEL = """  matchConstraints:
    namespaceSelector:
      matchExpressions:
        - key: kubernetes.io/metadata.name
          operator: NotIn
          values: [kube-system, flux-system, kyverno]
"""
for f in sys.argv[1:]:
    for d in open(f).read().split("\n---\n"):
        if not re.search(r"(?m)^        resources: \[(pods|replicationcontrollers|pods/ephemeralcontainers)\]$", d):
            continue
        m = re.search(r"(?m)^  name: (\S+)$", d)
        name = m.group(1) if m else "?"
        print(("OK " if SEL in d else "FAIL ") + f.rsplit("/", 1)[-1] + ":" + name)
PY
)"
if [[ "$(grep -c '^OK ' <<<"$sel_out")" -gt 0 ]] && ! grep -q '^FAIL ' <<<"$sel_out" \
   && grep -q '^OK require-signed-images.yaml:require-signed-images$' <<<"$sel_out"; then
  pass "$(grep -c '^OK ' <<<"$sel_out") pod, controller and ephemeral policies (require-signed-images and the templates included) exclude kube-system, flux-system and kyverno by namespaceSelector"
else fail "namespaceSelector missing or different: $(grep '^FAIL ' <<<"$sel_out" | tr '\n' ' ') $(grep -q '^OK require-signed-images' <<<"$sel_out" || echo 'require-signed-images not checked')"; fi

# 4. shipped controllers admitted with the shipped exceptions.
# EXTRA_MANIFESTS and EXTRA_EXCEPTIONS (space-separated paths relative to the
# repo root) add files to both lists.
read -r -a extra_m <<<"${EXTRA_MANIFESTS:-}"
read -r -a extra_e <<<"${EXTRA_EXCEPTIONS:-}"
MANIFESTS=(
  examples/customer-instance/cluster/apps/example-app.yaml
  examples/hello-gitops-app/deployment.yaml
  profiles/app-runtime/demo-api.yaml
  profiles/app-runtime/demo-worker.yaml
  profiles/app-runtime/nats.yaml
  profiles/app-runtime/postgres.yaml
  profiles/app-runtime/smoke-test.yaml
  profiles/app-runtime/traefik.yaml
  ${extra_m[@]+"${extra_m[@]}"}
)
EXCEPTION_FILES=(
  profiles/app-runtime/policy-exception.yaml
  cluster/gitops/apps/hello-gitops-registry-exception.yaml
  ${extra_e[@]+"${extra_e[@]}"}
)
for f in "${MANIFESTS[@]}" "${EXCEPTION_FILES[@]}"; do
  [[ -f "${ROOT}/${f}" ]] || fail "${f}: listed for check 4 but missing"
done
printf '\n%bcheck 4: %s controller manifest files, %s exception files%b\n' \
  "$BOLD" "${#MANIFESTS[@]}" "${#EXCEPTION_FILES[@]}" "$RESET"
# A Makefile that defines extra lists means this tree has more manifests than
# the built-in ones; running the script directly skips them.
if [[ -z "${EXTRA_MANIFESTS:-}${EXTRA_EXCEPTIONS:-}" ]] \
  && grep -qE '^POLICY_TEST_EXTRA_(MANIFESTS|EXCEPTIONS) *:?=' "${ROOT}/Makefile" 2>/dev/null; then
  printf '%bWARNING%b EXTRA_MANIFESTS and EXTRA_EXCEPTIONS are unset, but the Makefile lists extra ones (POLICY_TEST_EXTRA_*): those manifests are SKIPPED. Run make policy-test.\n' "$RED" "$RESET" >&2
fi
# kyverno apply --exception wants files holding only PolicyExceptions:
# keep the PolicyException documents of each file
: >"${WORK}/exceptions.yaml"
for e in "${EXCEPTION_FILES[@]}"; do
  [[ -f "${ROOT}/${e}" ]] || continue
  # Kyverno runs with --exceptionNamespace=kyverno: an exception in any other
  # namespace is ignored in the cluster, while kyverno apply --exception
  # honours it. Keep only exceptions in kyverno and fail on any other.
  if ! awk -v src="$e" '
    function flush() {
      if (doc ~ /\nkind: PolicyException\n/) {
        if (ns == "kyverno") printf "---%s", doc
        else { printf "%s: PolicyException %s is in namespace \"%s\", not kyverno: Kyverno ignores it\n", src, name, ns > "/dev/stderr"; bad = 1 }
      }
      doc = "\n"; ns = ""; name = ""; meta = 0
    }
    BEGIN { doc = "\n" }
    /^---/ { flush(); next }
    /^metadata:/ { meta = 1 }
    /^[a-z]/ && !/^metadata:/ { meta = 0 }
    meta && /^  namespace:/ { ns = $2; gsub(/["\047]/, "", ns) }
    meta && /^  name:/ { name = $2 }
    { doc = doc $0 "\n" }
    END { flush(); exit bad }' "${ROOT}/${e}" >>"${WORK}/exceptions.yaml" 2>"${WORK}/ns.err"; then
    fail "$(cat "${WORK}/ns.err")"
  fi
done
if grep -q '^kind: PolicyException$' "${WORK}/exceptions.yaml"; then
  pass "$(grep -c '^kind: PolicyException$' "${WORK}/exceptions.yaml") shipped PolicyExceptions loaded; ${#MANIFESTS[@]} controller manifests"
else
  fail "no shipped PolicyException found"
fi
margs=()
for m in "${MANIFESTS[@]}"; do
  if [[ -f "${ROOT}/${m}" ]]; then margs+=(-r "${ROOT}/${m}"); fi
done
denied_without=0
for entry in "${POLICIES[@]}"; do
  policy="${entry%%:*}"
  file="${ROOT}/policies/${policy}.yaml"
  out="${WORK}/${policy}-shipped.txt"
  kyverno apply "$file" ${margs[@]+"${margs[@]}"} --exception "${WORK}/exceptions.yaml" --remove-color >"$out" 2>&1 || true
  summary="$(grep -E '^pass: [0-9]+, fail: [0-9]+' "$out" || true)"
  admitted=0
  if [[ -n "$summary" && "$summary" == *"fail: 0, warn: 0, error: 0"* ]] && ! grep -q '^policy ' "$out"; then
    admitted=1
    pass "${policy}: shipped controllers admitted with the shipped exceptions (${summary% })"
  else
    fail "${policy}: shipped controllers denied with the shipped exceptions"
    grep -E '^policy |^[0-9]+ - |^pass:|rror' "$out" | sed 's/^/    /' >&2
  fi
  out="${WORK}/${policy}-shipped-noexc.txt"
  kyverno apply "$file" ${margs[@]+"${margs[@]}"} --remove-color >"$out" 2>&1 || true
  if [[ "$admitted" -eq 1 ]] && grep -q '^policy ' "$out"; then denied_without=$((denied_without + 1)); fi
done
if [[ "$denied_without" -gt 0 ]]; then
  pass "${denied_without} policies admit the shipped controllers only with the exceptions (the exceptions are load-bearing)"
else
  fail "no policy needs the exceptions to admit the shipped controllers: the exception check proves nothing"
fi

printf '\n%bResults: %b%s passed%b' "$BOLD" "$GREEN" "$PASS" "$RESET"
if [[ "$FAIL" -gt 0 ]]; then
  printf '%b, %b%s failed%b\n\n' "$BOLD" "$RED" "$FAIL" "$RESET"
  exit 1
else
  printf '%b, 0 failed%b\n\n' "$BOLD" "$RESET"
fi
