{{/*
Chart name, truncated to the 63 characters Kubernetes names allow.
*/}}
{{- define "buildkit.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Fully qualified resource name.
*/}}
{{- define "buildkit.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Chart label value.
*/}}
{{- define "buildkit.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Selector labels. Immutable once released: never add a key.
*/}}
{{- define "buildkit.selectorLabels" -}}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/name: {{ include "buildkit.name" . }}
{{- end }}

{{/*
Common labels (keys sorted).
*/}}
{{- define "buildkit.labels" -}}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/name: {{ include "buildkit.name" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
helm.sh/chart: {{ include "buildkit.chart" . }}
{{- end }}

{{/*
ServiceAccount name.
*/}}
{{- define "buildkit.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "buildkit.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Image reference. Tag empty: appVersion, pinned by the digest recorded in the
artifacthub.io/images annotation of Chart.yaml (only when image.repository is
the one the annotation names). Tag set: that tag, plus image.digest if given;
the chart digest never applies to a user-chosen tag.
*/}}
{{- define "buildkit.image" -}}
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
Workload kind: a StatefulSet owns one PVC per pod, the other persistence
types share a Deployment.
*/}}
{{- define "buildkit.kind" -}}
{{- ternary "StatefulSet" "Deployment" (eq .Values.persistence.type "volumeClaimTemplate") }}
{{- end }}

{{/*
Name of the TLS Secret (mtls).
*/}}
{{- define "buildkit.tlsSecretName" -}}
{{- default (include "buildkit.fullname" .) .Values.tls.existingSecret }}
{{- end }}

{{/*
Local socket buildkitd listens on next to TCP; the probes talk to it.
*/}}
{{- define "buildkit.socket" -}}
unix:///run/user/65532/buildkit/buildkitd.sock
{{- end }}

{{/*
buildkitd.toml. The chart passes its own settings as flags, so the file is
the user's config, whole numbers turned back into integers: Helm reads every
number as a float, `toToml` writes `100.0` and buildkitd rejects a float for
its integer keys (`history.maxEntries`, `maxUsedSpace`, ...).
*/}}
{{- define "buildkit.config" -}}
{{- $config := deepCopy .Values.config }}
{{- include "buildkit.intify" $config }}
{{- toToml $config }}
{{- end }}

{{/*
In place: replaces the whole floats of a map (nested maps and lists
included) with int64.
*/}}
{{- define "buildkit.intify" -}}
{{- range $k, $v := . }}
{{- if kindIs "map" $v }}
{{- include "buildkit.intify" $v }}
{{- else if kindIs "slice" $v }}
{{- $items := list }}
{{- range $v }}
{{- if kindIs "map" . }}
{{- include "buildkit.intify" . }}
{{- end }}
{{- $items = append $items (ternary (int64 .) . (and (kindIs "float64" .) (eq (float64 (int64 .)) .))) }}
{{- end }}
{{- $_ := set $ $k $items }}
{{- else if and (kindIs "float64" $v) (eq (float64 (int64 $v)) $v) }}
{{- $_ := set $ $k (int64 $v) }}
{{- end }}
{{- end }}
{{- end }}

{{/*
GOMEMLIMIT: goMemLimitPercent of the container memory limit, in bytes.
Integer quantities only (plain, Ki, Mi, Gi, Ti, k, M, G, T). Empty when no
memory limit is set.
*/}}
{{- define "buildkit.goMemLimit" -}}
{{- with dig "limits" "memory" "" .Values.resources }}
{{- $q := ternary . (printf "%d" (int64 .)) (kindIs "string" .) }}
{{- $num := regexFind "^[0-9]+" $q }}
{{- $unit := trimPrefix $num $q }}
{{- $units := dict "" 1 "k" 1000 "M" 1000000 "G" 1000000000 "T" 1000000000000 "Ki" 1024 "Mi" 1048576 "Gi" 1073741824 "Ti" 1099511627776 }}
{{- if or (not $num) (not (hasKey $units $unit)) }}
{{- fail (printf "resources.limits.memory %q: use an integer quantity (plain, Ki, Mi, Gi, Ti, k, M, G, T) so the chart can derive GOMEMLIMIT" $q) }}
{{- end }}
{{- printf "%dB" (div (mul (mul (int64 $num) (int64 (get $units $unit))) (int64 $.Values.goMemLimitPercent)) 100) }}
{{- end }}
{{- end }}

