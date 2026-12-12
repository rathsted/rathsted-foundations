# Known Risks and Mitigations

This document lists accepted security risks in Rathsted Foundations, the mitigations in place, and when to re-evaluate. It is intended for internal review, auditors, and security-conscious operators.

Last reviewed: 2026-10-06

## 1. k3s Installer Trust Model

**Risk:** The k3s installer script is downloaded from the k3s release tag on GitHub
(`raw.githubusercontent.com/k3s-io/k3s/<version>/install.sh`) over HTTPS and verified
against a sha256 checksum pinned in `bootstrap/install.sh` before execution. The installer
then verifies the k3s binary against the official release sha256 file.

**Mitigations:**
- The installer script is verified against a sha256 pinned in `install.sh` (`RATHSTED_K3S_INSTALLER_SHA256`) before it runs
- Downloads use `--proto '=https' --tlsv1.2` to enforce HTTPS-only, TLS 1.2 minimum
- GitHub SSH host keys are pinned; no `ssh-keyscan`
- The installer verifies the k3s binary against the official release sha256 file
- `INSTALL_K3S_VERSION` pins the k3s binary version to prevent silent upgrades
- Flux, Cosign, Syft, and Grype are downloaded as release archives and verified against the checksums file published in the same GitHub release

**Residual risk:**
- The sha256 checksums for Flux, Cosign, Syft, and Grype verify integrity against the same GitHub release — a compromised release could ship matching checksums. This proves integrity but not independent provenance.
- Cosign, Syft, and Grype release archives are not additionally signature-verified (no cosign-on-cosign). Pins must be updated deliberately when bumping versions.
- The pinned installer sha256 is only as trustworthy as the moment it was recorded: a change to the upstream script fails verification, but a pin recomputed from an already-compromised upstream when bumping `K3S_VERSION` would be accepted. Re-pin deliberately and compare against more than one source.

**Re-evaluate:** When the project adopts release artifact signing (e.g., SLSA provenance or a sigstore bundle for the installer script), or when moving to a fully vendored offline bootstrap model.

---

## 2. Namespace Exclusions (Policy Trust Boundary)

**Risk:** All Kyverno policies exclude `kube-system`, `flux-system`, and `kyverno` namespaces. Workloads in these namespaces bypass all security policies including image signing, registry restrictions, and privilege controls.

**Mitigations:**
- System components are installed via `bootstrap/install.sh` with pinned versions
- Only cluster administrators can deploy to system namespaces (RBAC)
- The signing trust boundary is documented in the policy YAML itself (`policies/require-signed-images.yaml`)
- Network policies in `flux-system` restrict egress and ingress

**Residual risk:** A compromised system component or a cluster admin deploying an unapproved workload to a system namespace would bypass all policies.

**Re-evaluate:** If multi-tenant deployment models are supported, or if Kyverno adds support for system-namespace policy tiers.

---

## 3. Cosign Private Key in Repository

**Risk:** The encrypted cosign private key (`supply-chain/cosign/cosign.key`) is stored in an access-controlled repository. While encrypted with scrypt KDF, it is not in a hardware security module or cloud KMS.

**Mitigations:**
- The key is encrypted and requires a passphrase to use
- The key is excluded from the public repo via `.gitignore` and the publish safety checks
- The public key (`cosign.pub`) is the only key that ships publicly
- Key rotation procedure is documented in `supply-chain/cosign/README.md`

**Residual risk:** An attacker with access to that repository or KMS and the passphrase could sign arbitrary images.

**Re-evaluate:** Before production deployment to customer environments. Production deployments should use KMS-backed keys (AWS KMS, GCP KMS, Azure Key Vault, or HashiCorp Vault).

---

## 4. Signed-Image Test Uses Tag, Not Digest

**Risk:** The positive admission test for `require-signed-images` (`tests/good-manifests/signed-rathsted-image-pod.yaml`) references the demo image by tag (`ghcr.io/rathsted/foundations-demo:1.0.0`), not by content digest. The test proves "a currently-signed image is admitted" — it does not prove "the image bytes admitted are the bytes that were signed at release time."

**Mitigations:**
- The cosign signature on the demo image binds to the digest, not the tag, so a tag-shifted image without the matching signature is still rejected by the policy at admission time
- Production deployments should pin to digests in their own manifests; the test fixture is an internal admission check, not a customer-facing artifact

