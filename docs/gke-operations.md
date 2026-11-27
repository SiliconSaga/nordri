# GKE operations

Traps from running the live GKE cluster. `gke-provision.sh` builds scratch clusters with different settings (no autoupgrade, `e2-standard-2`), so none of this shows up there.

## Capacity is request-bound, and nodes are ephemeral

The default pool runs autoUpgrade, autoRepair, surge upgrades and autoscaling, so node identity churns without anyone touching it. Nothing may depend on a node's disk or IP.

Nodes sit at or near 100% of CPU *requests* while `kubectl top` looks idle. Read requests, not `top`, for headroom. GKE's own system daemons take ~19% of an e2-highmem-2.

## Autoscaler quirks

- The cluster autoscaler ignores unschedulable DaemonSet pods, so they never trigger a scale-up. A node too full for a DaemonSet's request just goes without it.
- Raising `minNodeCount` doesn't move the MIG target until the next scale-up evaluation. `gcloud container clusters resize --num-nodes N` forces it.
- The `optimize-utilization` profile bin-packs, so trimming requests packs nodes tighter rather than freeing room. Starved workloads need requests *added*.

## Cloud Logging cost

The mechanics (sink vs bucket, filter verification, the fluent-bit chatter) are in Heimdall's `kube-prometheus-stack` skill. Cluster-specific facts:

- Exclusions go on the `_Default` sink (`gcloud logging sinks update _Default --add-exclusion=...`). Bucket `--restricted-fields` is read-side access control and saves nothing.
- Live exclusions (verified 2026-11): `fluentbit-localhost-2021-noise`, `artifactory-observability-noise`, ingress 410s, loki, loki-canary, and Jenkins `ApiRateLimitChecker`. Cluster monitoring is `SYSTEM` only. List them with `gcloud logging sinks describe _Default`.
- To find new noise, run a Log Analytics top-N over `_AllLogs` grouped by log_name, namespace, container and severity. Enabling Log Analytics on a bucket is irreversible.
- The exclusions are hand-applied, not IaC, so a project recreate loses them. Codifying them is still open.