{{/*
Container env: GOMEMLIMIT, then OpenTelemetry (only when a signal is on), then
extraEnv. The K8S_* variables come first: OTEL_RESOURCE_ATTRIBUTES expands them.
*/}}
{{- define "buildkit.env" -}}
{{- $env := list }}
{{- with include "buildkit.goMemLimit" . }}
{{- $env = append $env (dict "name" "GOMEMLIMIT" "value" .) }}
{{- end }}
{{- $otel := .Values.opentelemetry }}
{{- if or $otel.traces.enabled $otel.metrics.enabled }}
{{- $env = append $env (dict "name" "K8S_NAMESPACE" "valueFrom" (dict "fieldRef" (dict "fieldPath" "metadata.namespace"))) }}
{{- $env = append $env (dict "name" "K8S_NODE_NAME" "valueFrom" (dict "fieldRef" (dict "fieldPath" "spec.nodeName"))) }}
{{- $env = append $env (dict "name" "K8S_POD_NAME" "valueFrom" (dict "fieldRef" (dict "fieldPath" "metadata.name"))) }}
{{- $attrs := list "k8s.namespace.name=$(K8S_NAMESPACE)" "k8s.node.name=$(K8S_NODE_NAME)" "k8s.pod.name=$(K8S_POD_NAME)" }}
{{- range $k, $v := $otel.resourceAttributes }}
{{- $attrs = append $attrs (printf "%s=%s" $k $v) }}
{{- end }}
{{- $env = append $env (dict "name" "OTEL_SERVICE_NAME" "value" (default (include "buildkit.fullname" .) $otel.serviceName)) }}
{{- $env = append $env (dict "name" "OTEL_RESOURCE_ATTRIBUTES" "value" (join "," $attrs)) }}
{{- $env = append $env (dict "name" "OTEL_IGNORE_ERROR" "value" (toString $otel.ignoreErrors)) }}
{{- $env = append $env (dict "name" "OTEL_EXPORTER_OTLP_ENDPOINT" "value" $otel.exporter.endpoint) }}
{{- $env = append $env (dict "name" "OTEL_EXPORTER_OTLP_PROTOCOL" "value" $otel.exporter.protocol) }}
{{- $env = append $env (dict "name" "OTEL_EXPORTER_OTLP_INSECURE" "value" (toString $otel.exporter.insecure)) }}
{{- with $otel.exporter.headersSecret.name }}
{{- $env = append $env (dict "name" "OTEL_EXPORTER_OTLP_HEADERS" "valueFrom" (dict "secretKeyRef" (dict "key" $otel.exporter.headersSecret.key "name" .))) }}
{{- end }}
{{- $env = append $env (dict "name" "OTEL_TRACES_EXPORTER" "value" (ternary "otlp" "none" $otel.traces.enabled)) }}
{{- $env = append $env (dict "name" "OTEL_METRICS_EXPORTER" "value" (ternary "otlp" "none" $otel.metrics.enabled)) }}
{{- if $otel.metrics.enabled }}
{{- $env = append $env (dict "name" "OTEL_METRIC_EXPORT_INTERVAL" "value" (toString (mul (int $otel.metrics.intervalSeconds) 1000))) }}
{{- end }}
{{- end }}
{{- $env = concat $env .Values.extraEnv }}
{{- with $env }}
{{- toYaml . }}
{{- end }}
{{- end }}

