# Kyverno CEL policy mapping (Foundations 3.0)

Foundations 3.0 replaces the `kyverno.io/v1` ClusterPolicies with Kyverno's
CEL policy types (`policies.kyverno.io/v1`). A PolicyException now exempts a
whole policy, not a rule, so each legacy rule became its own policy. A policy
that had one rule keeps its name.

Pod policies match Pod only and use `spec.autogen.podControllers` to evaluate
the pod templates of DaemonSets, Deployments, Jobs, StatefulSets and CronJobs.
Autogen does not cover ReplicationController, so every policy the legacy
autogen applied to ReplicationController has a `<name>-replicationcontrollers`
twin in the same file. ReplicaSet is in Kyverno's resourceFilters and is not
evaluated, as before.

| Legacy policy / rule | New policy | Kind | ReplicationController twin |
|---|---|---|---|
| `require-non-root` / `run-as-non-root` | `require-non-root` | ValidatingPolicy | yes |
| `disallow-privileged` / `privileged` | `disallow-privileged` | ValidatingPolicy | yes |
| `disallow-host-namespaces` / `host-namespaces` | `disallow-host-namespaces` | ValidatingPolicy | yes |
| `restrict-hostpath` / `hostpath` | `restrict-hostpath` | ValidatingPolicy | yes |
| `require-resources` / `require-requests-limits` | `require-resources` | ValidatingPolicy | yes |
| `require-probes` / `liveness-readiness` | `require-probes` | ValidatingPolicy | no (legacy autogen: Deployment, DaemonSet, StatefulSet only) |
| `restrict-registries` / `allowed-registries` | `restrict-registries` | ValidatingPolicy | yes |
| `require-readonly-rootfs` / `readonly-root-filesystem` | `require-readonly-rootfs` | ValidatingPolicy | yes |
| `require-seccomp` / `seccomp-profile` | `require-seccomp` | ValidatingPolicy | yes |
| `drop-all-capabilities` / `require-drop-all` | `drop-all-capabilities-require-drop-all` | ValidatingPolicy | yes |
| `drop-all-capabilities` / `restrict-added-capabilities` | `drop-all-capabilities-restrict-added` | ValidatingPolicy | yes |
| `require-namespace-labels` / `stamp-operator-control` | `require-namespace-labels-stamp-operator-control` | MutatingPolicy | n/a (Namespace) |
| `require-namespace-labels` / `validate-namespace-labels` | `require-namespace-labels` | ValidatingPolicy | n/a (Namespace) |
| `baseline-networkpolicy` / `default-deny-for-namespace` | `baseline-networkpolicy` | GeneratingPolicy | n/a (Namespace) |
| `require-signed-images` / `verify-signatures` | `require-signed-images` | ImageValidatingPolicy | no (legacy rule listed Pod, Deployment, StatefulSet, DaemonSet, Job, CronJob) |
| (new) | `restrict-ephemeral-containers` | ValidatingPolicy | n/a (matches the `pods/ephemeralcontainers` subresource) |

The legacy `autogen-<rule>` and `autogen-cronjob-<rule>` rule names have no
counterpart: a controller is evaluated, and reported, under the policy's own
name.

## Platform namespaces

Pod policies, their ReplicationController twins and require-signed-images
skip kube-system, flux-system and kyverno with
`matchConstraints.namespaceSelector` on `kubernetes.io/metadata.name`. The
selector reads the namespace of the request, which the object cannot set. A
`matchConditions` expression on `object.metadata.namespace` would not work
here: under autogen it reads the pod template's metadata, so it would
evaluate the Flux controllers in flux-system and skip any controller whose
template claims `namespace: kube-system`. The Namespace policies
(require-namespace-labels and its stamp, baseline-networkpolicy) match
Namespace objects by their own name in `matchConditions`; they have no autogen.

## Behaviour changes

- `drop-all-capabilities-restrict-added` is shorter than its legacy rule
  name so that its `-replicationcontrollers` twin fits the 63-byte label
  Kyverno puts on policy reports; a longer name stops background reports
  for every ValidatingPolicy.
- `drop-all-capabilities-restrict-added` now denies wildcard
  values in `capabilities.add` (`"*"`, `"NET_BIND_*"`). The legacy policy
  matched them as patterns and let them through. Only `NET_BIND_SERVICE` is
  allowed.
- Ephemeral containers: the API server accepts them only through the
  `pods/ephemeralcontainers` subresource (`kubectl debug`), never on Pod
  create or a plain Pod update, so the Pod policies, which match `pods`,
  never see them at admission (only background scans see existing ones).
  Adding the subresource to those policies would turn their autogen off.
  The new `restrict-ephemeral-containers` matches only the subresource and
  denies every ephemeral container outside the platform namespaces. Legacy
  did cover the subresource (its webhook listed `pods/ephemeralcontainers`),
  and legacy require-resources denied every debug container because Kubernetes
  forbids resources on them, so the new policy is equal in effect with a
  clearer message. Proven with `kubectl debug` on kind clusters running both
  versions: denied in an application namespace, allowed in kube-system and
  flux-system, allowed with a PolicyException in `kyverno`.

## Rewriting a PolicyException

| Legacy (`kyverno.io/v2`, `v2beta1`) | New (`policies.kyverno.io/v1`) |
|---|---|
| `spec.exceptions[].policyName` + `ruleNames` | `spec.policyRefs[]` with `name` (the new policy from the table) and `kind` |
| `spec.match.any[].resources.kinds / namespaces / names` | a CEL `spec.matchConditions` expression on `object.kind`, `object.metadata.namespace` and `object.metadata.name` (`names: [foo*]` becomes `startsWith('foo')`) |
| `spec.match...selector.matchLabels` | `object.metadata.?labels.orValue({})[?'key'].orValue('') == 'value'` |
| `spec.conditions` (JMESPath) | another CEL condition in `matchConditions` |

On Kyverno 1.20 an exception's `matchConditions` see a controller in its
autogen form, where `object.spec` already is the pod template spec, so
`object.spec.template` does not exist on a Deployment and the expression
errors (the workload is then denied). Read pod fields with
`has(object.spec.template) ? object.spec.template.spec : object.spec`; the
demo exception in `cluster/gitops/apps/` does. A `Pod` has no `template`
either, so the same expression covers it.

Exceptions still go in the `kyverno` namespace. The ones Foundations ships are
in `profiles/app-runtime/` and
`cluster/gitops/apps/hello-gitops-registry-exception.yaml`.

## operator-control stamp

The stamped value is variable 0 of the MutatingPolicy,
`operatorControl`, written as a quoted CEL string literal:
`expression: "'foreign-provider'"`. The components in
`components/operator-control/*` and the installer render
(`bootstrap/lib/jurisdiction.sh`) test that variable 0 is `operatorControl`
and replace `/spec/variables/0/expression`. It is still a rendered literal,
not a ConfigMap lookup.

## Proof

Before the switch, the legacy policies and the new ones were applied with the
Kyverno 1.19 CLI (the last that loads both) to every test fixture and the
shipped workloads, and gave the same verdicts, the same generated
NetworkPolicy, the same stamped label and the same exception results.
