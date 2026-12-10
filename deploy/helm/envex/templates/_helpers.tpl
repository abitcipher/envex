{{- define "envex.name" -}}{{ .Release.Name }}{{- end -}}

{{- define "envex.labels" -}}
app.kubernetes.io/name: envex
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "envex.selector" -}}
app.kubernetes.io/name: envex
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "envex.secretName" -}}
{{- .Values.console.existingSecret | default (printf "%s-secrets" .Release.Name) -}}
{{- end -}}
