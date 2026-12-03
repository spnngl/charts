# buildkit

Rootless BuildKit daemon (buildkitd) with mTLS, a local cache volume and every observability signal it offers

Runs [BuildKit](https://github.com/moby/buildkit) `buildkitd` rootless,
reachable over gRPC with mutual TLS, for `buildctl` and `docker buildx`
(`remote` driver) clients. The image is
[`ghcr.io/spnngl/images/buildkit`](https://github.com/spnngl/images/tree/main/containers/buildkit):
rootless, uid 65532, `rootlesskit` entrypoint.

## Install

Rootless BuildKit creates user and mount namespaces and runs with
`Unconfined` seccomp and AppArmor: the namespace must allow the Pod Security
Standard `privileged`.

```sh
kubectl create namespace buildkit
kubectl label namespace buildkit pod-security.kubernetes.io/enforce=privileged
```

### TLS

The chart never creates the TLS Secret (`tls.mode: mtls`, default). It
expects the cert-manager keys `ca.crt`, `tls.crt`, `tls.key`, in a Secret
named after the release (`tls.existingSecret` to override). The server
certificate must cover the Service name and, for the StatefulSet, the
per-pod names of the headless Service:

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: buildkit
  namespace: buildkit
spec:
  secretName: buildkit
  issuerRef: {kind: Issuer, name: buildkit-ca}   # a CA issuer: clients need its ca.crt
  dnsNames:
    - buildkit
    - buildkit.buildkit.svc
    - "*.buildkit-headless.buildkit.svc"
  usages: [server auth]
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: buildkit-client
  namespace: ci
spec:
  secretName: buildkit-client
  issuerRef: {kind: Issuer, name: buildkit-ca}
  commonName: ci
  usages: [client auth]
```

buildkitd loads the certificates at startup only: restart the pods after a
renewal (or let [Reloader](https://github.com/stakater/Reloader) do it with
`podAnnotations: {reloader.stakater.com/auto: "true"}`).

```sh
helm install buildkit oci://ghcr.io/spnngl/charts/buildkit --version <version> -n buildkit

buildctl --addr tcp://buildkit.buildkit.svc:1234 \
  --tlscacert ca.crt --tlscert tls.crt --tlskey tls.key \
  build --frontend dockerfile.v0 --local context=. --local dockerfile=.

docker buildx create --name k8s --driver remote \
  --driver-opt cacert=ca.crt,cert=tls.crt,key=tls.key,servername=buildkit.buildkit.svc \
  tcp://buildkit.buildkit.svc:1234
```

`tls.mode: insecure` serves plain TCP instead: **anyone who reaches the port
runs builds on your nodes**. Keep the NetworkPolicy and its
`networkPolicy.grpc.from` tight then.

## Cache and workload

`persistence.type` picks where the local cache (`/var/lib/buildkit`) lives,
and the workload with it:

| `persistence.type` | Workload | Cache |
|---|---|---|
| `volumeClaimTemplate` (default) | StatefulSet, `Parallel` | one PVC per pod (`state-<fullname>-<n>`), kept on uninstall and scale-down |
| `emptyDir` | Deployment, `RollingUpdate` | lost with the pod: pair it with a remote cache |
| `existingClaim` | Deployment, `Recreate`, 1 replica at most | the claim you provide |

The volume must be block storage mounted without `nosuid` / `nodev` (overlay
snapshots, setuid binaries in builds): no NFS.

`volumeClaimTemplate` fields are immutable on a StatefulSet. To grow the
volumes, patch each PVC (StorageClass with `allowVolumeExpansion`), then
delete the StatefulSet with `--cascade=orphan`, upgrade with the new size,
then restart the pods: buildkitd reads the volume size once, at startup, to
size the GC percentages.

### Garbage collection

buildkitd's default GC policy fits a laptop, not a build server: it caps the
cache at **100 GB** whatever the volume size, and drops every cache mount
(`RUN --mount=type=cache`) unused for 48h. The chart replaces it
(`config.worker.oci.gcpolicy`):

| Rule | Deletes |
|---|---|
| `source.local`, `source.git.checkout`, `keepDuration: 48h` | build contexts and git checkouts unused for 48h: cheap to fetch again |
| `regular`, `source.local`, `source.git.checkout`, `maxUsedSpace: 75%`, `minFreeSpace: 15%` | layers, contexts and checkouts, least recently used first, until usage and free space are back within bounds |
| same sizes, no filter | then cache mounts (`RUN --mount=type=cache`), which no remote cache can restore |
| same sizes, `all: true` | then internal and frontend records |

Layers go first: a remote cache brings them back, nothing brings back a cache
mount. The flip side: cache mounts that alone outgrow 75% evict every layer
before one of them goes.

How a rule reads: it deletes the records its `filters` match that are unused
for `keepDuration`, either all of them (no size field) or only while the
**whole** cache is over `maxUsedSpace` or the disk under `minFreeSpace`. The
size fields measure the whole cache, not what the filters match: they are no
per-type quota. Percentages are of the filesystem holding
`/var/lib/buildkit`, read once at startup, and come out about 7% low:
buildkitd counts the share in GiB and writes it back in GB (`75%` of
100 GB keeps 70 GB, `15%` frees 14 GB).

A `gcpolicy` list replaces the chart's wholesale. buildkitd ignores
`config.worker.oci.maxUsedSpace`, `reservedSpace` and `minFreeSpace` while a
`gcpolicy` is set, so the chart rejects them; set `gcpolicy: null` to go back
to upstream's policy, which they size.

On an `emptyDir` the filesystem is the **node disk**: percentages would size
the cache from it, and with `persistence.emptyDir.sizeLimit` the kubelet
evicts the pod at the limit before GC would ever run. The chart therefore
requires absolute sizes there, and a `maxUsedSpace` with a size limit; keep it
about 20% below the limit (GC runs between builds, a running build can
overshoot):

```yaml
persistence:
  type: emptyDir
  emptyDir:
    sizeLimit: 60Gi
config:
  worker:
    oci:
      gcpolicy:
        - filters: [type==source.local, type==source.git.checkout]
          keepDuration: 48h
        - maxUsedSpace: 48GB
        - all: true
          maxUsedSpace: 48GB
```

`buildctl du --verbose` (or `/debug/gc` on the debug port) shows what the
cache holds, by type and last use.

### Snapshotter

The chart pins `config.worker.oci.snapshotter: overlayfs`. Upstream's `auto`
tries `fuse-overlayfs` next (not in the image), then falls back to `native`,
a full copy of every layer (slow, and many times the disk), whenever
overlayfs cannot be mounted in the user namespace, with one info log line as
the only sign. Pinned, the failure shows instead:

- a backing filesystem without `d_type` (xfs with `ftype=0`): buildkitd
  exits at startup (`does not support d_type`), the pod crash-loops;
- a kernel that cannot mount overlayfs in a user namespace (before 5.11,
  without a distribution backport): builds fail at their first step.

### Replicas and consistent hashing

Each replica keeps its own cache, so more replicas mean colder caches. The
ClusterIP Service spreads builds randomly. With the StatefulSet, clients can
pin a project to one pod through the headless Service
(`<fullname>-<n>.<fullname>-headless.<namespace>.svc`), for example by
hashing the repository name, to keep its cache warm. That matters most for
cache mounts, which no remote cache carries. A pod that is not Ready leaves
the headless Service (its name stops resolving), so the client can move on
to the next one. Rendezvous hashing ranks the pods per project, so changing
`replicaCount` from N to N+1 moves only 1/(N+1) of the projects, and the
projects of a pod that is down spread over the others:

```sh
N=3  # replicaCount
BUILDKIT_HOST=$(
  for i in $(seq 0 $((N - 1))); do
    echo "$(printf '%s/%s' "$CI_PROJECT_PATH" "$i" | sha256sum | cut -c1-16) $i"
  done | sort -r | while read -r _ i; do
    addr="tcp://buildkit-$i.buildkit-headless.buildkit.svc:1234"
    if buildctl --addr "$addr" --tlscacert ca.crt --tlscert client.crt --tlskey client.key \
      debug workers >/dev/null 2>&1; then echo "$addr"; break; fi
  done
)
export BUILDKIT_HOST="${BUILDKIT_HOST:?no buildkitd pod is reachable}"
```

Use a cryptographic hash: `cksum` (a CRC) is linear, its ranking of the pods
is skewed. A remote cache bridges the cold start of moved projects.

### Remote cache

Remote caches are a client choice, per build: the chart only provides the
credentials buildkitd needs to reach them. Examples:

```sh
# Registry: the daemon uses the client's registry credentials (docker login).
buildctl ... build ... \
  --export-cache type=registry,ref=registry.example.com/team/app:cache,mode=max \
  --import-cache type=registry,ref=registry.example.com/team/app:cache
docker buildx build --builder k8s \
  --cache-to type=registry,ref=registry.example.com/team/app:cache,mode=max \
  --cache-from type=registry,ref=registry.example.com/team/app:cache .

# S3: credentials come from the daemon (AWS SDK default chain).
buildctl ... build ... \
  --export-cache type=s3,region=eu-west-1,bucket=buildkit-cache,name=app,mode=max \
  --import-cache type=s3,region=eu-west-1,bucket=buildkit-cache,name=app

# Azure Blob Storage: credentials come from the daemon (DefaultAzureCredential).
buildctl ... build ... \
  --export-cache type=azblob,account_url=https://acct.blob.core.windows.net,name=app,mode=max \
  --import-cache type=azblob,account_url=https://acct.blob.core.windows.net,name=app

# GitHub Actions cache: the client passes the token.
docker buildx build --builder k8s --cache-to type=gha,mode=max --cache-from type=gha .
```

What the remote caches do not do for you:

- An export replaces the manifest under its `name` (or `ref`) wholesale: the
  last build wins, nothing merges. Name it per project and branch
  (`name=<project>/<branch>`), never the default `buildkit`.
- An import reads one manifest: for a fallback, repeat `--import-cache`
  (branch, then default branch), not `name=a;b` (only exports write several
  names).
- Layers are stored by digest and shared across names, so concurrent exports
  are safe; there is no lock to wait on.
- Nothing is ever deleted. S3: expire `manifests/` with a lifecycle rule, and
  `blobs/` later by more than `touch_refresh` (24h: an export refreshes the
  blobs it reuses that are older), so no live manifest points at an expired
  blob. Leave the bucket unversioned, or expire noncurrent versions: every
  refresh is a copy.
- `ignore-error=true` keeps a failing export from failing the build.
- Cache mounts are never exported: only the local cache keeps them.

Daemon-side credentials, never in `--export-cache` attributes (they would
land in CI logs and build history):

```yaml
# S3 with IRSA (EKS) or EKS Pod Identity: annotate the ServiceAccount.
serviceAccount:
  annotations:
    eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/buildkit-cache
# S3 elsewhere (MinIO, Ceph...): a shared credentials file from a Secret.
extraVolumes:
  - name: aws
    secret:
      secretName: buildkit-s3
extraVolumeMounts:
  - name: aws
    mountPath: /etc/aws
    readOnly: true
extraEnv:
  - name: AWS_SHARED_CREDENTIALS_FILE
    value: /etc/aws/credentials
# Azure workload identity: annotate the ServiceAccount, label the pods.
#   serviceAccount.annotations: {azure.workload.identity/client-id: <id>}
#   podLabels: {azure.workload.identity/use: "true"}
```

A non-AWS S3 endpoint also needs `endpoint_url=...,use_path_style=true` in
the cache attributes. The identity webhooks (IRSA, Azure workload identity)
inject their own projected token: the chart keeps the default ServiceAccount
token unmounted.

## Security

- Rootless: uid/gid 65532, read-only root filesystem, no privileged
  container. All capabilities are dropped except `SETUID` and `SETGID`: the
  setuid `newuidmap` / `newgidmap` need them to write the id maps of the
  user namespace builds run in (checked on kind: without them buildkitd
  never becomes ready). For the same reason `allowPrivilegeEscalation` is
  `true`.
- Seccomp and AppArmor are `Unconfined`: their default profiles block the
  `unshare` / `mount` calls rootless BuildKit makes. Hence PSS `privileged`.
- `--oci-worker-no-process-sandbox` (default): build steps share the PID
  namespace of buildkitd (upstream requirement without a privileged
  container, see
  [rootless.md](https://github.com/moby/buildkit/blob/master/docs/rootless.md)).
  A build step can see and signal buildkitd's processes. It cannot read
  their `/proc/<pid>/environ` or `/proc/<pid>/root` (checked on kind:
  permission denied).
- Build steps share the pod network (`rootlesskit --net host`): they reach
  the debug port on `127.0.0.1`, whatever the NetworkPolicy says. Anyone who
  can build can read `/debug/*`.
- No ServiceAccount token, no Service environment variables.

### User namespace and process sandbox

`hostUsers: false` runs the pod in a user namespace: buildkitd and every
build user map to unprivileged host ids, which limits what an escape out of
the unconfined sandbox gets. On top of it, `securityContext.procMount:
Unmasked` lets buildkitd mount a fresh `/proc` per build step: the chart
then drops `--oci-worker-no-process-sandbox` and each step gets its own PID
namespace.

```yaml
hostUsers: false
securityContext:
  procMount: Unmasked
```

Node requirements, else the pod does not start:

- containerd 2.0+ or CRI-O, runc 1.2+, Linux 6.3+, idmap mounts on the
  filesystems of the volumes.
- kubelet `userNamespaces.idsPerPod` of at least `196608` (and a `kubelet`
  entry in `/etc/subuid` / `/etc/subgid` sized to a multiple of it). The
  image maps build users to ids 100000-165535: with the default 65536 ids
  per pod, buildkitd fails with `newuidmap: write to uid_map failed:
  Operation not permitted`.

### Multi-platform builds

Rootless buildkitd cannot register QEMU emulators: `RUN` steps for another
architecture fail with `exec format error` unless the nodes already have
binfmt_misc handlers (registered with the `F` flag, for example by a
[tonistiigi/binfmt](https://github.com/tonistiigi/binfmt) DaemonSet or the
node image). Cross-compiling Dockerfiles (`FROM --platform=$BUILDPLATFORM`)
need nothing. Alternatively, run one release per architecture and give
`docker buildx` a node per platform.

## Observability

All signals come from the debug listener (`debug.port`, port name `debug`)
and the OpenTelemetry SDK. The debug listener has **no authentication**: the
NetworkPolicy only admits `networkPolicy.debug.from`, and with that list
empty (default) it admits nobody, Prometheus and Alloy included. Add them:

```yaml
networkPolicy:
  debug:
    from:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: monitoring
```

### Prometheus

- `metrics.serviceMonitor` or `metrics.podMonitor` (not both). buildkitd
  exports `buildkit_builds_total{status, error_code}`,
  `buildkit_builds_steps_total{kind}`, `buildkit_build_duration_seconds`,
  `rpc_server_call_duration_seconds`, compaction and Go runtime metrics.
- `buildkit_build_duration_seconds` is an OpenTelemetry exponential
  histogram, exported **only as a Prometheus native histogram**: the
  monitors set `scrapeNativeHistograms: true` and the protobuf scrape
  protocol first (`metrics.*.scrapeNativeHistograms`). Prometheus 3 honours
  them; Prometheus 2.x also needs `--enable-feature=native-histograms`.
- `metrics.prometheusRule` needs a monitor (the rules select its `job`
  label: do not rewrite `job` in `relabelings`): `BuildkitDown` (fewer
  pods up than `replicaCount`, so Pending and deleted pods count too),
  `BuildkitBuildFailureRateHigh` (cancellations excluded),
  `BuildkitBuildDurationHigh`, `BuildkitCacheVolumeFillingUp` (PVC types,
  kubelet volume stats), `BuildkitPodRestarting` (kube-state-metrics).
  `metrics.prometheusRule.disabled` turns single alerts off.
- `metrics.dashboard` ships a Grafana dashboard ConfigMap for the Grafana
  sidecar (`grafana_dashboard: "1"` label): builds, cache hit ratio, gRPC,
  CPU, memory, cache volume, Go heap and metadata databases.

### Traces and OTLP metrics

```yaml
opentelemetry:
  exporter:
    endpoint: http://alloy.monitoring.svc:4317   # one OTLP endpoint for both signals
    protocol: grpc                               # or http/protobuf
    insecure: true
    headersSecret:                               # optional, OTEL_EXPORTER_OTLP_HEADERS format
      name: otlp-headers
  traces:
    enabled: true
  metrics:
    enabled: true
```

Spans carry `k8s.namespace.name`, `k8s.node.name`, `k8s.pod.name` and
`opentelemetry.resourceAttributes`. `buildctl` and `docker buildx` propagate
the client's trace context, so a traced CI job parents the build spans.
The exec probes (`buildctl debug workers`) run with tracing sampled off:
they add no spans (checked on kind).

`opentelemetry.ignoreErrors` (default `true`): a broken exporter setup is
skipped instead of stopping buildkitd. Failed exports still log.

### Profiles

`profiling.annotations.enabled` adds the `profiles.grafana.com/*` pod
annotations that Grafana Alloy (`pyroscope.scrape` with Kubernetes
discovery) reads: CPU, memory and goroutine profiles from the debug port. Block
and mutex profiles are left out: buildkitd never enables them, they stay
empty. By hand:

```sh
kubectl -n buildkit port-forward pod/buildkit-0 6060
go tool pprof http://127.0.0.1:6060/debug/pprof/profile?seconds=30
# Go flight recorder: start it, reproduce, dump the last seconds of execution trace.
curl -X POST http://127.0.0.1:6060/debug/flight/trace/start
curl -o trace.out http://127.0.0.1:6060/debug/flight/trace
curl -X POST http://127.0.0.1:6060/debug/flight/trace/stop
go tool trace trace.out
```

## Resources

Builds run as children of buildkitd, in the same cgroup: they share
`resources.limits.memory`. The defaults (requests `250m` / `512Mi`, a `4Gi`
memory limit, no CPU limit) are a floor for small builds, not a sizing.
`GOMEMLIMIT` is `goMemLimitPercent` (50%) of the limit, low on purpose so the
Go heap leaves room for the builds. No `GOMAXPROCS`: Go 1.25+ reads the
cgroup CPU limit.

Measured on kind (10 CPUs): idle buildkitd uses about 40 MB. A `go build`
of Prometheus v3.5.0 brought the cgroup to a 4.15 GB peak (page cache
included) under the 4Gi limit, without an OOM kill; buildkitd's own heap
stayed near 12 MB. Compilers, not buildkitd, size the limit: raise it with
the build parallelism (CPUs per node, concurrent builds per pod).

`terminationGracePeriodSeconds` (600) bounds how long a pod waits for
running builds on SIGTERM (checked on kind: a build in flight during a pod
deletion completes).

## Image

The default image is `appVersion` pinned by the digest recorded in the
`artifacthub.io/images` annotation of `Chart.yaml` (Renovate updates both
together). Setting `image.tag` drops that digest; add `image.digest` to pin
the tag again (`image.digest` without `image.tag` is an error). Another image
must keep the same contract: rootless with `rootlesskit` as entrypoint, uid
65532, `buildctl` and `nc` in `PATH`, `/run/user/65532` and
`/var/lib/buildkit` writable.

## Compatibility

The values schema is strict: unknown keys fail the install. A breaking change
to values bumps the chart MAJOR version; deprecations are announced one MINOR
version ahead. Requires Kubernetes 1.33 or later.

## Maintainers

| Name | Email | URL |
| ---- | ------ | --- |
| spnngl |  | <https://github.com/spnngl> |

## Source Code

* <https://github.com/spnngl/charts>
* <https://github.com/moby/buildkit>
* <https://github.com/spnngl/images/tree/main/containers/buildkit>

## Requirements

Kubernetes: `>=1.33.0-0`

## Values

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| affinity | object | `{}` | Affinity. Empty: preferred podAntiAffinity on hostname. A non-empty value replaces that default wholesale. |
| config | object | `{"worker":{"oci":{"gcpolicy":[{"filters":["type==source.local","type==source.git.checkout"],"keepDuration":"48h"},{"filters":["type==regular","type==source.local","type==source.git.checkout"],"maxUsedSpace":"75%","minFreeSpace":"15%"},{"maxUsedSpace":"75%","minFreeSpace":"15%"},{"all":true,"maxUsedSpace":"75%","minFreeSpace":"15%"}],"max-parallelism":10,"snapshotter":"overlayfs"}}}` | Free-form `buildkitd.toml` (`worker.oci`, `registry`, `history`, `dns`, `frontend`, ...). Chart-owned keys are rejected: `root` (the state volume mount), `grpc` and `log` (set as flags), `debug` and `trace` (deprecated, see `log.level`). Maps merge with the defaults below, lists (`gcpolicy`) replace them, `null` drops one. Sizes can be strings (`400GB`, `75%`). |
| config.worker.oci.gcpolicy | list | `[{"filters":["type==source.local","type==source.git.checkout"],"keepDuration":"48h"},{"filters":["type==regular","type==source.local","type==source.git.checkout"],"maxUsedSpace":"75%","minFreeSpace":"15%"},{"maxUsedSpace":"75%","minFreeSpace":"15%"},{"all":true,"maxUsedSpace":"75%","minFreeSpace":"15%"}]` | GC rules, in order (see the README). Replace upstream's, which cap the cache at 100 GB and drop cache mounts unused for 48h. Percentages are of the filesystem holding `/var/lib/buildkit`, read at startup and about 7% low (GiB counted as GB): `emptyDir` needs absolute sizes. While set, `config.worker.oci.{maxUsedSpace,reservedSpace,minFreeSpace}` are ignored (rejected). |
| config.worker.oci.max-parallelism | int | `10` | Build steps (exec, file, source) running at once on the pod, all builds together: the others queue. They share the pod's memory limit. |
| config.worker.oci.snapshotter | string | `"overlayfs"` | `overlayfs`, pinned: `auto` silently falls back to `native` (a full copy of every layer; the image has no `fuse-overlayfs`) when overlayfs cannot be mounted in the user namespace. Pinned, a node without `d_type` crash-loops the pod, a kernel without overlayfs in user namespaces fails the builds. |
| debug.port | int | `6060` | Debug listener (`--debugaddr`): `/metrics`, `/debug/pprof/*`, flight recorder (`/debug/flight/trace`), `/debug/gc`, cache and compaction admin endpoints. No authentication: `networkPolicy.debug.from` restricts it. |
| dnsConfig | object | `{"options":[{"name":"ndots","value":"2"}]}` | DNS config, also used by build steps (they share the pod network). |
| dnsConfig.options | list | `[{"name":"ndots","value":"2"}]` | DNS options (fewer search-list lookups for registry FQDNs). |
| extraArgs | list | `[]` | Extra buildkitd flags, appended after the chart's (for example `--allow-insecure-entitlement=network.host`). Flags the chart sets are rejected. |
| extraEnv | list | `[]` | Extra environment variables (`EnvVar` list), rendered after the chart's: `AWS_SHARED_CREDENTIALS_FILE`, Azure `AZURE_CLIENT_SECRET`, other `OTEL_*` (sampler, timeouts, compression). Env names the chart sets are rejected. |
| extraVolumeMounts | list | `[]` | Extra volume mounts for the buildkitd container. |
| extraVolumes | list | `[]` | Extra volumes (registry CA files, an AWS shared credentials file for the S3 cache, ...). |
| fullnameOverride | string | `""` | Override the full resource name (default `<release>-<chart>`). |
| goMemLimitPercent | int | `50` | `GOMEMLIMIT` as a percentage of `resources.limits.memory`. Low on purpose: build steps run in the same cgroup and share the limit. |
| hostUsers | bool | `true` | Run the pod in a user namespace (`false`: uid 65532 and the build users map to unprivileged host uids). Needs node support (containerd 2.0+ or CRI-O, runc 1.2+, kernel 6.3+, idmap mounts on the volume filesystems) and kubelet `userNamespaces.idsPerPod` of at least 196608: the image maps build users to ids 100000-165535, past the default 65536 (`newuidmap: write to uid_map failed`). With `false`, `securityContext.procMount: Unmasked` gives each build step its own PID namespace. |
| image.digest | string | `""` | Image digest, only valid together with `image.tag`. |
| image.pullPolicy | string | `"IfNotPresent"` | Image pull policy. |
| image.repository | string | `"ghcr.io/spnngl/images/buildkit"` | Image repository. The chart relies on its contract (rootless, uid 65532, paths): see the README before swapping it. |
| image.tag | string | `""` | Image tag. Empty: `appVersion` pinned by the digest recorded in `Chart.yaml`. When set, the chart digest is not applied; add `image.digest` to pin it. |
| imagePullSecrets | list | `[]` | Image pull secrets (list of `{name: <secret>}`). |
| livenessProbe | object | `{"failureThreshold":6,"periodSeconds":30,"timeoutSeconds":10}` | Liveness probe timings (`buildctl debug workers`). Lenient: a daemon busy with heavy builds answers slowly, and a restart kills every running build. |
| log.format | string | `"json"` | buildkitd log format (`--log-format`). |
| log.level | string | `"info"` | buildkitd log level (`--log-level`). |
| metrics.dashboard.annotations | object | `{}` | ConfigMap annotations (for example `grafana_folder: CI`). |
| metrics.dashboard.enabled | bool | `false` | Create a ConfigMap holding a Grafana dashboard, picked up by the Grafana sidecar through `labels`. Its uid is fixed (`buildkit`) and it selects namespace, job and pod: enable it in one release per Grafana. |
| metrics.dashboard.labels | object | `{"grafana_dashboard":"1"}` | ConfigMap labels the Grafana sidecar watches. |
| metrics.podMonitor.enabled | bool | `false` | Create a Prometheus Operator PodMonitor (no Service needed). Exclusive with `serviceMonitor`. Allow your Prometheus in `networkPolicy.debug.from`. |
| metrics.podMonitor.interval | string | `"30s"` | Scrape interval (empty: Prometheus default). |
| metrics.podMonitor.labels | object | `{}` | Extra labels. |
| metrics.podMonitor.metricRelabelings | list | `[]` | Metric relabelings. |
| metrics.podMonitor.relabelings | list | `[]` | Relabelings. |
| metrics.podMonitor.scrapeNativeHistograms | bool | `true` | Scrape native histograms and ask for the protobuf format first (see `serviceMonitor.scrapeNativeHistograms`: with `false`, no build duration). |
| metrics.podMonitor.scrapeTimeout | string | `""` | Scrape timeout (empty: Prometheus default). |
| metrics.prometheusRule.buildDurationP95Seconds | int | `1800` | `BuildkitBuildDurationHigh` threshold: p95 duration of successful builds over 30m, in seconds. |
| metrics.prometheusRule.buildFailureRatio | float | `0.2` | `BuildkitBuildFailureRateHigh` threshold: share of failed builds over 30m. |
| metrics.prometheusRule.cacheVolumeFreeRatio | float | `0.1` | `BuildkitCacheVolumeFillingUp` threshold: free share of a cache PVC. The chart's GC policy keeps 15% free: below this, it is not keeping up. |
| metrics.prometheusRule.disabled | list | `[]` | Alerts to leave out (at most four: disable `prometheusRule` instead). `BuildkitCacheVolumeFillingUp` reads kubelet volume stats (PVC types only), `BuildkitPodRestarting` reads kube-state-metrics: without them they never fire. |
| metrics.prometheusRule.enabled | bool | `false` | Create a Prometheus Operator PrometheusRule (alerts `BuildkitDown`, `BuildkitBuildFailureRateHigh`, `BuildkitBuildDurationHigh`, `BuildkitCacheVolumeFillingUp`, `BuildkitPodRestarting`). Needs `serviceMonitor` or `podMonitor`: the rules select the `job` label it sets. |
| metrics.prometheusRule.labels | object | `{}` | Extra labels (for example `release: kube-prometheus-stack`). |
| metrics.service.annotations | object | `{}` | Service annotations. |
| metrics.service.enabled | bool | `false` | Render the metrics Service on the debug port (also rendered when `serviceMonitor.enabled`). |
| metrics.serviceMonitor.enabled | bool | `false` | Create a Prometheus Operator ServiceMonitor. Exclusive with `podMonitor`. Allow your Prometheus in `networkPolicy.debug.from`. |
| metrics.serviceMonitor.interval | string | `"30s"` | Scrape interval (empty: Prometheus default). |
| metrics.serviceMonitor.labels | object | `{}` | Extra labels (for example `release: kube-prometheus-stack`). |
| metrics.serviceMonitor.metricRelabelings | list | `[]` | Metric relabelings. |
| metrics.serviceMonitor.relabelings | list | `[]` | Relabelings. |
| metrics.serviceMonitor.scrapeNativeHistograms | bool | `true` | Scrape native histograms (`buildkit_build_duration_seconds` exists only as one) and ask for the protobuf format first. Prometheus 2.x also needs `--enable-feature=native-histograms`. With `false`, `BuildkitBuildDurationHigh` and the build duration panel stay empty. |
| metrics.serviceMonitor.scrapeTimeout | string | `""` | Scrape timeout (empty: Prometheus default). |
| minReadySeconds | int | `10` | Seconds a new pod must be Ready before the rollout moves on to the next one. |
| nameOverride | string | `""` | Override the chart name used in resource names and labels. |
| networkPolicy.debug.from | list | `[]` | NetworkPolicyPeer list allowed to reach the debug port (metrics, pprof, `/debug/gc`). Empty: none, so add your Prometheus and Alloy here. Build steps reach it on `127.0.0.1` whatever this says. |
| networkPolicy.egress.dns.to | list | `[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"kube-system"}},"podSelector":{"matchLabels":{"k8s-app":"kube-dns"}}}]` | DNS peers (port 53 TCP/UDP). Override for NodeLocal DNSCache or non-standard labels. |
| networkPolicy.egress.enabled | bool | `false` | Restrict egress to DNS and `to`. Builds pull images, sources and caches from anywhere: list every registry, git host and remote cache. |
| networkPolicy.egress.to | list | `[]` | NetworkPolicyPeer list reachable on any port (registries, git hosts, remote caches, the OTLP collector). Empty: DNS only. |
| networkPolicy.enabled | bool | `true` | Create a NetworkPolicy (ingress: gRPC and debug ports). Build steps share the pod network: egress rules apply to them too. |
| networkPolicy.grpc.from | list | `[{"podSelector":{}}]` | NetworkPolicyPeer list allowed to reach the gRPC port. Default: pods of the release namespace. Empty: any source. |
| nodeSelector | object | `{"kubernetes.io/os":"linux"}` | Node selector. |
| opentelemetry.exporter.endpoint | string | `""` | `OTEL_EXPORTER_OTLP_ENDPOINT` (with its `http://` or `https://` scheme), shared by traces and metrics (for example `http://otel-collector.monitoring:4317`). |
| opentelemetry.exporter.headersSecret.key | string | `"headers"` | Key in the Secret. |
| opentelemetry.exporter.headersSecret.name | string | `""` | Secret holding `OTEL_EXPORTER_OTLP_HEADERS` (`key1=value1,key2=value2`, for example an auth token). Read from env: the OTEL SDK reads headers nowhere else. |
| opentelemetry.exporter.insecure | bool | `false` | `OTEL_EXPORTER_OTLP_INSECURE`: no TLS to the collector (gRPC only; for HTTP use an `http://` endpoint). |
| opentelemetry.exporter.protocol | string | `"grpc"` | `OTEL_EXPORTER_OTLP_PROTOCOL`. |
| opentelemetry.ignoreErrors | bool | `true` | `OTEL_IGNORE_ERROR`: a broken exporter setup is skipped instead of stopping buildkitd (failed exports still log). |
| opentelemetry.metrics.enabled | bool | `false` | Export metrics over OTLP, in delta temporality (upstream choice: a Prometheus OTLP receiver needs the collector `deltatocumulative` processor). The Prometheus endpoint stays on. |
| opentelemetry.metrics.intervalSeconds | int | `60` | Export interval in seconds (`OTEL_METRIC_EXPORT_INTERVAL`). |
| opentelemetry.resourceAttributes | object | `{}` | Extra resource attributes (no `,` or `=`: `OTEL_RESOURCE_ATTRIBUTES` syntax), added to `k8s.namespace.name`, `k8s.node.name` and `k8s.pod.name`. |
| opentelemetry.serviceName | string | `""` | `OTEL_SERVICE_NAME`. Empty: `<fullname>`. |
| opentelemetry.traces.enabled | bool | `false` | Export traces over OTLP (builds, solver steps, gRPC; build steps can add spans through the forwarded socket). |
| persistence.emptyDir.sizeLimit | string | `""` | Size limit (`type: emptyDir`). Empty: none. Requires a `maxUsedSpace` below it in `config.worker.oci.gcpolicy`: the kubelet evicts the pod past the limit, before GC would run. |
| persistence.existingClaim.name | string | `""` | Name of an existing PVC (`type: existingClaim`). |
| persistence.existingClaim.subPath | string | `""` | Sub-path inside the claim. |
| persistence.type | string | `"volumeClaimTemplate"` | Where the local cache (`/var/lib/buildkit`) lives; picks the workload. `volumeClaimTemplate`: StatefulSet, one PVC per pod, kept on uninstall. `emptyDir`: Deployment, cache lost with the pod (pair it with a remote cache). `existingClaim`: Deployment with `Recreate`, one replica at most. |
| persistence.volumeClaimTemplate.accessModes | list | `["ReadWriteOnce"]` | Access modes. |
| persistence.volumeClaimTemplate.annotations | object | `{}` | PVC annotations. |
| persistence.volumeClaimTemplate.labels | object | `{}` | PVC labels. |
| persistence.volumeClaimTemplate.size | string | `"50Gi"` | Requested size. The chart's GC policy (`config.worker.oci.gcpolicy`) keeps at most 75% of it used (about 70% in practice: buildkitd counts percentages in GiB and writes them back in GB, see the README). Immutable once installed: resize the PVCs, see the README. |
| persistence.volumeClaimTemplate.storageClassName | string | `""` | StorageClass (empty: cluster default). Block storage, mounted without `nosuid`/`nodev`. |
| podAnnotations | object | `{}` | Pod annotations (for example `reloader.stakater.com/auto: "true"` to restart on certificate renewal). |
| podDisruptionBudget.enabled | bool | `false` | Create a PodDisruptionBudget (`unhealthyPodEvictionPolicy: AlwaysAllow`). An eviction kills the builds running on the pod. |
| podDisruptionBudget.maxUnavailable | int | `1` | Pods that may be evicted at once. |
| podLabels | object | `{}` | Extra pod labels (for example `azure.workload.identity/use: "true"`). |
| podSecurityContext | object | `{"appArmorProfile":{"type":"Unconfined"},"fsGroup":65532,"fsGroupChangePolicy":"OnRootMismatch","runAsGroup":65532,"runAsNonRoot":true,"runAsUser":65532,"seccompProfile":{"type":"Unconfined"}}` | Pod security context. seccomp and AppArmor `Unconfined`: rootless BuildKit creates user and mount namespaces, which the runtime defaults block. The namespace needs PSS `privileged`. |
| priorityClassName | string | `""` | Priority class name. |
| profiling.annotations.enabled | bool | `false` | Add the Grafana Alloy / Pyroscope pod annotations `profiles.grafana.com/{cpu,memory,goroutine}.*` (pprof on the debug port). Block and mutex profiles stay off: buildkitd never samples them. |
| readinessProbe | object | `{"failureThreshold":6,"periodSeconds":10,"timeoutSeconds":10}` | Readiness probe timings (`buildctl debug workers`). Lenient: a busy daemon answers slowly, and a pod out of the headless Service sends its hashed projects to a cold replica. |
| replicaCount | int | `1` | Number of buildkitd pods. Each keeps its own local cache: more replicas mean colder caches unless clients hash on pods or share a remote cache. |
| resources | object | `{"limits":{"memory":"4Gi"},"requests":{"cpu":"250m","memory":"512Mi"}}` | Resources, shared by buildkitd and every build step it runs (same cgroup). A floor, not a sizing: measure your builds, then tune. No CPU limit on purpose. `GOMEMLIMIT` follows the memory limit (`goMemLimitPercent`). |
| revisionHistoryLimit | int | `3` | Old ReplicaSets / controller revisions to keep. |
| securityContext | object | `{"allowPrivilegeEscalation":true,"appArmorProfile":{"type":"Unconfined"},"capabilities":{"add":["SETGID","SETUID"],"drop":["ALL"]},"privileged":false,"readOnlyRootFilesystem":true,"runAsGroup":65532,"runAsNonRoot":true,"runAsUser":65532,"seccompProfile":{"type":"Unconfined"}}` | Container security context. `allowPrivilegeEscalation: true`: the setuid `newuidmap`/`newgidmap` write the user namespace id maps. `procMount: Unmasked` (needs `hostUsers: false`) turns the process sandbox on: each build step gets its own PID namespace. |
| service.port | int | `1234` | gRPC port (container and Service). |
| service.type | string | `"ClusterIP"` | gRPC Service type (random balancing over replicas). |
| serviceAccount.annotations | object | `{}` | ServiceAccount annotations (IRSA `eks.amazonaws.com/role-arn`, Azure `azure.workload.identity/client-id`, ...: remote cache credentials). |
| serviceAccount.create | bool | `true` | Create the ServiceAccount. |
| serviceAccount.name | string | `""` | ServiceAccount name. Empty: `<fullname>` (or `default` when `create` is false). |
| startupProbe | object | `{"failureThreshold":60,"periodSeconds":2,"timeoutSeconds":5}` | Startup probe timings. The check is chart-owned: `buildctl debug workers` on the local socket (kubelet gRPC probes cannot speak TLS). |
| terminationGracePeriodSeconds | int | `600` | Grace period: on SIGTERM buildkitd stops accepting builds and waits for running ones. |
| tls.existingSecret | string | `""` | `mtls` only: Secret with the cert-manager keys `ca.crt`, `tls.crt`, `tls.key`. Empty: `<fullname>`. The chart never creates it; buildkitd reads it at startup only. |
| tls.mode | string | `"mtls"` | `mtls`: clients present a certificate signed by the Secret's `ca.crt`. `insecure`: plain TCP, anyone who reaches the port runs builds on the node. |
| tolerations | list | `[]` | Tolerations. |
| topologySpreadConstraints | list | `[]` | Topology spread constraints. Empty: spread over `topology.kubernetes.io/zone` (`ScheduleAnyway`). A non-empty value replaces that default. |
| verticalPodAutoscaler.controlledResources | list | `["cpu","memory"]` | Resources VPA controls. |
| verticalPodAutoscaler.enabled | bool | `false` | Create a VerticalPodAutoscaler (needs the VPA CRDs, see the `vertical-pod-autoscaler-crds` chart). It scales requests only: `GOMEMLIMIT` is computed from `resources.limits.memory`, which must stay as set (keep `maxAllowed.memory` below it). |
| verticalPodAutoscaler.maxAllowed | object | `{}` | Upper bound of recommendations. |
| verticalPodAutoscaler.minAllowed | object | `{}` | Lower bound of recommendations (for example `{cpu: 250m, memory: 512Mi}`). |
| verticalPodAutoscaler.updateMode | string | `"Off"` | VPA update mode. Any mode but `Off` restarts pods, killing their builds. |
