{{/* ============================================================ names and labels */}}

{{/* Standard labels. Call with (dict "ctx" $ "component" "<name>") */}}
{{- define "seatlock.labels" -}}
app.kubernetes.io/name: {{ .component }}
app.kubernetes.io/instance: {{ .ctx.Release.Name }}
app.kubernetes.io/part-of: seatlock
app.kubernetes.io/version: {{ .ctx.Values.global.image.tag | default .ctx.Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .ctx.Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .ctx.Chart.Name .ctx.Chart.Version }}
{{- end }}

{{/* Selector labels: must never change for an existing Deployment/StatefulSet (immutable selector) */}}
{{- define "seatlock.selectorLabels" -}}
app.kubernetes.io/name: {{ .component }}
app.kubernetes.io/instance: {{ .ctx.Release.Name }}
{{- end }}

{{/* ============================================================ images */}}

{{/* <registry>/<prefix>/<repository>:<tag>. Call with (dict "ctx" $ "repository" "gateway" "tag" "") */}}
{{- define "seatlock.image" -}}
{{- $g := .ctx.Values.global.image -}}
{{- $tag := .tag | default $g.tag | required "global.image.tag is required: the commit sha of a green main build" -}}
{{- printf "%s/%s/%s:%s" $g.registry $g.prefix .repository $tag -}}
{{- end }}

{{/* imagePullSecrets for a pod spec, or an empty string (callers wrap it in `with`) */}}
{{- define "seatlock.imagePullSecrets" -}}
{{- with .Values.global.imagePullSecrets -}}
imagePullSecrets:
{{- range . }}
  - name: {{ . }}
{{- end }}
{{- end -}}
{{- end }}

{{/* ============================================================ derived from ONE value each */}}

{{/* host[:port] of publicUrl, e.g. seatlock.local */}}
{{- define "seatlock.publicHost" -}}
{{- $u := urlParse (required "publicUrl is required" .Values.publicUrl) -}}
{{- $u.host -}}
{{- end }}

{{/* The ingress host: publicHost without a port */}}
{{- define "seatlock.publicHostname" -}}
{{- include "seatlock.publicHost" . | splitList ":" | first -}}
{{- end }}

{{/* "true" when publicUrl is https: the refresh cookie gets the Secure attribute */}}
{{- define "seatlock.cookieSecure" -}}
{{- eq (urlParse .Values.publicUrl).scheme "https" -}}
{{- end }}

{{/* allowedOrigins, comma-separated; defaults to publicUrl (same origin) */}}
{{- define "seatlock.allowedOrigins" -}}
{{- $origins := .Values.allowedOrigins | default (list (trimSuffix "/" .Values.publicUrl)) -}}
{{- join "," $origins -}}
{{- end }}

{{/* Where the browser reaches S3/MinIO */}}
{{- define "seatlock.s3PublicEndpoint" -}}
{{- .Values.s3.publicEndpoint | default .Values.s3.endpoint | trimSuffix "/" -}}
{{- end }}

{{/* Host of the browser-facing S3 endpoint (the S3 Ingress host), e.g. s3.seatlock.local */}}
{{- define "seatlock.s3PublicHostname" -}}
{{- $u := urlParse (include "seatlock.s3PublicEndpoint" .) -}}
{{- $u.host | splitList ":" | first -}}
{{- end }}

{{/* Fully qualified Service name. nginx's resolver does not use resolv.conf's search domains, so a short name like
     "gateway" would never resolve there; the JVM's resolver does, so the Java services use short names. */}}
{{- define "seatlock.fqdn" -}}
{{- printf "%s.%s.svc.cluster.local" .name .ctx.Release.Namespace -}}
{{- end }}

{{/* ============================================================ security */}}

{{/* Pod-level securityContext for a non-root uid/gid. Call with (dict "uid" 10001 "gid" 10001 "fsGroup" true) */}}
{{- define "seatlock.podSecurityContext" -}}
securityContext:
  runAsNonRoot: true
  runAsUser: {{ .uid }}
  runAsGroup: {{ .gid }}
  {{- if .fsGroup }}
  fsGroup: {{ .gid }}
  {{- end }}
  seccompProfile:
    type: RuntimeDefault
{{- end }}

{{/* Container-level securityContext. Call with (dict "readOnlyRoot" true) */}}
{{- define "seatlock.containerSecurityContext" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: {{ .readOnlyRoot }}
  capabilities:
    drop: ["ALL"]
{{- end }}

{{/* ArgoCD sync wave: infra (-1) is Healthy before the apps (0) start, as compose's depends_on did */}}
{{- define "seatlock.syncWave" -}}
argocd.argoproj.io/sync-wave: {{ . | quote }}
{{- end }}