{{/*
True (non-empty) when the container reads a Secret or ConfigMap through env
(OTLP headers, extraEnv): kube-linter flags it, the chart documents it.
*/}}
{{- define "buildkit.envRefs" -}}
{{- if .Values.opentelemetry.exporter.headersSecret.name }}true{{ end }}
{{- range .Values.extraEnv }}
{{- if or (dig "valueFrom" "secretKeyRef" "" .) (dig "valueFrom" "configMapKeyRef" "" .) }}true{{ end }}
{{- end }}
{{- end }}

{{/*
buildkitd flags. rootlesskit (the image entrypoint) passes them on.
The process sandbox (a PID namespace per build step) needs to mount a fresh
/proc, which the masked /proc of a container forbids: only
`procMount: Unmasked` allows it.
*/}}
{{- define "buildkit.args" -}}
{{- $args := list "--addr" (include "buildkit.socket" .) "--addr" (printf "tcp://0.0.0.0:%d" (int .Values.service.port)) }}
{{- if eq .Values.tls.mode "mtls" }}
{{- $args = concat $args (list "--tlscacert" "/etc/buildkit/tls/ca.crt" "--tlscert" "/etc/buildkit/tls/tls.crt" "--tlskey" "/etc/buildkit/tls/tls.key") }}
{{- end }}
{{- $args = concat $args (list "--root" "/var/lib/buildkit" "--config" "/etc/buildkit/config/buildkitd.toml" "--debugaddr" (printf "0.0.0.0:%d" (int .Values.debug.port)) "--log-format" .Values.log.format "--log-level" .Values.log.level) }}
{{- if ne (.Values.securityContext.procMount | default "Default") "Unmasked" }}
{{- $args = append $args "--oci-worker-no-process-sandbox" }}
{{- end }}
{{- toYaml (concat $args .Values.extraArgs) }}
{{- end }}

{{/*
Pod annotations: config checksum, Pyroscope / Alloy profiling, then the
user's (which win).
*/}}
{{- define "buildkit.podAnnotations" -}}
{{- $a := dict "checksum/config" (include "buildkit.config" . | sha256sum) }}
{{- if .Values.profiling.annotations.enabled }}
{{- range list "cpu" "goroutine" "memory" }}
{{- $_ := set $a (printf "profiles.grafana.com/%s.port_name" .) "debug" }}
{{- $_ := set $a (printf "profiles.grafana.com/%s.scrape" .) "true" }}
{{- end }}
{{- end }}
{{- toYaml (merge (deepCopy .Values.podAnnotations) $a) }}
{{- end }}

{{/*
Affinity: the chart default (preferred spread over hosts) unless overridden.
*/}}
{{- define "buildkit.affinity" -}}
{{- if .Values.affinity }}
{{- toYaml .Values.affinity }}
{{- else }}
{{- $term := dict "labelSelector" (dict "matchLabels" (include "buildkit.selectorLabels" . | fromYaml)) "topologyKey" "kubernetes.io/hostname" }}
{{- toYaml (dict "podAntiAffinity" (dict "preferredDuringSchedulingIgnoredDuringExecution" (list (dict "podAffinityTerm" $term "weight" 100)))) }}
{{- end }}
{{- end }}

{{/*
Topology spread constraints: the chart default (preferred spread over zones)
unless overridden. pod-template-hash exists on Deployment pods only.
*/}}
{{- define "buildkit.topologySpreadConstraints" -}}
{{- if .Values.topologySpreadConstraints }}
{{- toYaml .Values.topologySpreadConstraints }}
{{- else }}
{{- $c := dict "labelSelector" (dict "matchLabels" (include "buildkit.selectorLabels" . | fromYaml)) "maxSkew" 1 "topologyKey" "topology.kubernetes.io/zone" "whenUnsatisfiable" "ScheduleAnyway" }}
{{- if eq (include "buildkit.kind" .) "Deployment" }}
{{- $_ := set $c "matchLabelKeys" (list "pod-template-hash") }}
{{- end }}
{{- toYaml (list $c) }}
{{- end }}
{{- end }}

