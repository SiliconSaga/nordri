# Nordri Bootstrapping Strategy

This document details the bootstrapping process for Nordri clusters (GKE and Homelab).
It solves the "Chicken and Egg" problem of GitOps (ArgoCD needing a repo to install
itself) by injecting a **Seed Gitea** as the very first step.

**Nordri covers Layers 2–4.** Layers 5+ (platform services, user workloads) belong to
Nidavellir and Demicracy — separate repos deployed by ArgoCD once Nordri is stable.

## Bootstrap Layers

### Layer 1 — The Substrate (Kubernetes)
Provision the raw cluster before running any scripts.

- **GKE**: `./gke-provision.sh create`
- **Homelab**: pre-existing k3s (Rancher Desktop) or Docker Desktop's built-in Kubernetes. Docker Desktop on Windows needs the WSL2 VM on cgroup v2 for Kubernetes 1.36+ (the kubelet refuses cgroup v1 by default); `wsl --update` and a reboot get there. Its storage classes are named `standard`/`hostpath`, so bootstrap Step 0b aliases the default one as `local-path`, the name cluster-identity promises.

### Layer 2 — The Seed (Gitea + Nidavellir hydration)
`./bootstrap.sh <realm> <cluster>`

Both this script and `update-embedded-git.sh` use plain `kubectl`, which follows the kubeconfig's **current context** — not the `ws k8s` guard scope, which wraps only `ws k8s` and does not switch the context. Each refuses to start when the current context does not fit the cluster's environment (resolved from its identity): `gke` needs a `gke_*` context, `homelab` refuses one, and `KUBE_CONTEXT=<name>` pins the exact context and fails on any other. A cluster whose live identity (`nordri/cluster-identity`) names a different cluster than the one given is refused too. Switch with `kubectl config use-context` first; the scripts never switch for you and take no `--context` flag.

`<realm>` names the **owning realm**; `<cluster>` is this cluster's name. The cluster's identity (environment, role, maturity, storage class, domain, GCP project...) is resolved from the realm's `clusters/<cluster>.yaml` over the environment defaults (a cluster with no file is a homelab lab at bootstrap maturity) and written to the cluster as ConfigMap `nordri/cluster-identity` **before anything else** (Layer -1); a second `scripts/identity.sh apply` after Crossplane is ready also writes the EnvironmentConfig. Nothing per-cluster is stamped into the hydrated manifests. The whole realm checkout is hydrated into a seed-Gitea repo named `<realm>` under the realm's org, and the realm root-app reads its `cluster` path. `REALM_DIR` overrides the default `<workspace>/realms/<realm>` resolution.

- Installs **Gitea** (Helm, `gitea` namespace, ephemeral — no persistence)
- **Resolves Gitea admin credentials** and persists them to the
  `gitea/gitea-admin-credentials` Secret. Resolution order is
  `GITEA_PASS` env var → existing Secret → freshly-generated random
  password (~143 bits via `openssl rand`). The Secret is then written
  unconditionally to match. The script does not generate or rotate
  passwords for you — `GITEA_PASS=<value>` is the user-supplied path
  for any case where you already know the live password.
- **Refuses a cluster the pre-Phase-3 code bootstrapped**, before
  writing anything: when `argo/nordri-root` exists and its
  `spec.source.repoURL` is not under `http://git.gitops.svc.cluster.local:3000/`,
  a re-run would switch Git with no finalizer step and the prune would
  delete what the old Applications deployed. Run
  `scripts/migrate.sh <realm> <cluster>` on that cluster instead; it refuses while any Application is not Healthy, since its last step waits for all of them (`MIGRATE_ACCEPT_UNHEALTHY=1` goes on with a warning).
