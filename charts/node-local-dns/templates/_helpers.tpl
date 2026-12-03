{{/*
Chart name, truncated to the 63 characters Kubernetes names allow.
*/}}
{{- define "node-local-dns.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Fully qualified resource name. Truncated to 54 characters: the upstream
Service appends "-upstream" and must stay within 63.
*/}}
{{- define "node-local-dns.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 54 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 54 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 54 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Name of the Service the cache forwards cluster queries to.
*/}}
{{- define "node-local-dns.upstreamServiceName" -}}
{{- printf "%s-upstream" (include "node-local-dns.fullname" .) }}
{{- end }}

{{/*
Chart label value.
*/}}
{{- define "node-local-dns.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Selector labels. Immutable once released: never add a key.
*/}}
{{- define "node-local-dns.selectorLabels" -}}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/name: {{ include "node-local-dns.name" . }}
{{- end }}

{{/*
Common labels (keys sorted).
*/}}
{{- define "node-local-dns.labels" -}}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/name: {{ include "node-local-dns.name" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
helm.sh/chart: {{ include "node-local-dns.chart" . }}
{{- end }}

{{/*
Image reference. Tag empty: appVersion, pinned by the digest recorded in the
artifacthub.io/images annotation of Chart.yaml (only when image.repository is
the one the annotation names). Tag set: that tag, plus image.digest if given;
the chart digest never applies to a user-chosen tag.
*/}}
{{- define "node-local-dns.image" -}}
{{- $repo := .Values.image.repository }}
{{- if .Values.image.tag }}
{{- if .Values.image.digest }}
{{- printf "%s:%s@%s" $repo .Values.image.tag .Values.image.digest }}
{{- else }}
{{- printf "%s:%s" $repo .Values.image.tag }}
{{- end }}
{{- else }}
{{- $images := fromYamlArray (index .Chart.Annotations "artifacthub.io/images" | default "") }}
{{- if not $images }}
{{- fail "Chart.yaml: annotation artifacthub.io/images is missing, it holds the pinned image digest" }}
{{- end }}
{{- $ref := splitList "@" (first $images).image }}
{{- if and (eq (len $ref) 2) (hasPrefix (printf "%s:" $repo) (first $ref)) }}
{{- printf "%s:%s@%s" $repo .Chart.AppVersion (last $ref) }}
{{- else }}
{{- printf "%s:%s" $repo .Chart.AppVersion }}
{{- end }}
{{- end }}
{{- end }}

{{/*
True (non-empty) in the modes where the cache runs in the host network
namespace and owns an interface on the node.
*/}}
{{- define "node-local-dns.hostMode" -}}
{{- if has .Values.mode (list "iptables" "linkLocal") }}true{{ end }}
{{- end }}

{{/*
Address `.` as the host part of host:port (IPv6 in brackets).
*/}}
{{- define "node-local-dns.hostPort" -}}
{{- if contains ":" .host }}{{ printf "[%s]:%v" .host .port }}{{ else }}{{ printf "%s:%v" .host .port }}{{ end }}
{{- end }}

{{/*
Listen address of the CoreDNS metrics. Host modes: loopback, or the node IP
when a PodMonitor scrapes it (Kubernetes expands $(HOST_IP) in args). cilium:
every address of the pod.
*/}}
{{- define "node-local-dns.metricsAddress" -}}
{{- if not (include "node-local-dns.hostMode" .) }}
{{- printf ":%v" .Values.metrics.port }}
{{- else if .Values.metrics.podMonitor.enabled }}
{{- /* status.hostIP has the cluster's IP family, the same as localIP. */}}
{{- printf (ternary "[$(HOST_IP)]:%v" "$(HOST_IP):%v" (contains ":" .Values.localIP)) .Values.metrics.port }}
{{- else }}
{{- printf "127.0.0.1:%v" .Values.metrics.port }}
{{- end }}
{{- end }}

{{/*
node-cache arguments. Each mode owns its flags; the schema rejects them in
extraArgs.
*/}}
{{- define "node-local-dns.args" -}}
{{- $localIPs := list .Values.localIP }}
{{- if eq .Values.mode "iptables" }}
{{- $localIPs = append $localIPs .Values.clusterDNSIP }}
{{- end }}
{{- $args := list
  "-conf=/run/node-cache/Corefile"
  (printf "-health-port=%v" .Values.healthPort)
  (printf "-localip=%s" (join "," $localIPs))
  "-metrics-listen-address=127.0.0.1:9353"
  (printf "-prometheus-listen-address=%s" (include "node-local-dns.metricsAddress" .))
  (printf "-upstreamsvc=%s" (include "node-local-dns.upstreamServiceName" .)) }}
{{- if eq .Values.mode "linkLocal" }}
{{- /* No fallback exists: keep the interface when the pod stops (rollout,
uninstall) so a surging pod keeps serving. In iptables mode the old pod's
teardown removes what the surging pod shares; pods use cluster DNS until its
next sync (-syncinterval) restores it. */}}
{{- $args = append $args "-skipteardown=true" }}
{{- else if eq .Values.mode "cilium" }}
{{- $args = concat $args (list "-setupinterface=false" "-setupiptables=false") }}
{{- end }}
{{- toYaml (concat $args .Values.extraArgs) }}
{{- end }}

{{/*
One Corefile server block. `.zones`: list of zones; `.root`: chart context;
`.cache` / `.forward`: option lines; `.to`: forward targets; `.health`: add
the health plugin.
*/}}
{{- define "node-local-dns.serverBlock" -}}
{{- $v := .root.Values }}
{{- $zones := list }}
{{- range .zones }}
{{- $zones = append $zones (printf "%s:53" .) }}
{{- end }}
{{ join " " $zones }} {
    errors
{{- if .cache }}
    cache {
{{- range .cache }}
        {{ . }}
{{- end }}
    }
{{- else }}
    cache 30
{{- end }}
    reload
    loop
{{- if eq $v.mode "iptables" }}
    bind {{ $v.localIP }} {{ $v.clusterDNSIP }}
{{- else if eq $v.mode "linkLocal" }}
    bind {{ $v.localIP }}
{{- end }}
{{- if .forward }}
    forward . {{ .to }} {
{{- range .forward }}
        {{ . }}
{{- end }}
    }
{{- else }}
    forward . {{ .to }}
{{- end }}
    prometheus __PROMETHEUS__ENDPOINT__
{{- if .health }}
    health {{ include "node-local-dns.hostPort" (dict "host" (ternary $v.localIP "" (eq $v.mode "cilium" | not)) "port" $v.healthPort) }}
{{- end }}
{{- range $v.corefile.extraPlugins }}
    {{ . }}
{{- end }}
}
{{- end }}

{{/*
Corefile template read by node-cache (Corefile.base). node-cache substitutes
__PILLAR__CLUSTER__DNS__ (IP of the upstream Service),
__PILLAR__UPSTREAM__SERVERS__ (/etc/resolv.conf: the node's, dnsPolicy
Default) and __PROMETHEUS__ENDPOINT__ (-prometheus-listen-address).
*/}}
{{- define "node-local-dns.corefile" -}}
{{- $c := .Values.corefile }}
{{- $cluster := dict "root" . "cache" $c.cluster.cache "forward" $c.cluster.forward "to" "__PILLAR__CLUSTER__DNS__" }}
{{- include "node-local-dns.serverBlock" (merge (dict "zones" (list .Values.clusterDomain) "health" true) $cluster) }}
{{- include "node-local-dns.serverBlock" (merge (dict "zones" (list "in-addr.arpa")) $cluster) }}
{{- include "node-local-dns.serverBlock" (merge (dict "zones" (list "ip6.arpa")) $cluster) }}
{{- range $c.stubDomains }}
{{- include "node-local-dns.serverBlock" (dict "root" $ "zones" .zones "cache" .cache "forward" .forward "to" (join " " .servers)) }}
{{- end }}
{{- include "node-local-dns.serverBlock" (dict "root" . "zones" (list ".") "cache" $c.upstream.cache "forward" $c.upstream.forward "to" (default (list "__PILLAR__UPSTREAM__SERVERS__") $c.upstream.servers | join " ")) }}
{{- with $c.extraServerBlocks }}
{{ . | trim }}
{{- end }}
{{- end }}

{{/*
Override of the dict `.defaults` by `.values`, top-level key by key: a value
replaces the default (false included, unlike merge), null removes it.
*/}}
{{- define "node-local-dns.override" -}}
{{- $d := deepCopy .defaults }}
{{- range $k, $v := .values }}
{{- if kindIs "invalid" $v }}
{{- $_ := unset $d $k }}
{{- else }}
{{- $_ := set $d $k $v }}
{{- end }}
{{- end }}
{{- toYaml $d }}
{{- end }}

{{/*
Pod security context: the mode's defaults, overridden by
.Values.podSecurityContext. Host modes run as root: Kubernetes has no ambient
capabilities, only root holds the added ones. cilium binds port 53 unprivileged
through a namespaced sysctl.
*/}}
{{- define "node-local-dns.podSecurityContext" -}}
{{- $d := dict "seccompProfile" (dict "type" "RuntimeDefault") }}
{{- if include "node-local-dns.hostMode" . }}
{{- $_ := set $d "runAsUser" 0 }}
{{- else }}
{{- $_ := set $d "runAsGroup" 65532 }}
{{- $_ := set $d "runAsNonRoot" true }}
{{- $_ := set $d "runAsUser" 65532 }}
{{- $_ := set $d "sysctls" (list (dict "name" "net.ipv4.ip_unprivileged_port_start" "value" "0")) }}
{{- end }}
{{- include "node-local-dns.override" (dict "defaults" $d "values" .Values.podSecurityContext) }}
{{- end }}

{{/*
Container security context: the mode's defaults, overridden by
.Values.securityContext. Host modes: NET_ADMIN (interface, iptables),
NET_BIND_SERVICE (port 53), NET_RAW (iptables-legacy opens a raw socket), and
a writable root filesystem: the image's iptables-wrapper replaces the
/usr/sbin/iptables* links on first use, and every iptables call fails if it
cannot.
*/}}
{{- define "node-local-dns.securityContext" -}}
{{- $caps := dict "drop" (list "ALL") }}
{{- if include "node-local-dns.hostMode" . }}
{{- $_ := set $caps "add" (list "NET_ADMIN" "NET_BIND_SERVICE" "NET_RAW") }}
{{- end }}
{{- $d := dict "allowPrivilegeEscalation" false "capabilities" $caps "privileged" false "readOnlyRootFilesystem" (not (include "node-local-dns.hostMode" .)) }}
{{- include "node-local-dns.override" (dict "defaults" $d "values" .Values.securityContext) }}
{{- end }}

{{/*
Probe from `.probe`; `.root` is the chart context. The health plugin listens
on localIP in host modes (kubelet reaches it from the host network).
*/}}
{{- define "node-local-dns.probe" -}}
{{- $probe := deepCopy .probe }}
{{- with $probe.httpGet }}
{{- $_ := set . "port" $.root.Values.healthPort }}
{{- if and (include "node-local-dns.hostMode" $.root) (not (hasKey . "host")) }}
{{- $_ := set . "host" $.root.Values.localIP }}
{{- end }}
{{- end }}
{{- toYaml $probe }}
{{- end }}

{{/*
Go memory limit: 90% of the container memory limit, in bytes. The Go runtime
only sees its own heap: it needs room under the limit for the rest (stacks,
buffers). Integer quantities only (plain, Ki, Mi, Gi, Ti, k, M, G, T).
*/}}
{{- define "node-local-dns.goMemLimit" -}}
{{- $q := ternary . (printf "%d" (int64 .)) (kindIs "string" .) }}
{{- $num := regexFind "^[0-9]+" $q }}
{{- $unit := trimPrefix $num $q }}
{{- $units := dict "" 1 "k" 1000 "M" 1000000 "G" 1000000000 "T" 1000000000000 "Ki" 1024 "Mi" 1048576 "Gi" 1073741824 "Ti" 1099511627776 }}
{{- if or (not $num) (not (hasKey $units $unit)) }}
{{- fail (printf "resources.limits.memory %q: use an integer quantity (plain, Ki, Mi, Gi, Ti, k, M, G, T) so the chart can derive GOMEMLIMIT" $q) }}
{{- end }}
{{- printf "%dB" (div (mul (mul (int64 $num) (int64 (get $units $unit))) 90) 100) }}
{{- end }}

{{/*
Settings the schema cannot express. Included by configmap.yaml, which is
always rendered.
*/}}
{{- define "node-local-dns.validate" -}}
{{- if and .Values.image.digest (not .Values.image.tag) }}
{{- fail "image.digest requires image.tag: without a tag the chart pins appVersion by the digest recorded in Chart.yaml" }}
{{- end }}
{{- $ports := list 53 9353 (int .Values.healthPort) (int .Values.metrics.port) }}
{{- if ne (len $ports) (len (uniq $ports)) }}
{{- fail (printf "healthPort %v and metrics.port %v must differ from each other, from 53 (DNS) and 9353 (node-cache metrics): every listener uses SO_REUSEPORT, so a shared port splits its requests between two servers" .Values.healthPort .Values.metrics.port) }}
{{- end }}
{{- if and (eq .Values.mode "iptables") (ne (contains ":" .Values.localIP) (contains ":" .Values.clusterDNSIP)) }}
{{- fail (printf "localIP %s and clusterDNSIP %s must be of the same IP family: node-cache binds both" .Values.localIP .Values.clusterDNSIP) }}
{{- end }}
{{- $ru := .Values.updateStrategy.rollingUpdate }}
{{- if and (eq .Values.updateStrategy.type "RollingUpdate") (has (toString $ru.maxSurge) (list "0" "0%")) (has (toString $ru.maxUnavailable) (list "0" "0%")) }}
{{- fail "updateStrategy.rollingUpdate: maxSurge and maxUnavailable must not both be 0, no node would ever be updated" }}
{{- end }}
{{- end }}
