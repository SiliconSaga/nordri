---
name: crossplane-compositions
description: Use when writing or debugging Crossplane v1/v2 Compositions (Pipeline mode with function-go-templating + function-environment-configs + provider-kubernetes), validating offline with `crossplane render`/`beta validate`, debugging Synced-but-not-Ready claims, migrating Deployment strategy on a live cluster (the SSA-Recreate trap), recognizing CompositionRevision flapping (GitOps-managed Composition tell, stale-revision pinning, mutating-webhook fights), or configuring operators that need cluster-wide namespace watching.
---

# crossplane-compositions

## Overview

Crossplane Compositions in Pipeline mode have a small, stable set of integration gotchas that bite the same way every time: the readiness-via-CEL-on-`Object` pattern, the `function-environment-configs` context shape, validating without a cluster, and the live-mutation traps when you change a managed resource that Kubernetes treats as semi-immutable (`Deployment.strategy`), test by `kubectl apply`ing over a GitOps controller, or share a Composition with someone else who keeps rewriting it.

## When to Use

- Writing a Pipeline Composition (`function-go-templating` + `function-environment-configs` + `provider-kubernetes` + `function-auto-ready`).
- Claim is `Synced=True Ready=False` and you need to walk the chain.
- Changing a Deployment's `strategy.type` in a Composition and the rollout deadlocks or returns `Forbidden`.
- `CompositionRevision` counter climbs every reconcile cycle for no obvious reason.
- An operator the Composition deploys only reconciles in its own namespace and your Claim sits Ready=False.

## Quick Reference

