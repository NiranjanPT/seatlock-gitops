{{/*
Environment of each service, the same variables docker-compose.app.yml sets (seatlock repo). Two kinds:
  seatlock.env.<app>        plain values -> the app's ConfigMap (a change rolls the pods: checksum annotation)
  seatlock.secretEnv.<app>  secretKeyRef entries -> existing Secrets, never values in git
The apps' own `env` map in values is merged over the plain values.
*/}}

{{- define "seatlock.jdbcUrl" -}}
{{- printf "jdbc:postgresql://%s:%v/%s" .ctx.Values.endpoints.postgresHost .ctx.Values.endpoints.postgresPort .db -}}
{{- end }}

{{- define "seatlock.secretRef" -}}
- name: {{ .key }}
  valueFrom:
    secretKeyRef:
      name: {{ .secret }}
      key: {{ .key }}
{{- end }}

{{- define "seatlock.secretEnv.jwt" -}}
{{ include "seatlock.secretRef" (dict "secret" .Values.secrets.jwt.name "key" "JWT_SECRET") }}
{{- end }}

{{- define "seatlock.secretEnv.db" -}}
{{ include "seatlock.secretRef" (dict "secret" .Values.secrets.db.name "key" "DB_USERNAME") }}
{{ include "seatlock.secretRef" (dict "secret" .Values.secrets.db.name "key" "DB_PASSWORD") }}
{{- end }}

{{/* ------------------------------------------------------------------ gateway: JWT, rate limits, routing */}}
{{- define "seatlock.env.gateway" -}}
REDIS_HOST: {{ .Values.endpoints.redisHost | quote }}
REDIS_PORT: {{ .Values.endpoints.redisPort | quote }}
AUTH_SERVICE_URL: "http://auth-service:8081"
CATALOG_SERVICE_URL: "http://catalog-service:8082"
BOOKING_SERVICE_URL: "http://booking-service:8083"
# Exactly one proxy in front appends to X-Forwarded-For: the ingress controller. The gateway takes the client
# address from that last entry (rate limits per IP), so a client cannot spoof it with its own header.
TRUSTED_PROXIES: "1"
# Same-origin requests need no CORS; the WebSocket origin check uses this list too
CORS_ALLOWED_ORIGINS: {{ include "seatlock.allowedOrigins" . | quote }}
{{- end }}
{{- define "seatlock.secretEnv.gateway" -}}
{{ include "seatlock.secretEnv.jwt" . }}
{{- end }}

{{/* ------------------------------------------------------------------ auth-service: users, JWT, refresh tokens */}}
{{- define "seatlock.env.auth-service" -}}
DB_URL: {{ include "seatlock.jdbcUrl" (dict "ctx" . "db" "authdb") | quote }}
# The refresh cookie gets "Secure" when the site is served over https (decision 11)
REFRESH_COOKIE_SECURE: {{ include "seatlock.cookieSecure" . | quote }}
{{- end }}
{{- define "seatlock.secretEnv.auth-service" -}}
{{ include "seatlock.secretEnv.db" . }}
{{ include "seatlock.secretEnv.jwt" . }}
{{ include "seatlock.secretRef" (dict "secret" .Values.secrets.admin.name "key" "ADMIN_EMAIL") }}
{{ include "seatlock.secretRef" (dict "secret" .Values.secrets.admin.name "key" "ADMIN_PASSWORD") }}
{{- end }}