**Residual risk:** If the `1.0.0` tag is shifted to a re-signed image (legitimate re-release with a new digest), the test continues to pass and reflects the new signed content rather than the original. A registry-side compromise that shifts the tag without re-signing would be caught by the policy (signature check fails). A compromise that shifts the tag AND re-signs with the project key implies the signing key is already compromised, which is out of scope for an admission test to detect.

**Re-evaluate:** When the test surface is hardened to digest-pinned fixtures alongside a key-rotation-aware test cosign key, or when the signed-image positive test moves from a single shared demo image to a per-test ephemeral signed artifact.

---

## 5. PolicyExceptions: Scoped to `kyverno` Namespace, Residual Risks Remain

**Current state:** Kyverno runs with `--enablePolicyException=true --exceptionNamespace=kyverno`
on all controllers (`cluster/policies/kyverno-install.yaml`). Only `PolicyException`
objects placed in the `kyverno` namespace take effect. A tenant cannot exempt their
own workloads by creating exceptions in their own namespace.

`--protectManagedResources=false` (unchanged) leaves Kyverno-generated default-deny
NetworkPolicies editable by anyone with write access to NetworkPolicy resources. The
`default` namespace is excluded from the generated default-deny.

**Mitigations:**
- `--exceptionNamespace=kyverno` restricts exception creation to cluster-admin
  (no delegated Role grants `create` on `policyexceptions.policies.kyverno.io`).
- Generated default-deny NetworkPolicies use `synchronize: true`, so drift is
  reconciled on the next Kyverno background scan (leaving only a short window).
- The only shipped exception (`profiles/app-runtime/policy-exception.yaml`) is
  narrowly scoped by workload name and namespace.

**Residual risk:**
- Any principal who can write to the `kyverno` namespace (cluster-admin) can
  create arbitrary PolicyExceptions. Keep tight RBAC on the `kyverno` namespace.
- `--protectManagedResources=false` means Kyverno-generated NetworkPolicies can
  be manually edited or deleted between reconcile cycles.
- The `default` namespace has no generated default-deny NetworkPolicy.

**Planned hardening:**
- Set `--protectManagedResources=true` — validate against Kyverno v1.20.0 on a
  live cluster first; an invalid flag crashloops the controller, and with
  `--forceFailurePolicyIgnore=false` that fails admission *closed* cluster-wide.
- Add a policy denying pods in the `default` namespace.
- RBAC: never grant `create/update` on `policyexceptions.policies.kyverno.io` in any
  delegated Role; keep it cluster-admin-only.

**Re-evaluate:** Before any multi-tenant / delegated-namespace-admin deployment.

---

## 6. Kyverno v1.19 No Longer Receives Upstream Patches

**Current state:** Foundations 2.x pins Kyverno v1.19.1. The Kyverno project patches only
its latest minor release, and v1.20 was released in November 2026, so v1.19 gets no
further community fixes, security fixes included. **Foundations 3.0 pins Kyverno v1.20.0
and resolves this for 3.0 installs; it stays open for anyone still on 2.x.**
Foundations 2.x is frozen at 2.2.3: no further 2.x releases unless something blocks the
upgrade to 3.0.

**Why 2.x does not move:** Kyverno v1.20 no longer enforces `kyverno.io` `ClusterPolicy`
resources, the format every Foundations 2.x policy and exception uses. Moving needs the
policies rewritten in Kyverno's `policies.kyverno.io` types, which changes policy names
and the exception format. That is a breaking change and ships as Foundations 3.0.

**Risk:** A vulnerability found in Kyverno v1.19 after November 2026 will not be fixed
in a v1.19 release. Kyverno is the admission controller that enforces every policy here.

**Mitigations:**
- The Kyverno images are pinned and pulled from `ghcr.io/kyverno/`; nothing updates them
  silently.
- Watch the Kyverno security advisories; if one affects v1.19, treat the 3.0 upgrade as
  urgent.

**Re-evaluate:** Resolved by upgrading to Foundations 3.0 (see `docs/upgrade-guide.md`). No
further 2.x minor releases are planned.

## 7. Our Own Signed Image Was Denied Under Enforce (2.0.0 to 2.2.2)

