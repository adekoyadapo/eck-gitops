{{/*
Chart name and version as used by the chart label.
*/}}
{{- define "search-demo.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Selector labels.
*/}}
{{- define "search-demo.selectorLabels" -}}
app.kubernetes.io/name: search-demo
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/*
Common labels.
*/}}
{{- define "search-demo.labels" -}}
helm.sh/chart: {{ include "search-demo.chart" . }}
{{ include "search-demo.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: eck-helm
{{- end -}}

{{/*
Traffic mode, validated.
*/}}
{{- define "search-demo.trafficMode" -}}
{{- $mode := .Values.traffic.mode | default "peak" -}}
{{- if not (has $mode (list "peak" "offpeak" "pause")) -}}
{{- fail (printf "traffic.mode must be peak, offpeak or pause (got %q)" $mode) -}}
{{- end -}}
{{- $mode -}}
{{- end -}}