{{/* ------------------------------------------------------------------ catalog-service: movies, shows, posters */}}
{{- define "seatlock.env.catalog-service" -}}
DB_URL: {{ include "seatlock.jdbcUrl" (dict "ctx" . "db" "catalogdb") | quote }}
REDIS_HOST: {{ .Values.endpoints.redisHost | quote }}
REDIS_PORT: {{ .Values.endpoints.redisPort | quote }}
# catalog's own S3 calls (HEAD, DELETE) stay inside the cluster ...
S3_ENDPOINT: {{ .Values.s3.endpoint | quote }}
# ... but presigned URLs are for the BROWSER, signed for the host it uses (SigV4 signs the Host header). Presigning
# makes no network call, so the public host need not be reachable from the pod.
{{- if .Values.s3.endpoint }}
S3_PUBLIC_ENDPOINT: {{ include "seatlock.s3PublicEndpoint" . | quote }}
{{- else }}
# Real S3 (no endpoint override): no override for presigning either. The SDK then signs for the bucket's own virtual
# host; handing it that host would put the bucket name in front of it a second time (P16 F9, StorageConfigTest).
S3_PUBLIC_ENDPOINT: ""
{{- end }}
S3_BUCKET: {{ .Values.s3.bucket | quote }}
S3_REGION: {{ .Values.s3.region | quote }}
S3_PATH_STYLE: {{ .Values.s3.pathStyle | quote }}
{{- end }}
{{- define "seatlock.secretEnv.catalog-service" -}}
{{ include "seatlock.secretEnv.db" . }}
{{ include "seatlock.secretEnv.jwt" . }}
{{- if .Values.secrets.s3.name }}
{{ include "seatlock.secretRef" (dict "secret" .Values.secrets.s3.name "key" "S3_ACCESS_KEY") }}
{{ include "seatlock.secretRef" (dict "secret" .Values.secrets.s3.name "key" "S3_SECRET_KEY") }}
{{- end }}
{{- end }}

{{/* ------------------------------------------------------------------ booking-service: seats, holds, checkout */}}
{{- define "seatlock.env.booking-service" -}}
DB_URL: {{ include "seatlock.jdbcUrl" (dict "ctx" . "db" "bookingdb") | quote }}
REDIS_HOST: {{ .Values.endpoints.redisHost | quote }}
REDIS_PORT: {{ .Values.endpoints.redisPort | quote }}
KAFKA_BOOTSTRAP_SERVERS: {{ .Values.endpoints.kafkaBootstrap | quote }}
KAFKA_TOPIC_REPLICAS: {{ .Values.endpoints.kafkaTopicReplicas | quote }}
# catalog-service directly, never through the gateway (Decision 4)
CATALOG_URL: "http://catalog-service:8082"
# The /ws handshake's Origin must be one of these
WS_ALLOWED_ORIGINS: {{ include "seatlock.allowedOrigins" . | quote }}
{{- end }}
{{- define "seatlock.secretEnv.booking-service" -}}
{{ include "seatlock.secretEnv.db" . }}
{{ include "seatlock.secretEnv.jwt" . }}
{{- end }}

{{/* ------------------------------------------------------------------ notification-service: Kafka -> email */}}
{{- define "seatlock.env.notification-service" -}}
KAFKA_BOOTSTRAP_SERVERS: {{ .Values.endpoints.kafkaBootstrap | quote }}
KAFKA_TOPIC_REPLICAS: {{ .Values.endpoints.kafkaTopicReplicas | quote }}
REDIS_HOST: {{ .Values.endpoints.redisHost | quote }}
REDIS_PORT: {{ .Values.endpoints.redisPort | quote }}
MAIL_HOST: {{ .Values.endpoints.mailHost | quote }}
MAIL_PORT: {{ .Values.endpoints.mailPort | quote }}
{{- end }}
{{- define "seatlock.secretEnv.notification-service" -}}
{{- end }}

{{/* ------------------------------------------------------------------ web: nginx with the SPA */}}
{{- define "seatlock.env.web" -}}
# The host the browser uses (ws:// and wss:// in the CSP) and where posters live (img-src, connect-src)
PUBLIC_HOST: {{ include "seatlock.publicHost" . | quote }}
S3_PUBLIC_ENDPOINT: {{ include "seatlock.s3PublicEndpoint" . | quote }}
# Fully qualified: nginx's resolver ignores the search domains. The ingress sends /api and /ws to the gateway
# directly; this is nginx's own proxy path (same image as in compose).
GATEWAY_UPSTREAM: {{ printf "%s:8080" (include "seatlock.fqdn" (dict "ctx" . "name" "gateway")) | quote }}
{{- end }}
{{- define "seatlock.secretEnv.web" -}}
{{- end }}
