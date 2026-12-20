# node-local-dns

NodeLocal DNSCache (node-cache) DaemonSet in iptables, link-local or Cilium Local Redirect Policy mode, with a Corefile that resolves the cluster domain out of the box

Runs [NodeLocal DNSCache](https://kubernetes.io/docs/tasks/administer-cluster/nodelocaldns/)
(`node-cache`, CoreDNS plus node setup) as a DaemonSet: every node gets a DNS
cache, so pods skip conntrack and the network hop to cluster DNS for cached
answers. The Corefile is rendered by the chart from typed values; no upstream
manifest or `__PILLAR__` editing is needed.

## Pick a mode

`mode` is required: it follows how Services are implemented in the cluster.

| `mode` | Use with | How pods reach the cache | Kubelet change | Cache down on a node |
|---|---|---|---|---|
| `iptables` | kube-proxy `iptables` or `nftables` | the cache binds the cluster DNS Service IP (`clusterDNSIP`) on a node interface and skips conntrack for it | none | pods resolve through cluster DNS |
| `linkLocal` | kube-proxy `ipvs` (or any) | pods use `localIP` as their nameserver | `clusterDNS: [<localIP>]` | **pods cannot resolve names** |
| `cilium` | Cilium with `kubeProxyReplacement` | a `CiliumLocalRedirectPolicy` redirects the cluster DNS Service to the node's cache | none | pods resolve through cluster DNS |

`iptables` and `linkLocal` run in the host network namespace and add a
`nodelocaldns` dummy interface holding `localIP` (`169.254.20.10` by default)
to every node. `cilium` runs in the pod network, non-root.

The cache forwards the cluster domain and reverse zones to a Service
`<fullname>-upstream` created by the chart, selecting the cluster DNS pods
(`upstreamService.selector`, `k8s-app: kube-dns` by default; CoreDNS
deployments keep that label). It cannot use the cluster DNS Service itself: its
IP is bound by the cache (`iptables`) or redirected back to it (`cilium`).
`upstreamService.trafficDistribution: PreferSameZone` keeps cache misses in the
node's zone when a cluster DNS pod runs there. Other names go to the node's
resolvers (`dnsPolicy: Default`) or `corefile.upstream.servers`.

## Install

Install in the namespace of the cluster DNS pods and Service, normally
`kube-system` (the upstream Service selects pods of its own namespace, the
`cilium` policy matches a Service of its own namespace).

### `iptables`

```sh
helm install node-local-dns oci://ghcr.io/spnngl/charts/node-local-dns --version <version> -n kube-system \
  --set mode=iptables \
  --set clusterDNSIP=$(kubectl -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}')
```

Running pods use the cache at once. A wrong `clusterDNSIP` takes over the
traffic of another Service on every node.

### `linkLocal`

```sh
helm install node-local-dns oci://ghcr.io/spnngl/charts/node-local-dns --version <version> -n kube-system \
  --set mode=linkLocal
```

Wait for every pod to be ready, then set kubelet `clusterDNS` to `localIP`
(`--cluster-dns=169.254.20.10`, or `clusterDNS` in the kubelet configuration)
on every node. Pods get it when they are created: restart them to move them.
From then on a node without a running cache has no DNS: the chart tolerates
every taint and uses `priorityClassName: system-node-critical` for that reason.

### `cilium`

Cilium needs `kubeProxyReplacement: true` and
`localRedirectPolicies.enabled: true` (`CiliumLocalRedirectPolicy` CRD).

```sh
helm install node-local-dns oci://ghcr.io/spnngl/charts/node-local-dns --version <version> -n kube-system \
  --set mode=cilium
```

The policy redirects the Service `cilium.clusterDNSService` (`kube-dns`), whose
ports must be named `dns` (UDP) and `dns-tcp` (TCP), to the node's cache once it
is ready. A node without a ready cache keeps using the Service. Running pods use
the cache at once.

### Pod security

`iptables` and `linkLocal` pods use the host network, run as root with
`NET_ADMIN`, `NET_BIND_SERVICE` and `NET_RAW`, and a writable root filesystem:
the namespace must allow Pod Security Standard `privileged` (`kube-system`
usually does). `cilium` pods run as uid 65532 with no capability, and bind port
53 through the safe sysctl `net.ipv4.ip_unprivileged_port_start`: they meet
`baseline` (not `restricted`, which forbids sysctls).

### kube-linter

The chart fails some [kube-linter](https://github.com/stackrox/kube-linter)
checks by design (host network, root user, a Service selecting pods it does not
deploy). `kubeLinter.annotations: true` adds an
`ignore-check.kube-linter.io/<check>` annotation with its reason to the
DaemonSet and the upstream Service, so `kube-linter` passes on the render. It is
off by default: the annotations would otherwise reach the cluster, where
admission policies can reject them.

## Corefile

The chart renders one server block per zone: the cluster domain
(`clusterDomain`), `in-addr.arpa` and `ip6.arpa` go to cluster DNS
(`corefile.cluster`), each `corefile.stubDomains` entry to its own servers,
everything else to `corefile.upstream`. Each group takes raw lines for its
`cache { }` and `forward { }` blocks:

```yaml
corefile:
  cluster:
    cache: [success 9984 30, denial 9984 5]
    forward: [force_tcp]
  upstream:
    servers: [1.1.1.1, 9.9.9.9]
    cache: [success 9984 300, serve_stale 1h immediate]
    forward: [policy sequential]
  stubDomains:
    - zones: [corp.example]
      servers: [10.0.0.53]
  extraPlugins: [log]
```

`extraPlugins` lines go into every chart block, `extraServerBlocks` is raw
Corefile appended at the end (in host modes its blocks need their own `bind`).
The rendered Corefile is in the ConfigMap; `kubectl logs` of a pod prints the
final one. The `kube-dns` ConfigMap (`stubDomains` / `upstreamNameservers`) is
not read.

A Corefile change reaches running pods in about a minute without restart
(ConfigMap sync, then the CoreDNS `reload` plugin). `restartOnConfigChange:
true` rolls the pods instead.

## Updates and availability

- `RollingUpdate` with `maxSurge: 1`, `maxUnavailable: 0` and
  `minReadySeconds: 10`: on each node the new cache starts and becomes ready
  next to the old one (both bind the same addresses with `SO_REUSEPORT`) before
  the old one stops. Measured on kind with a client querying every 100 ms over
  UDP and TCP: no failed query in `iptables` and `linkLocal` mode; in `cilium`
  mode about one second of failed queries per node when the old pod stops
  (Cilium drops it from the redirect only once its exit is reported).
- `iptables` mode: a stopping pod removes the interface and iptables rules,
  also those of its successor; the successor puts them back at its next sync
  (60 s by default, `extraArgs: [-syncinterval=<n>ns]` for n seconds), while
  pods resolve through cluster DNS.
- `maxSurge: 0` with `maxUnavailable: 1` (or `10%`) also works: each node is
  then without cache for a few seconds (no DNS in `linkLocal` mode).
- No PodDisruptionBudget, HorizontalPodAutoscaler or NetworkPolicy: the pods
  are one per node; host-network pods are not subject to NetworkPolicy, and in
  `cilium` mode which pods may query the cache is the user's NetworkPolicy.

## Uninstall

- `iptables`: pods fall back to cluster DNS as each cache stops and removes its
  interface and rules.
- `cilium`: the policy is deleted first, pods go back to the Service.
- `linkLocal`: revert kubelet `clusterDNS` and recreate the pods first. The
  caches keep the `nodelocaldns` interface and their iptables rules
  (`-skipteardown`, so that a restart never leaves a node without DNS); after
  the uninstall `localIP` refuses queries. Remove them with
  `ip link delete nodelocaldns` and the rules commented `NodeLocal DNS Cache`
  in the `raw` and `filter` tables, or reboot the nodes.

## Image

The default image is `appVersion` pinned by the digest recorded in the
`artifacthub.io/images` annotation of `Chart.yaml` (Renovate updates both
together). Setting `image.tag` drops that digest; add `image.digest` to pin
the tag again (`image.digest` without `image.tag` is an error).

## Resources

Requests `25m` CPU / `32Mi` memory, a `128Mi` memory limit and no CPU limit
(throttling adds DNS latency). The cache holds up to 9984 answers per zone
block by default. With a memory limit set, `GOMEMLIMIT` is 90% of it (integer
quantities only). The default limit is not measured with full caches; in
`linkLocal` mode an OOM kill is a DNS outage on the node: size the limit with
margin.

## Metrics

- The CoreDNS metrics listen on `127.0.0.1:<metrics.port>` (`9253`, a port of
  every node) in host modes. With `metrics.podMonitor.enabled` they listen on
  the node IP instead (`status.hostIP`) so Prometheus can reach them: firewall
  the port if the node is reachable from untrusted networks. On dual-stack
  nodes the node's primary IP family must be the one of `localIP`. In `cilium`
  mode they listen on the pod IP.
- `metrics.prometheusRule` needs the PodMonitor (the rules select the `job`
  label it sets; do not rewrite `job` in `relabelings`):
  `NodeLocalDNSNotReady` (nodes without a ready cache for 15 minutes, from
  kube-state-metrics; critical in `linkLocal` mode, warning otherwise),
  `NodeLocalDNSSetupErrors` (interface or iptables setup failures, warning),
  `NodeLocalDNSServfail` (more than `servfailRatio` SERVFAIL answers for
  15 minutes, warning), `NodeLocalDNSUpstreamUnhealthy` (caches failing
  health checks to an upstream server for 15 minutes, one alert per server,
  warning).

## Logs, traces and profiles

The image has the CoreDNS `log`, `trace` and `pprof` plugins; enable them with
`corefile.extraPlugins`. A plugin with options needs a multi-line item (the
Corefile does not accept `{ }` on one line):

```yaml
extraEnv:
  - name: POD_IP
    valueFrom:
      fieldRef:
        fieldPath: status.podIP
corefile:
  extraPlugins:
    # failed queries only: logging every query is costly at high rates
    - |-
      log . {
        class denial error
      }
    # one query in 100
    - |-
      trace zipkin 10.0.0.9:9411 {
        every 100
      }
    - pprof {$POD_IP}:6053
```

- Logs go to stdout; `errors` is always on.
- `trace` exports to Zipkin or Datadog only, not OTLP: an OpenTelemetry
  Collector takes the spans with its `zipkin` receiver. The pods resolve with
  the node's resolvers (`dnsPolicy: Default`), so the endpoint is an IP or a
  name the nodes resolve, not a `*.svc` name.
- `pprof` alone listens on `localhost:6053`, reachable with
  `kubectl port-forward <pod> 6053` in every mode. A profiler that scrapes the
  pods needs `{$POD_IP}` as above (`[{$POD_IP}]:6053` with IPv6; in host modes the pod IP is the node IP:
  the endpoint is unauthenticated, firewall it like the metrics).

Verified on kind in `iptables` mode with the values above.

## Compatibility

The values schema is strict: unknown keys fail the install. A breaking change
to values bumps the chart MAJOR version; deprecations are announced one MINOR
version ahead. Requires Kubernetes 1.34 or later (`PreferSameZone`). IPv4 or
IPv6: `localIP` and `clusterDNSIP` must be of the same family (one family per
release).

## Maintainers

| Name | Email | URL |
| ---- | ------ | --- |
| spnngl |  | <https://github.com/spnngl> |

## Source Code

* <https://github.com/spnngl/charts>
* <https://github.com/kubernetes-sigs/node-local-dns>

## Requirements

Kubernetes: `>=1.34.0-0`

## Values

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| affinity | object | `{}` | Affinity. |
| cilium.clusterDNSService | string | `"kube-dns"` | `cilium` mode: name of the cluster DNS Service whose traffic the `CiliumLocalRedirectPolicy` sends to the node's cache. It must be in the release namespace, with ports named `dns` (UDP) and `dns-tcp` (TCP). |
| clusterDNSIP | string | `""` | Cluster IP of the cluster DNS Service, required in `iptables` mode (ignored otherwise): `kubectl -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}'`. A wrong IP takes over another Service's traffic or caches nothing. |
| clusterDomain | string | `"cluster.local"` | Cluster domain (kubelet `clusterDomain`). Its queries and reverse lookups go to cluster DNS, the rest to the node's resolvers. |
| corefile.cluster.cache | list | `["success 9984 30","denial 9984 5"]` | Lines inside `cache { }` of the cluster domain, `in-addr.arpa` and `ip6.arpa` blocks. Empty: `cache 30`. |
| corefile.cluster.forward | list | `["force_tcp"]` | Lines inside `forward . <cluster DNS> { }` of those blocks. |
| corefile.extraPlugins | list | `[]` | Lines added to every block the chart renders (for example `log`, `debug`). A plugin with options needs a multi-line item: see the README for logs, traces and profiles. |
| corefile.extraServerBlocks | string | `""` | Raw Corefile appended after the chart blocks. In host modes its blocks need their own `bind` (`localIP`, plus `clusterDNSIP` in `iptables` mode). |
| corefile.stubDomains | list | `[]` | Zones forwarded to other resolvers, one block each: `{zones: [corp.example], servers: [10.0.0.53], cache: [], forward: []}`. `cache` and `forward` as in `upstream`. |
| corefile.upstream.cache | list | `[]` | Lines inside `cache { }` of the `.` block (for example `serve_stale 1h immediate`, `prefetch 10`). Empty: `cache 30`. |
| corefile.upstream.forward | list | `[]` | Lines inside `forward . <servers> { }` of the `.` block (for example `max_concurrent 1000`, `policy sequential`). |
| corefile.upstream.servers | list | `[]` | Resolvers of the `.` block. Empty: the node's (the kubelet `resolvConf`, through `dnsPolicy: Default`). |
| extraArgs | list | `[]` | Extra node-cache arguments (for example `-quiet`). Flags the chart sets or depends on are rejected. `-syncinterval=<n>ns` sets the period (n seconds, default 60) at which node-cache restores its interface and iptables rules: in `iptables` mode it bounds the time a node's pods use cluster DNS after a rollout. |
| extraEnv | list | `[]` | Extra environment variables (list of `EnvVar`). `GOMEMLIMIT` and `HOST_IP` are chart-owned and rejected. |
| extraVolumeMounts | list | `[]` | Extra volume mounts for the node-cache container. |
| extraVolumes | list | `[]` | Extra volumes. |
| fullnameOverride | string | `""` | Override the full resource name (default `<release>-<chart>`). |
| healthPort | int | `8080` | Port of the CoreDNS `health` plugin. In host modes it is a port of `localIP` on every node. |
| image.digest | string | `""` | Image digest, only valid together with `image.tag`. |
| image.pullPolicy | string | `"IfNotPresent"` | Image pull policy. |
| image.repository | string | `"registry.k8s.io/dns/k8s-dns-node-cache"` | Image repository. |
| image.tag | string | `""` | Image tag. Empty: `appVersion` pinned by the digest recorded in `Chart.yaml`. When set, the chart digest is not applied; add `image.digest` to pin it. |
| imagePullSecrets | list | `[]` | Image pull secrets (list of `{name: <secret>}`). |
| kubeLinter.annotations | bool | `false` | Annotate the DaemonSet and the upstream Service with `ignore-check.kube-linter.io/<check>`, one reason per check the chart fails by design (host network, root user, no selected pod). Off: the annotations stay out of the cluster. On: `kube-linter` passes on the render. |
| livenessProbe | object | `{"failureThreshold":3,"httpGet":{"path":"/health"},"periodSeconds":10,"timeoutSeconds":5}` | Liveness probe on the `health` plugin (the process serves; upstream failures never fail it). |
| localIP | string | `"169.254.20.10"` | Link-local address of the cache. Host modes add it to a `nodelocaldns` dummy interface on every node. Same IP family as `clusterDNSIP`. |
| metrics.podMonitor.enabled | bool | `false` | Create a Prometheus Operator PodMonitor. In host modes the metrics then listen on the node IP (`status.hostIP`, which must be of the family of `localIP`) instead of `127.0.0.1`: they are reachable from the node's network, firewall them if the node is public. |
| metrics.podMonitor.interval | string | `""` | Scrape interval (empty: Prometheus default). |
| metrics.podMonitor.labels | object | `{}` | Extra labels (for example `release: kube-prometheus-stack`). |
| metrics.podMonitor.metricRelabelings | list | `[]` | Metric relabelings. |
| metrics.podMonitor.relabelings | list | `[]` | Relabelings. |
| metrics.podMonitor.scrapeTimeout | string | `""` | Scrape timeout (empty: Prometheus default). |
| metrics.port | int | `9253` | Port of the CoreDNS metrics. In host modes it is a port of every node, on `127.0.0.1` unless `podMonitor.enabled`. |
| metrics.prometheusRule.disabled | list | `[]` | Alerts to leave out (at most three: disable `prometheusRule` instead). `NodeLocalDNSNotReady` reads kube-state-metrics: without it, it never fires. |
| metrics.prometheusRule.enabled | bool | `false` | Create a Prometheus Operator PrometheusRule (alerts `NodeLocalDNSNotReady`, `NodeLocalDNSSetupErrors`, `NodeLocalDNSServfail`, `NodeLocalDNSUpstreamUnhealthy`). Needs `podMonitor`: the rules select the `job` label it sets. |
| metrics.prometheusRule.labels | object | `{}` | Extra labels (for example `release: kube-prometheus-stack`). |
| metrics.prometheusRule.servfailRatio | float | `0.05` | `NodeLocalDNSServfail` threshold: share of SERVFAIL answers of a cache (5m rate, caches answering at least 0.1 query/s). Cluster DNS or the node's resolvers fail or are unreachable. |
| minReadySeconds | int | `10` | Seconds a new cache must be Ready before its old pod stops. In host modes the old pod can answer the new pod's probes (shared port): this delay covers the new pod's startup. |
| mode | string | `""` | Required. How pods reach the cache, see the README. `iptables`: the cache binds the cluster DNS Service IP on every node (kube-proxy in `iptables` or `nftables` mode, kubelet unchanged; DNS falls back to cluster DNS while the cache is down). `linkLocal`: the cache binds `localIP` only and kubelet `clusterDNS` must point to it (kube-proxy IPVS; no fallback). `cilium`: a `CiliumLocalRedirectPolicy` sends cluster DNS traffic to the node's cache (Cilium kube-proxy replacement; DNS falls back to cluster DNS while the cache is down). |
| nameOverride | string | `""` | Override the chart name used in resource names and labels. |
| nodeSelector | object | `{"kubernetes.io/os":"linux"}` | Node selector. Merged with the default `kubernetes.io/os: linux`: set that key to `null` to drop it. |
| podAnnotations | object | `{}` | Pod annotations. |
| podLabels | object | `{}` | Extra pod labels. |
| podSecurityContext | object | `{}` | Pod security context. Each key set here replaces the mode's default for that key (`null` removes it); lists and maps are not merged. Defaults: seccomp `RuntimeDefault`; host modes `runAsUser: 0`; `cilium` uid/gid 65532, `runAsNonRoot` and `sysctls` `net.ipv4.ip_unprivileged_port_start=0` (keep it when setting `sysctls`: it lets the cache bind port 53). |
| priorityClassName | string | `"system-node-critical"` | Priority class name. `system-node-critical`, as upstream: the cache must not be evicted before the workloads using it. |
| readinessProbe | object | `{"failureThreshold":3,"httpGet":{"path":"/health"},"periodSeconds":10}` | Readiness probe on the `health` plugin. It gates the rollout and, in `cilium` mode, the redirect. |
| resources | object | `{"limits":{"memory":"128Mi"},"requests":{"cpu":"25m","memory":"32Mi"}}` | Resources. No CPU limit on purpose (DNS latency). With a memory limit, `GOMEMLIMIT` is set to 90% of it (the limit must then be an integer quantity: plain, `Ki`, `Mi`, `Gi`, `Ti`, `k`, `M`, `G` or `T`). In `linkLocal` mode an OOM kill is a DNS outage on the node. Like the other maps, `limits` and `requests` merge with these defaults: set a key to `null` to drop it. |
| restartOnConfigChange | bool | `false` | Roll the pods when the Corefile changes. False: node-cache reads the new Corefile within about a minute (ConfigMap sync, then the CoreDNS `reload` plugin), without restart nor DNS gap. |
| revisionHistoryLimit | int | `3` | Old ControllerRevisions to keep. |
| securityContext | object | `{}` | Container security context. Each key set here replaces the mode's default for that key (`null` removes it); lists and maps are not merged (`capabilities` replaces both `drop` and `add`). Defaults: `allowPrivilegeEscalation: false`, `privileged: false`, `capabilities.drop: [ALL]`. Host modes: `capabilities.add` `NET_ADMIN` (interface, iptables), `NET_BIND_SERVICE` (port 53), `NET_RAW` (iptables-legacy), and `readOnlyRootFilesystem: false` (the image's iptables-wrapper relinks binaries). `cilium`: no capability, `readOnlyRootFilesystem: true`. |
| startupProbe | object | `{"failureThreshold":30,"httpGet":{"path":"/health"},"periodSeconds":1}` | Startup probe on the `health` plugin. The chart sets `httpGet.port` to `healthPort` and, in host modes, `httpGet.host` to `localIP` unless given. |
| terminationGracePeriodSeconds | int | `30` | Termination grace period. On SIGTERM CoreDNS stops its servers, then node-cache removes its interface and iptables rules (`iptables` mode only), which is instant. |
| tolerations | list | `[{"operator":"Exists"}]` | Tolerations. Every taint by default, as upstream: in `linkLocal` mode a node without its cache has no DNS. |
| updateStrategy.rollingUpdate.maxSurge | int | `1` | Nodes where a new cache starts before the old one stops. Both serve the same addresses meanwhile (`SO_REUSEPORT`), so the node keeps its cache. Not both 0. |
| updateStrategy.rollingUpdate.maxUnavailable | int | `0` | Nodes whose cache stops before the new one starts (the node then has no cache: no DNS in `linkLocal` mode, cluster DNS otherwise). |
| updateStrategy.type | string | `"RollingUpdate"` | DaemonSet update strategy. |
| upstreamService.selector | object | `{"k8s-app":"kube-dns"}` | Labels of the cluster DNS pods. The chart creates a Service `<fullname>-upstream` selecting them: the cache forwards cluster queries to it, since the cluster DNS Service IP is taken by the cache (`iptables`) or redirected back to it (`cilium`). |
| upstreamService.trafficDistribution | string | `"PreferSameZone"` | `trafficDistribution` of the upstream Service. `PreferSameZone` keeps cache misses on cluster DNS pods of the node's zone when some are ready. Empty: omitted. |