- Creates the realm's orgs and every repository its Forgejo claim lists (`cluster/forgejo/claim.yaml`: nordri, nidavellir, mimir, heimdall, the realm, and whatever the realm adds) in Gitea via API
- Hydrates the repos from local checkouts exactly as they are (executable bits from the checkout's index, so a Windows checkout hydrates the same tree as a Linux one); each hydration commit carries a `Source-Commit: <sha>` trailer
- Sibling checkouts are expected next to nordri (`components/<name>`); override one with `<NAME>_DIR` (`NIDAVELLIR_DIR`, `XENFORO_K8S_DIR`); a repository with no checkout is snapshotted shallow from its GitHub upstream (`HYDRATE_CLONE_MISSING=0` turns that off)

Retrieve the active password:

```bash
kubectl get secret -n gitea gitea-admin-credentials \
  -o jsonpath='{.data.password}' | base64 --decode
```

### Layer 2.5 — Crossplane Core

- Installs **Crossplane Core** (CRDs must exist before ArgoCD syncs ProviderConfigs)

### Layer 2.6 — Traefik (pre-ArgoCD)

- Installs **Traefik** via Helm into `kube-system`
- Registers `IngressRoute`/`Middleware`/etc. CRDs needed by ArgoCD-managed resources
- Installs **Gateway API CRDs** (bundled by Traefik chart 38+) — verified post-install
- Sets `gateway.enabled=false` — the Gateway resource is owned by Vegvísir (Nidavellir)
- On GKE: provisions the LoadBalancer service (source of the cluster's external IP)

### Layer 2.7 — Crossplane Providers + Functions
- Applies `crossplane-providers.yaml` and waits for all providers to become Healthy
- Must be healthy before ProviderConfigs (Layer 2.8) can be applied
- Functions: `function-auto-ready`, `function-go-templating`,
  `function-environment-configs`. The last one is required for the
  cluster-identity pattern — see [`cluster-identity.md`](cluster-identity.md)
  for how downstream compositions consume per-environment values
  (`storageClass`, `domain`, etc.) without claim parameters or per-environment
  hydration

### Layer 2.8 — Crossplane ProviderConfigs + RBAC
- Applies `crossplane-configs.yaml` (ProviderConfig CRDs now exist from Layer 2.7)

### Layer 2.9 — OpenBao seal key (homelab only)
- Creates namespace `openbao` and, if absent, Secret `openbao-seal-key` holding a random 32-byte static seal key
- Never replaced on re-run: a new key cannot decrypt the existing barrier
- A key minted from Windows Git Bash before 2026-09-16 carries a trailing carriage return (openssl's CRLF) and is not valid base64. Check with a length test (44 characters, no CR); while the cluster is still on the Shamir default the key is unused and can simply be deleted and recreated, after graduation it must not be touched
- GKE skips this; its OpenBao seals through Cloud KMS via Workload Identity, provisioned once by `./gke-provision.sh openbao-seal-setup` (see below)

### Layer 3 — ArgoCD
- Installs **ArgoCD** via Helm (`argo` namespace, chart pinned to `ARGOCD_CHART_VERSION`, controller metrics on)
- Applies the Root Application pointing at internal Gitea → ArgoCD takes over
- Layer 4 then adopts the release under `platform/fundamentals/apps/argocd.yaml` (same chart version, same values), so ArgoCD updates itself from Git from then on; the metrics Service it renders is what Heimdall's `ArgoCDApplicationUnknown` rule reads. On a cluster bootstrapped before the pin the adoption is an in-place upgrade rather than a no-op (homelab rolled 10.1.2 → 10.9.1 cleanly on 2026-10-01); expect the same on GKE, which was at 9.5.14

### Layer 4 — Fundamentals (ArgoCD-managed)
ArgoCD syncs the Nordri app-of-apps. Components vary by target:

| Component | GKE | Homelab |
|---|---|---|
| Traefik (adopted by ArgoCD) | ✅ | ✅ |
| Crossplane (adopted by ArgoCD) | ✅ | ✅ |
| ArgoCD (adopted by ArgoCD) | ✅ | ✅ |
| Velero | ✅ (placeholder creds) | ✅ (Garage S3) |
| Garage S3 | ❌ | ✅ |

### Layer 5 — Garage layout, keys, buckets (homelab only)

Waits for the Garage pod, assigns its layout, then creates one key and one bucket per consumer: `velero-service-key` / `velero-backups` (Secret `velero/velero-credentials`) and `openbao-backup-key` / `openbao-backups` (Secret `openbao/openbao-backup-s3`, keys `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`, the openbao-helm chart's `s3CredentialsSecret` contract). The OpenBao Secret is created only if absent, so a re-run never rotates it by accident. On GKE the equivalents are `./gke-provision.sh velero-setup` and `openbao-backup-setup` (below).

Longhorn was a homelab component until 2026-08-26 and is retired — see the
homelab overlay for why, including the manual webhook cleanup a cluster that
already had it still needs. `local-path` is the only storage class in use.

cert-manager is **not** a Nordri Layer 4 component. It is deployed by
Vegvísir (Nidavellir Tier 2) via ArgoCD sync-waves after Nordri stabilises.

### Layer 5b — OpenBao init, configure, seed

Runs after ArgoCD has deployed OpenBao (nidavellir, sync-wave 10); waits up to ten minutes for the pod, then skips with a note if it never appears. Everything here is idempotent, so a re-run on a configured cluster changes nothing. Functions live in `lib/openbao.sh`. Configure also writes the `forgejo-init` policy and role (create-only writes under `secret/forgejo`, for Forgejo's credentials Job — nidavellir `docs/forgejo.md`); on a live vault, `./openbao-configure.sh <target> [realm]` is how a new role reaches it.

- **Init and unseal** (homelab; on GKE only with `OPENBAO_AUTO_INIT=1`): `bao operator init` with 3 shares / threshold 2, material parked in Secret `openbao/openbao-init` (`init.json` and `root_token` keys, the layout the runbooks and tests read). A Shamir instance is unsealed from two parked shares; an instance sealed on an auto seal is reported as a broken seal backend instead. A leftover `openbao-init` next to an uninitialized instance (wiped storage) is kept under a timestamped name and a fresh init proceeds. On GKE without the flag, init stays a human step: shares to the password manager first, then the material parked in Secret `openbao/openbao-init` (`init.json` plus a `root_token` key, per nidavellir's runbook) — Layer 5b authenticates through that Secret, so without it a re-run reports what to park and does nothing else. With it, re-running bootstrap does the rest. Init or unseal failing under automatic mode stops bootstrap outright rather than finishing green with an unusable vault.
- **Configure**: KV v2 at `secret/` (an existing mount must already be KV v2, or the run stops), Kubernetes auth trusting the in-cluster API, the read-only `eso-read` policy, `eso-role` bound to External Secrets' ServiceAccount, the `openbao-backup` policy and role (read on `sys/storage/raft/snapshot` only, bound to the chart's `openbao-snapshot` ServiceAccount so the daily snapshot CronJob can copy the vault out encrypted and read nothing else), and the `secret/demo` canary. This is realm plan Task A1.5 Steps 3–4, no longer typed by hand. "Absent" means an explicit not-found from OpenBao; any other metadata error stops the run rather than risking a write over a live value.
- **Seed**: if the owning realm carries an `openbao-seeds` file (`<REALM_DIR>/openbao-seeds`, or `OPENBAO_SEEDS_FILE`), each declared path that does not exist is written once with a generated 32-byte value per key. Format: one line per path, `secret/<path> <key> [<key>…]`, `#` comments. Existing paths are never touched. nordri sees only path and key names; what they are for is the realm's business.

Secret hygiene: no key material is ever placed in an argument list or a shell variable. The root token and shares move pod → Secret → pod as pipes; the two places a value has to rest (init output before the Secret exists, generated seed values before the put) are 0600 files in a 0700 scratch directory, removed on success. Because init is irreversible, its output file is deliberately left in place, and its path printed, if creating or reading back the Secret fails.

#### Standalone: `openbao-init.sh` and `openbao-configure.sh`

The same lib, without a bootstrap run, for a live cluster (the realm's 2026-09-16 go-live design):

```bash
./openbao-init.sh gke ~/openbao-init/gke.json    # init once; material → Secret AND that file (0600, parent created 0700)
./openbao-configure.sh gke realm-siliconsaga     # mount, auth, policies, roles, canary, realm seeds
```

`openbao-init.sh` refuses an initialized instance (init material can be minted exactly once), refuses an output file that already exists, and never prints the material — it prints `bao status`. The operator moves the file's contents into the password safe and deletes it; the in-cluster `openbao-init` Secret is the second copy (realm ADR 0002 custody plus the safe). `openbao-configure.sh` is idempotent, so it is also how a new policy or seed path is added after the fact. Both check the kubectl context like bootstrap does.

### Nidavellir (Tier 2) — Platform Services
ArgoCD syncs Nidavellir from the internal Gitea. Vegvísir deploys in sync-wave order:

| Wave | Resource |
|---|---|
| 10 | cert-manager |
| 11 | SelfSigned ClusterIssuer (bootstrap) |
| 12 | traefik-gateway-default-cert Certificate |
| 13 | Traefik Gateway resource |
| 15 | letsencrypt-gateway-staging + letsencrypt-gateway ClusterIssuers |

## Post-Bootstrap (GKE)

After the root app is applied the bootstrap script waits for the Traefik LB IP.
cert-manager and the Gateway deploy automatically via ArgoCD.

### OpenBao auto-unseal (one-time)

```bash
./gke-provision.sh openbao-seal-setup
```

Enables Cloud KMS, creates key ring `openbao` / key `unseal` in the region `identity/defaults-gke.yaml` names as `gcpRegion` (read from that file, not hardcoded; a `GCP_REGION` that disagrees is an error), a service account with encrypt/decrypt plus read (`cloudkms.viewer`, because the seal checks the key exists before wrapping) on that key only, and the Workload Identity binding for `openbao/openbao`. Idempotent. On a cluster whose OpenBao is already initialized, follow it with the one-time seal migration in nidavellir's `docs/secrets-management.md` — or, when the vault holds nothing worth keeping, wipe it and init fresh under the seal with `./openbao-init.sh` (the go-live path).

### OpenBao snapshot backups (one-time)

```bash
./gke-provision.sh openbao-backup-setup
```

Creates bucket `gs://<project>-openbao-backups` in `gcpRegion` (uniform access; an existing bucket elsewhere is refused) with a 30-day lifecycle rule, the `openbao-backup` service account with `objectCreator` and `objectViewer` on that bucket only (no delete, no overwrite: the lifecycle rule is the only thing that removes snapshots), and — once, when Secret `openbao/openbao-backup-s3` is absent — an HMAC key for it, parked in that Secret as `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`. The chart's snapshot agent (CronJob `openbao-snapshot`, enabled by nidavellir's openbao composition) uploads a Raft snapshot daily at 05:00 UTC over the GCS S3-interop endpoint; HMAC rather than Workload Identity because s3cmd speaks only S3, the same reasoning Mimir's MySQL backups document. Re-runs keep an existing Secret; a run that finds keys on the service account but no Secret refuses to mint another and says how to park or retire them. Requires a `gke_*` kubectl context, checked before anything is created.

To test it, `kubectl create job --from=cronjob/openbao-snapshot`. A manual run updates `kube_cronjob_status_last_successful_time`, so it also satisfies snapshot-staleness alert rules.

### Automated DNS (recommended)

Set these env vars before running `bootstrap.sh` to have DNS updated automatically:

```bash
export NAMECHEAP_API_USER=your-username
export NAMECHEAP_API_KEY=your-api-key
export NAMECHEAP_DOMAIN=cmdbee.org   # default; override for other domains
./bootstrap.sh realm-siliconsaga gke-prod
```

The script updates `@` and `*` A records to the Traefik LB IP via the NameCheap API,
then cert-manager can issue certs as soon as DNS propagates (~1–5 minutes).

> **`setHosts` replaces the domain's whole record set.** The script sends only `@` and `*`, so every other record on the domain is deleted. That's fine on a domain holding nothing else and destructive on one that does (terasology.org). A single-record change needs getHosts → replace one entry → setHosts with all of them.

**One-time NameCheap setup:**
1. Log in → Profile → Tools → API Access → Enable API
2. Whitelist your public IP: `curl https://api.ipify.org`
3. Copy the API key

If the call fails (e.g. your IP changed), `bootstrap.sh` falls back to manual
instructions. Re-run `scripts/update-dns-namecheap.sh` once the whitelist is updated.

**Testing the script without touching real DNS:**

```bash
NAMECHEAP_API_USER=sandboxuser NAMECHEAP_API_KEY=sandboxkey \
  NAMECHEAP_SANDBOX=true \
  ./scripts/update-dns-namecheap.sh cmdbee.org 1.2.3.4
```

Requires a separate account at [sandbox.namecheap.com](https://www.sandbox.namecheap.com).

### Manual DNS (fallback)

If credentials are not set, `bootstrap.sh` prints the LB IP and these steps:
1. Point `@` and `*` A records at the printed Traefik LB IP at your registrar
2. Test cert issuance with `letsencrypt-gateway-staging` before using production
   (see `nidavellir/demos/whoami/` for a ready-made validation app)

## Updating a running cluster

To push local changes to Gitea without reinstalling anything:

```bash
./update-embedded-git.sh <realm> [--target forgejo|seed]
```

This re-hydrates every repository the realm's Forgejo claim lists (nordri, nidavellir, mimir, heimdall, the realm, and any the realm adds) plus the vendor mirrors, and triggers an ArgoCD sync. A claimed repository with no checkout on this machine is snapshotted shallow from its GitHub upstream's default branch instead, announced as such; `HYDRATE_CLONE_MISSING=0` turns that stand-in off, and the repository is then skipped with a warning while the run still reaches the ArgoCD sync and reports completion (`HYDRATE_REQUIRE_SRC=1`, which `scripts/migrate.sh` sets, takes no stand-in and makes the absence fatal). The target defaults to whatever the `gitops/git` Service points at; `--target forgejo` pushes to the cluster's Forgejo instead and is refused on every `prod` cluster (a graduated one's Forgejo is written only by its puller) and leaves the vendor mirrors to Forgejo's own read-only pull mirrors; `--target seed` pushes to the seed Gitea even on a graduated cluster, where the Service points at Forgejo (this is what `scripts/reseed-gitea.sh` prints, so the reinstalled seed is the one that gets filled).

**Hydration pushes your local working tree, not GitHub.** Each repo goes up as a forced orphan snapshot of the local checkout, so hydrating from a machine that lacks a change deletes that change from the cluster with no error (an Alertmanager routing change was once rolled back this way). Before hydrating, check that the clone is at or ahead of what's running. A claimed repository you have no checkout of goes up from GitHub's default branch instead (unless `HYDRATE_CLONE_MISSING=0`; `scripts/migrate.sh` never does this), so compare that branch with what the cluster runs for it, the same way. Treat uncommitted live cluster config as scheduled for deletion: a hand-set `maturity` in cluster-identity gets regressed by the next full hydrate and tears down Forgejo, so commit identity changes first. A GitHub push alone never reaches the cluster.

**Vendor mirrors carry real history and tags.** `hydrate_vendor_mirrors` (`lib/hydrate.sh`, called by both scripts) pushes each mirror's branches and tags, which is what lets `keycloak-operator` pin `targetRevision: "26.6.3"`. A mirror missing locally only warns ("Run 'ws clone …'"), so a fresh machine needs `ws clone keycloak-k8s-resources` first or the pin never resolves.

**Nidavellir is patched per target on the way in** (`lib/patch-nidavellir.sh`):

- vegvisir points at its env overlay. On homelab the Let's Encrypt wildcard cert never issues, and a websecure listener referencing it goes `Programmed=False (InvalidCertificateRef)`, failing every HTTPS HTTPRoute with `NoMatchingParent`. The homelab overlay uses `traefik-gateway-default-cert` instead.
- The Tailscale operator hostname is stamped `tailscale-operator-<machine>` on homelab (`-gke` on GKE), so two homelab clusters don't collide on one device name. A rebuilt cluster re-registers the same name, and Tailscale appends `-1` if the old tagged device lingers (tagged nodes don't expire). Delete the operator device on teardown, or register it as ephemeral.

### Talking to Gitea over a real ingress (skipping port-forward)

By default the script reaches Gitea via `kubectl port-forward` to
`localhost:3000`. On clusters that already have the Gitea HTTPRoute
deployed (see `platform/fundamentals/ingress/gitea-{homelab,gke}.yaml`)
you can skip the port-forward by setting `GITEA_HOST`:

```bash
GITEA_HOST=gitea.cmdbee.org ./update-embedded-git.sh realm-siliconsaga
GITEA_HOST=gitea.localhost  ./update-embedded-git.sh realm-siliconsaga
```

Useful when:
- Workstation's git credential manager intercepts `localhost:3000`
  (notably Windows Git Credential Manager + a `provider=generic` config).
- Gitea is reachable directly via DNS and the port-forward is just
  overhead.

`GITEA_SCHEME` (default `http`) controls the URL scheme; once the
Vegvísir wildcard cert lands on the Gateway listener, set
`GITEA_SCHEME=https` to encrypt credential traffic.

### Credentials

The credentials follow the target. For the seed (`bootstrap.sh`, and
`update-embedded-git.sh` whenever its target is the seed, by default or
with `--target seed`) the admin password comes from the
`gitea/gitea-admin-credentials` Secret and the username is fixed to
`nordri-admin` in both scripts: the seed's admin is created under that
name (the repoURLs name the org, not the user), and the Secret's
`username` field is written for introspection only. For Forgejo
(`update-embedded-git.sh` when the `gitops/git` Service points there, or
with `--target forgejo`) both the username and the password are read from
the `forgejo/forgejo-admin` Secret, which the Forgejo composition
writes. Pass `GITEA_PASS=<value>` to override the password for either
target (post-rotation, a Secret not yet written back, etc.); the
username is never overridden.

`bootstrap.sh` *writes* the seed Secret based on env-var-or-Secret-or-random
resolution. `update-embedded-git.sh` *reads* only — it fails fast if no
value is available rather than fabricating one.

`/api/v1/version` returning 200 while `/api/v1/user` returns 401 means the stored credential is stale: reset it with `gitea admin user change-password` (below) rather than reinstalling.

#### Rotating the Gitea admin password

The script doesn't rotate passwords directly because the Helm chart
preserves the existing admin user on upgrade. The supported flow:

1. Change the password in Gitea (UI: Site Administration → Users; or
   `kubectl exec -n gitea deploy/gitea -- gitea admin user change-password \
     --username nordri-admin --password '<new>'`).
2. Update the Secret so other scripts see the change:

   ```bash
   kubectl create secret generic gitea-admin-credentials -n gitea \
     --from-literal=username=nordri-admin \
     --from-literal=password='<new-password>' \
     --dry-run=client -o yaml | kubectl apply -f -
   ```

   Do not rotate through a `bootstrap.sh` re-run: on a cluster the pre-Phase-3
   code bootstrapped it refuses (its root Application still reads the old
   `nordri-admin` repositories; `scripts/migrate.sh` is the path for that
   cluster), and on any existing cluster it re-runs every layer to change one
   Secret.

This is a temporary state — the longer-term plan is to drive Gitea
credentials through OpenBAO once it ships in Nidavellir.

## Graduation

A cluster reads its Git through the stable Service `gitops/git`, which bootstrap points at the seed Gitea. `scripts/graduate.sh <realm> <cluster>` repoints it at the cluster's Forgejo (it follows kubectl's current context and refuses when the live identity names another cluster). The repositories it checks are the realm's Forgejo claim (`cluster/forgejo/claim.yaml`).

- **Graduate** (default): needs maturity `durable` or `full`, a healthy Forgejo with `main` on every claimed repository, every vendor mirror and every vendor tag the Applications pin, and, on a `prod` cluster, a successful puller run (the `forgejo-puller-state` ConfigMap, or until it exists the newest Job of CronJob `forgejo-puller`; an on-demand `kubectl create job --from=cronjob` Job counts, kubectl gives it the same owner). It then compares the seed's trees with Forgejo's; any difference stops it with exit 2 unless `--accept-diff`. A `test`-role cluster has its Forgejo filled first, by a verbatim push of the seed's trees (so an empty Forgejo can pass), which means a refusal from the vendor-mirror, tag or puller checks can come after Forgejo was written. Then it repoints, hard-refreshes and waits for Synced and Healthy; an Application without automated sync only has to be Healthy, since OutOfSync there waits for a human, not for Git.
- **`--rollback`**: repoints at the seed. It compares the same way (`--accept-diff`); `--refresh-seed` first pushes Forgejo's `main` into the seed. With Forgejo unreadable it can only compare the seed snapshots' `Source-Commit:` trailers with what the puller recorded, so it requires `--accept-unverified` (and refuses `--refresh-seed`).
- **`--retire-seed`**: removes the seed Gitea. It refuses until the Service has read Forgejo for three days (72h; `--force` overrides only that duration) and re-checks Forgejo's preconditions. A prod cluster's seed stays through Phase 4's restore drills: the script refuses there, `--force` or not.

All three modes read the seed and Forgejo through port-forwards the run itself opens: a listener already on 3000 or 3001 is refused, since it could be another cluster's server. One run holds a cluster at a time, through the ConfigMap `gitops/graduate-lock` (taken at the start, removed at exit), so a rollback cannot repoint the Service while a retirement is between its checks and the uninstall; a run killed outright leaves the ConfigMap behind, to delete by hand. With Forgejo unreadable, a seed snapshot that cannot be read either refuses the rollback: `--accept-unverified` covers an unverified comparison, not an unreadable destination.
## Diagrams

### Bootstrap sequence (L2–L4)

```mermaid
graph TD
    Local[Local Machine] -->|gke-provision.sh| L1[L1: GKE Cluster]
    Local -->|bootstrap.sh| L2[L2: Seed Gitea]
    L2 --> L25[L2.5: Crossplane Core]
    L25 --> L26[L2.6: Traefik + Gateway API CRDs]
    L26 --> L27[L2.7: Crossplane Providers]
    L27 --> L28[L2.8: ProviderConfigs]
    L28 --> L3[L3: ArgoCD]
    L3 -->|Root App| L4[L4: Fundamentals]
    L3 -->|Nidavellir App| N[Vegvísir / Mimir / Heimdall / ...]
```

### ArgoCD sync-wave ordering (Nidavellir/Vegvísir)

```mermaid
graph LR
    CM[cert-manager\nwave 10] --> SI[SelfSigned Issuer\nwave 11]
    SI --> DC[Default Cert\nwave 12]
    DC --> GW[Gateway\nwave 13]
    GW --> LE[LetsEncrypt Issuers\nwave 15]
```

## Validation

After bootstrap completes and DNS is updated, run the full test suite:

```bash
# Nordri platform substrate
kubectl kuttl test --config kuttl-test-gke.yaml

# Nidavellir routing layer (assumes nidavellir is a sibling directory)
cd ../nidavellir
kubectl kuttl test --config kuttl-test.yaml

# End-to-end cert issuance (requires DNS to be propagated)
WHOAMI_DOMAIN=test.cmdbee.org kubectl kuttl test --config kuttl-test-e2e.yaml
```

See `docs/kuttl-tests.md` for full test structure and design notes.
