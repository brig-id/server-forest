{{/* The name of what the release creates. */}}
{{- define "forest.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{/* What selects the nodes: never changes for a release. */}}
{{- define "forest.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "forest.labels" -}}
{{ include "forest.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end -}}

{{- define "forest.image" -}}
{{- $tag := default (printf "v%s" .Chart.AppVersion) .Values.image.tag -}}
{{- if .Values.image.digest -}}
{{- printf "%s:%s@%s" .Values.image.repository $tag .Values.image.digest -}}
{{- else -}}
{{- printf "%s:%s" .Values.image.repository $tag -}}
{{- end -}}
{{- end -}}

{{/* What the installation cannot do without, said before anything is created. */}}
{{- define "forest.required" -}}
{{- if not .Values.domain -}}
{{- fail "domain is required: the public name of the server, e.g. id.example.com" -}}
{{- end -}}
{{- if not .Values.secrets.masterKey.name -}}
{{- fail "secrets.masterKey.name is required: the Secret that holds the master key" -}}
{{- end -}}
{{- if not .Values.secrets.databaseUrlNode.name -}}
{{- fail "secrets.databaseUrlNode.name is required: the Secret that holds the nodes' address of the database" -}}
{{- end -}}
{{- if and .Values.init.enabled (not .Values.secrets.databaseUrlOwner.name) -}}
{{- fail "secrets.databaseUrlOwner.name is required: the Secret that holds the owner's address of the database, for the initialisation" -}}
{{- end -}}
{{- if lt (int .Values.replicas) 2 -}}
{{- fail "replicas must be 2 or more: forest is several nodes (one server alone is grove)" -}}
{{- end -}}
{{- end -}}

{{/* The settings every container of the server reads. */}}
{{- define "forest.env" -}}
- name: RUST_LOG
  value: {{ .Values.logLevel | quote }}
- name: BRIGID_MASTER_KEY_FILE
  value: /run/secrets/brigid/master_key
- name: BRIGID_DATABASE__URL_FILE
  value: /run/secrets/brigid/database_url
- name: BRIGID_SERVER__DOMAIN
  value: {{ .Values.domain | quote }}
- name: BRIGID_SERVER__PUBLIC_URL
  value: {{ printf "https://%s" .Values.domain | quote }}
- name: BRIGID_SERVER__HOST
  value: "0.0.0.0"
- name: BRIGID_SERVER__PORT
  value: "8080"
- name: BRIGID_SERVER__METRICS_PORT
  value: {{ .Values.metrics.port | quote }}
- name: BRIGID_DATABASE__MAX_CONNECTIONS
  value: {{ .Values.database.maxConnections | quote }}
- name: BRIGID_DATABASE__ALLOW_UNVERIFIED
  value: {{ .Values.database.allowUnverified | quote }}
- name: BRIGID_SECURITY__TRUST_FORWARDED_FOR
  value: {{ .Values.trustForwardedFor | quote }}
{{- with .Values.extraEnv }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{/* A container that writes nothing and holds no privilege. */}}
{{- define "forest.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
runAsNonRoot: true
runAsUser: 65532
runAsGroup: 65532
capabilities:
  drop: ["ALL"]
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{/* The two files of a container: the master key and one address of the
database, `url` being the Secret reference of that address. */}}
{{- define "forest.secretVolume" -}}
- name: secrets
  projected:
    defaultMode: 0440
    sources:
      - secret:
          name: {{ .root.Values.secrets.masterKey.name | quote }}
          items:
            - key: {{ .root.Values.secrets.masterKey.key | quote }}
              path: master_key
      - secret:
          name: {{ .url.name | quote }}
          items:
            - key: {{ .url.key | quote }}
              path: database_url
- name: tmp
  emptyDir:
    medium: Memory
    sizeLimit: 256Mi
{{- end -}}