| Goal | Pattern | Gotcha |
|------|---------|--------|
| Offline-validate a Composition | `crossplane render <xr>.yaml <composition>.yaml <functions>.yaml --extra-resources=<envconfig>.yaml --include-function-results --include-context` | No cluster needed — fastest feedback loop. Pair with `crossplane beta validate <xrd>.yaml -` for schema. Render takes an **XR**, not a claim. CLI install: realm `docs/dev-setup.md`. Commit the fixtures (XR + functions + envconfig) under `tests/render/` so the check is repeatable — nidavellir has the reference layout. |
| Stable names from a Helm `Release` | `values.fullnameOverride: <name>` | The Release MR's name includes the XR's random claim suffix (`myapp-v4ktr-...`), and the chart's workload/Service names inherit it. Any stable consumer-facing reference — a Service URL another component hardcodes, runbook commands, kuttl asserts — needs `fullnameOverride` (or chart equivalent) to pin the rendered names. |
| Read EnvironmentConfig in template | `{{- $env := index .context "apiextensions.crossplane.io/environment" -}}` then `$env.data.<key>` | `function-environment-configs` writes the merged map under exactly that context key. |
| Readiness from live status | `Object.spec.readiness: { policy: DeriveFromCelQuery, celQuery: object.status.availableReplicas >= 1 }` | provider-kubernetes evaluates the CEL against the **observed** object — CEL root variable is `object` (the observed resource). Requires `kubernetes.crossplane.io/v1alpha2` (v1alpha1 doesn't support it). |
| Single-replica RWO Deployment | `strategy: { type: Recreate }` | Default RollingUpdate deadlocks on Multi-Attach. See Heimdall's `kube-prometheus-stack` skill → "Single-Replica RWO Workloads" and Heimdall's `alertmanager-config` for the same pattern. |
| Provider setup order | Install providers → `kubectl wait --for=condition=Healthy providers.pkg.crossplane.io --all --timeout=120s` → THEN apply `ProviderConfig`s | Otherwise `no matches for kind ProviderConfig` (CRDs don't exist yet). |
| Operator that watches all namespaces | Use the operator's boolean (e.g. `--set watchAllNamespaces=true`), NOT `--set watchNamespace=""` | Helm `--set` silently ignores empty strings → operator only watches its own namespace → Claim stuck Synced=True Ready=False forever. |
| CRD field shape | `kubectl explain <kind>.spec.<path>` | Don't guess `spec.instances.containers` vs `spec.instances.initContainer`; the API server has the truth. |
| Testing | kuttl for end-to-end (Claim→Ready) verification | See root `kuttl-testing` skill — `--config kuttl-test.yaml` matters. |

## CEL Readiness Failure Modes

`object.status.<field>` throws `no such key: status` if the operator hasn't written **any** status yet — transient at first, **permanent** if the operator isn't watching the claim's namespace.

**Diagnosis rule:** if CEL readiness fails AND no pods are being created in the claim's namespace, the operator isn't watching. See the `watchAllNamespaces` row above.

## Debugging `Synced=True Ready=False`

Walk top-down. The contradiction is the clue — at every level ask "what does this say about the level above and below?"

```bash
# 1. XR's view + which composed resources report not-Ready.
kubectl get <xr-kind> <claim-name> -o yaml | yq '.status'
kubectl describe <xr-kind> <claim-name>

# 2. Each composed Object — Synced = "Apply succeeded"; Ready = readinessPolicy result.
kubectl get objects.kubernetes.crossplane.io -l crossplane.io/composite=<xr-name>
kubectl describe object <xr-name>-<resource-name>

# 3. The live K8s resource the Object manages.
kubectl -n <ns> get deploy <name> -o yaml | yq '.status'
kubectl -n <ns> describe pod -l <selector>
kubectl -n <ns> get events --sort-by=.lastTimestamp | tail -30

# 4. Provider-kubernetes — does it actually see the live resource?
kubectl -n crossplane-system logs deploy/provider-kubernetes-... | grep <xr-name>
```

Most-common root causes: PVC `Pending` (wrong/missing `storageClass`), `ImagePullBackOff`, the operator-not-watching pattern.

## Deployment Strategy Migration on a Live Cluster

When you change a Composition from `strategy.type: RollingUpdate` → `Recreate`, the apply fails with:

```text
Deployment "X" is invalid: spec.strategy.rollingUpdate: Forbidden: may not be specified when strategy.type is 'Recreate'
```

The old defaulted `rollingUpdate: { maxSurge, maxUnavailable }` block is still in the live spec, and the API forbids it under `type: Recreate`. The Object goes `Synced=False`; the Deployment keeps running with the old strategy — the migration silently doesn't happen.

**Two fixes — pick by blast radius:**

```bash
# Surgical: strip the orphan rollingUpdate block in place. Pod keeps running; Crossplane reconciles cleanly into Recreate on next pass.
kubectl -n <ns> patch deployment <name> --type=json \
  -p='[{"op":"remove","path":"/spec/strategy/rollingUpdate"}]'

# Nuclear: delete the live Deployment; provider-kubernetes recreates it from the manifest cleanly with type: Recreate.
kubectl -n <ns> delete deployment <name>
```

The nuclear option is what we used on GKE during the ntfy rollout — works every time but causes a brief outage. The surgical patch keeps the pod up.

## "Test Through GitOps" — Don't `kubectl apply` Over a Managed Composition

If a Composition (or any Crossplane resource) is managed by ArgoCD/Flux, a `kubectl apply` to test changes triggers a **flapping war**: your apply → GitOps self-heal reverts → next reconcile re-applies → CompositionRevision counter increments every cycle, composed resources oscillate. Test through the git source (push to the seed-gitea, hard-refresh the app); source of truth wins.

`managedFields` names the writers — diagnostic for who's fighting whom:

```bash
kubectl get composition <name> -o yaml | yq '.metadata.managedFields[].manager'
# Both `argocd-controller` AND `crossplane` writing the Composition = your flap.
```

(The SiliconSaga re-hydrate workflow — push to in-cluster seed-gitea via `update-embedded-git.sh <realm>` — lives in the realm's `siliconsaga-stack` skill.)

## CompositionRevision Flapping — Three Causes

1. **GitOps controller fighting Crossplane** (above — the usual case).
2. **Mutating admission webhook** (Istio/Linkerd sidecar injector, Kyverno policy, PSA defaulter) adds fields to the composed resource that aren't in your manifest. Crossplane patches them out → webhook re-injects on next admission → composed object flaps; Object's `Synced` flips. `kubectl get mutatingwebhookconfigurations` + the live resource's `managedFields`.
3. **Stale `compositionUpdatePolicy: Automatic` adopting the wrong revision.** Automatic picks the revision with the highest `spec.revision` number. If a stale higher-numbered revision lingers (e.g. messy bootstrap history where the Composition was overwritten back and forth), the XR stays pinned to old content even after you apply new. We hit this on a homelab bootstrap.

   ```bash
   # If numbers don't match creation-time ordering, delete the stale higher one.
   kubectl get compositionrevision -l crossplane.io/composition-name=<name>
   kubectl delete compositionrevision <stale-name>
   ```

## Adding an XRD Field and Using It in the Same Commit — ArgoCD Deadlock

Adding a parameter to an XRD **and** setting it in a claim in one commit wedges any
ArgoCD Application syncing both with `ServerSideApply=true`:

```text
ComparisonError: Failed to compare desired state to live state: failed to calculate diff:
error calculating structured merge diff: error building typed value from config resource:
.spec.parameters.<newField>: field not declared in schema
```

**Why it deadlocks, and why waiting does not help.** ArgoCD's structured merge diff
validates the claim against the schema of the **live** CRD — the one Crossplane
generated from the XRD *currently in the cluster*. That schema has no `<newField>`, so
the diff fails. A failed comparison aborts the whole sync, including the XRD in the
same Application that would add the field. Nothing self-heals: the app reports
`Unknown`, `status.sync.revision` advances to the new commit while
`status.operationState` stays pinned to the last one that actually applied, and every
other resource in that Application silently stops deploying too.

**Fix — apply the XRD once, out of band:**

```bash
kubectl --context <ctx> apply -f <component>/crossplane/xrd.yaml

# Crossplane regenerates the CRD with the new field; the diff then succeeds and
# auto-sync takes over. Verify before assuming — and verify the CLAIM:
kubectl --context <ctx> explain <claim-kind>.spec.parameters.<newField>
```

Three things about that check, each of which has produced a false "it worked":

- **`--context` on the verify, not just the apply.** Reading the field back from
  whichever context happens to be current tells you nothing about the cluster you
  just repaired. Easy to miss because the apply above is explicit about it.
- **The claim kind, not the composite.** An XRD that declares `claimNames`
  produces *two* CRDs — `<claimNames.plural>.<group>` for the claim and
  `<names.plural>.<group>` (conventionally `x`-prefixed) for the composite. The
  deadlock is ArgoCD validating a *claim*, so the claim CRD is the one that has
  to have the field. `kubectl explain` takes the kind and resolves this for you.
- **`explain` rather than a jsonpath into `.spec.versions[0]`.** Index 0 is
  whichever version happens to be listed first, which is not necessarily the one
  the claim is served at; on a multi-version XRD that reads the wrong schema and
  reports a missing field that is present, or vice versa. `explain` resolves the
  served version itself, prints the field's type and description on success, and
  exits non-zero with `field "<newField>" does not exist` on failure — so it
  works in a script without parsing an empty string as either answer.

**Hydrate the seed first, then apply.** The apply un-wedges the sync, and ArgoCD then applies whatever the Git source holds at that moment. If the seed still has the old XRD, the field is removed again within seconds.

This is one of the rare cases where `kubectl apply` over a GitOps-managed resource is
correct rather than the flapping mistake below — you are applying *the same content
git already has*, purely to break the ordering cycle, not diverging from it.

**Avoiding it.** Split across two merges (XRD first, then the claim that uses it), or
give the new field a `default` and omit it from the claim until the XRD has landed
everywhere. Note that a `default` in the XRD does **not** save you if the claim sets
the field explicitly — the claim is what fails to type-check. This bites **every**
cluster on the older XRD independently, so a fix verified on one environment says
nothing about the others; expect to repeat it per cluster.

## Common Mistakes

- **`kubectl apply` over a GitOps-managed Composition** → flapping war. Test through the git source instead.
- **Changing `strategy.type` to Recreate via Composition update without clearing `rollingUpdate`** → `Forbidden` API error, Object Synced=False, live Deployment unchanged. Patch or delete.
- **`--set watchNamespace=""`** on a Helm-installed operator → silently no-ops, operator only watches own namespace, Claim never goes Ready.
- **CEL query on `status.<field>` before the operator writes status** → transient `no such key: status`. If permanent: operator isn't watching the claim's namespace.
- **v1alpha1 `Object` with `readiness: { policy: DeriveFromCelQuery }`** → not supported. Use `kubernetes.crossplane.io/v1alpha2`.
- **Applying `ProviderConfig` before the Provider is `Healthy`** → `no matches for kind`. `kubectl wait --for=condition=Healthy providers.pkg.crossplane.io --all --timeout=120s` first.
- **Default operator security context clashes** (Rancher Desktop, strict PSA) — `runAsNonRoot` errors. Override in the Composition manifest (e.g. `initContainer.containerSecurityContext.runAsNonRoot: false`).
- **XRD v1 deprecation warning** — cosmetic; migrate to v2 when ready, v1 still works.
- **Adding an XRD field and setting it in a claim in the same commit** → ArgoCD `ComparisonError: field not declared in schema`, and the whole Application stops syncing. Apply the XRD out of band once. See the section above.
- **Letting the XR suffix leak into Helm-chart workload names.** A `Release` named `{{ XR name }}-myapp` produces pods/Services like `myapp-v4ktr-...` that change whenever the claim is recreated. If anything references those names statically (ESO store URLs, HTTPRoute backendRefs, kuttl asserts, docs), set `fullnameOverride` in the chart values. Caught live in nidavellir's OpenBao composition — heimdall's suffixed workloads are the counter-example where nothing external cares.
- **Helm values written for an older chart's image shape.** Charts periodically split `image.repository` into `registry` + `repository` (vault/openbao 0.28.x did). Re-setting the old combined form renders `quay.io/quay.io/...`. Check `helm show values` for the deployed chart version before carrying values forward.

## Implementation Sketch

```yaml
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: <name>-default
spec:
  compositeTypeRef: { apiVersion: ..., kind: X... }
  mode: Pipeline
  pipeline:
    - step: load-environment
      functionRef: { name: function-environment-configs }
      input:
        apiVersion: environmentconfigs.fn.crossplane.io/v1beta1
        kind: Input
        spec:
          environmentConfigs:
            - { type: Reference, ref: { name: cluster-identity } }

    - step: render-resources
      functionRef: { name: function-go-templating }
      input:
        apiVersion: gotemplating.fn.crossplane.io/v1beta1
        kind: GoTemplate
        source: Inline
        inline:
          template: |
            {{- $env := index .context "apiextensions.crossplane.io/environment" -}}
            ---
            apiVersion: kubernetes.crossplane.io/v1alpha2
            kind: Object
            metadata:
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: my-deployment
              name: {{ .observed.composite.resource.metadata.name }}-deployment
            spec:
              readiness:
                policy: DeriveFromCelQuery
                celQuery: object.status.availableReplicas >= 1
              forProvider:
                manifest:
                  apiVersion: apps/v1
                  kind: Deployment
                  spec:
                    strategy:
                      type: Recreate   # if mounting a single-replica RWO PVC
                    # ...

    - step: auto-ready
      functionRef: { name: function-auto-ready }
```

## Sources

- [Crossplane Compositions](https://docs.crossplane.io/latest/concepts/compositions/)
- [`crossplane render`](https://docs.crossplane.io/latest/cli/command-reference/#render) + [`crossplane beta validate`](https://docs.crossplane.io/latest/cli/command-reference/#beta-validate)
- [function-go-templating](https://github.com/crossplane-contrib/function-go-templating) + [function-environment-configs](https://github.com/crossplane-contrib/function-environment-configs)
- [provider-kubernetes `Object`](https://github.com/crossplane-contrib/provider-kubernetes) — v1alpha2 for `DeriveFromCelQuery`
- See sibling skill `argocd-gitops` (test-through-GitOps applied at the ArgoCD layer). Cross-component refs: Heimdall's `kube-prometheus-stack` (RWO+Recreate, SSA migration applied to a real workload), Heimdall's `alertmanager-config` (same pattern), root `kuttl-testing` (end-to-end Claim→Ready testing), and the realm's `siliconsaga-stack` (re-hydrate-to-test workflow).