**Risk (fixed):** In 2.0.0 to 2.2.2, `require-signed-images` in Enforce denied our own
`ghcr.io/rathsted/*` images. cosign 3 signs in the bundle format, and the Kyverno 1.19.1
ClusterPolicy `verifyImages` only reads the legacy `.sig` tag, so it reported
`no signatures found`. Images outside `ghcr.io/rathsted/*` were not affected.

**Fix:** `make sign` and the release workflow now sign twice, once in the bundle format
(read by the CEL policy) and once in the legacy format (read by the ClusterPolicy).
An admission test on kind with Kyverno, run in the maintainers' CI, admits a signed image and
denies an unsigned one. The owner re-signs the existing `foundations-demo` tags in the legacy
format; until that is done, the published tags stay denied.

**In 3.0:** this no longer applies. The 3.0 `ImageValidatingPolicy` reads the bundle
format: a bundle-only signed image from `ghcr.io` was admitted on Kyverno 1.20.0 when
checked by hand. The admission test in CI runs this policy, but there the image is
admitted through its legacy signature, because Kyverno 1.20 finds no bundle in the test's
plain-HTTP registry; CI therefore does not prove bundle-only admission. The legacy
signature stays relevant for 2.x users.

**Re-evaluate:** Drop the second signature once 2.x is retired.

---

## 8. A Namespace Can Be Created Without Default-Deny (GeneratingPolicy Fails Open)

**Risk:** The default-deny NetworkPolicy is created by the `baseline-networkpolicy`
`GeneratingPolicy`. Kyverno registers that policy's webhook with `failurePolicy: Ignore`,
and the `GeneratingPolicy` type has no field to change it. If the Kyverno admission
controller is unreachable while a Namespace is created, the Namespace is admitted without
its default-deny, and Kyverno does not generate it later for that existing Namespace.
(The Foundations 2.x `ClusterPolicy` refused the Namespace in that case.) Every other
Foundations policy webhook fails closed.

**Mitigations:**
- `bootstrap/verify.sh` warns by name about every namespace, outside the platform
  namespaces and `default`, that has no `default-deny` NetworkPolicy.
- Re-labelling the Namespace makes Kyverno generate the policy, or create it from
  `policies/baseline-networkpolicy.yaml`.
- The pod-level policies still apply in such a namespace; only the network isolation is missing.

**Residual risk:** The window lasts from namespace creation until someone runs `verify.sh`
or notices. It needs Kyverno to be down at the moment of creation.

**Re-evaluate:** If Kyverno adds a failure-policy field to `GeneratingPolicy`.

---

## Summary

| # | Risk | Severity | Status | Mitigation |
|---|------|----------|--------|------------|
| 1 | k3s installer trust model | Medium | Accepted | Installer script sha256-pinned before run; binary verified by installer; checksums prove integrity not provenance; no Cosign/Syft/Grype signature verification |
| 2 | Namespace exclusions | Medium | Accepted | RBAC, pinned installs, documented boundary |
| 3 | Cosign key in repo | Low | Accepted | Encrypted, excluded from public, rotation documented |
| 4 | Signed-image test uses tag, not digest | Low | Accepted | Cosign signature binds to digest; tag-shift without matching signature still rejected at admission |
| 5 | PolicyExceptions scoped to `kyverno` namespace | Low (single-operator); High if namespace-admin delegated | Mitigated (exception namespace locked to `kyverno`) | `--exceptionNamespace=kyverno` prevents tenant self-exemption; `--protectManagedResources=false` and default namespace gap remain |
| 6 | Kyverno v1.19 past upstream patch support | Medium | Accepted for 2.x; resolved in 3.0 (Kyverno v1.20.0) | Pinned images; watch advisories; upgrade to 3.0 |
| 7 | Own signed image denied under Enforce (2.0.0 to 2.2.2) | High | Fixed in 2.2.3 (dual signing; existing tags need re-signing); not present in 3.0 | Bundle and legacy signatures; admission test on kind with Kyverno |
| 8 | GeneratingPolicy fails open: a namespace can lack default-deny | Medium | Accepted (not configurable in Kyverno 1.20); detected by `verify.sh` | `verify.sh` warns by name; re-label to regenerate |
