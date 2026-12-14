{{- define "aks-demo.commonLabels" -}}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version | replace "+" "_" }}
app.kubernetes.io/part-of: {{ .Chart.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end -}}

{{- define "aks-demo.backendImage" -}}
{{- if .Values.imageRegistry -}}
{{ printf "%s/%s:%s" .Values.imageRegistry .Values.backend.image.repository .Values.backend.image.tag }}
{{- else -}}
{{ printf "%s:%s" .Values.backend.image.repository .Values.backend.image.tag }}
{{- end -}}
{{- end -}}

{{- define "aks-demo.frontendImage" -}}
{{- if .Values.imageRegistry -}}
{{ printf "%s/%s:%s" .Values.imageRegistry .Values.frontend.image.repository .Values.frontend.image.tag }}
{{- else -}}
{{ printf "%s:%s" .Values.frontend.image.repository .Values.frontend.image.tag }}
{{- end -}}
{{- end -}}

{{- define "aks-demo.cockpitImage" -}}
{{- if .Values.imageRegistry -}}
{{ printf "%s/%s:%s" .Values.imageRegistry .Values.cockpit.image.repository .Values.cockpit.image.tag }}
{{- else -}}
{{ printf "%s:%s" .Values.cockpit.image.repository .Values.cockpit.image.tag }}
{{- end -}}
{{- end -}}