{{/*
Probe: the timings from values around a chart-owned check, `buildctl debug
workers` on the local socket (kubelet gRPC probes cannot speak TLS).
buildctl inherits the container's OTEL_* env: `none` keeps each probe from
exporting a client trace of its own.
*/}}
{{- define "buildkit.probe" -}}
{{- $cmd := list "env" "OTEL_TRACES_EXPORTER=none" "OTEL_TRACES_SAMPLER=always_off" "OTEL_METRICS_EXPORTER=none" "buildctl" "--addr" (include "buildkit.socket" .root) "debug" "workers" }}
{{- $exec := dict "exec" (dict "command" $cmd) }}
{{- toYaml (merge $exec (deepCopy .probe)) }}
{{- end }}

{{/*
True (non-empty) when the metrics Service is rendered.
*/}}
{{- define "buildkit.metricsService" -}}
{{- if or .Values.metrics.service.enabled .Values.metrics.serviceMonitor.enabled }}true{{ end }}
{{- end }}

{{/*
Settings the schema cannot express. Included by configmap.yaml, which is
always rendered.
*/}}
{{- define "buildkit.validate" -}}
{{- if and .Values.image.digest (not .Values.image.tag) }}
{{- fail "image.digest requires image.tag: without a tag the chart pins appVersion by the digest recorded in Chart.yaml" }}
{{- end }}
{{- if gt (len (include "buildkit.fullname" .)) 52 }}
{{- fail "the full name (release name, nameOverride or fullnameOverride) must be at most 52 characters: the StatefulSet controller-revision-hash label and the <name>-headless Service must fit in 63" }}
{{- end }}
{{- if eq (int .Values.debug.port) (int .Values.service.port) }}
{{- fail "debug.port and service.port must differ" }}
{{- end }}
{{- $p := .Values.persistence }}
{{- $oci := dig "worker" "oci" dict .Values.config }}
{{- $policy := $oci.gcpolicy | default list }}
{{- /* buildkitd reads the worker-level sizes only to build its default policy (cmd/buildkitd/main.go, getGCPolicy). */}}
{{- $sized := $oci.maxUsedSpace }}
{{- if $policy }}
{{- range list "gckeepstorage" "reservedSpace" "maxUsedSpace" "minFreeSpace" }}
{{- if hasKey $oci . }}
{{- fail (printf "config.worker.oci.%s only sizes buildkitd's default GC policy, ignored while config.worker.oci.gcpolicy is set (the chart sets one): size the gcpolicy rules instead, or set gcpolicy to null" .) }}
{{- end }}
{{- end }}
{{- $sized = false }}
{{- range $policy }}
{{- if and (kindIs "map" .) .maxUsedSpace }}
{{- $sized = true }}
{{- end }}
{{- end }}
{{- end }}
{{- if eq $p.type "emptyDir" }}
{{- /* minFreeSpace stays allowed: a share of the node disk is what it should guard there. */}}
{{- range $policy }}
{{- $rule := ternary . dict (kindIs "map" .) }}
{{- range list "maxUsedSpace" "reservedSpace" "keepBytes" }}
{{- if hasSuffix "%" (toString (get $rule .)) }}
{{- fail (printf "persistence.type emptyDir: config.worker.oci.gcpolicy %s %q is a share of the node disk, not of the volume: use absolute sizes (the chart's policy is sized for a PVC)" . (get $rule .)) }}
{{- end }}
{{- end }}
{{- end }}
{{- if and $p.emptyDir.sizeLimit (not $sized) }}
{{- fail "persistence.emptyDir.sizeLimit requires a maxUsedSpace below it in config.worker.oci.gcpolicy (or config.worker.oci.maxUsedSpace with gcpolicy null): buildkitd GC sizes from the node disk, so the kubelet would evict the pod at the limit first" }}
{{- end }}
{{- end }}
{{- end }}
