{{/*
Expand the name of the chart.
*/}}
{{- define "eck-stack.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
*/}}
{{- define "eck-stack.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "eck-stack.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "eck-stack.labels" -}}
helm.sh/chart: {{ include "eck-stack.chart" . }}
{{ include "eck-stack.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
Selector labels
*/}}
{{- define "eck-stack.selectorLabels" -}}
app.kubernetes.io/name: {{ include "eck-stack.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/*
Resolve Elasticsearch version:
Supports one-line version bump at root level (version:) or explicit elasticsearch.version.
*/}}
{{- define "eck-stack.elasticsearch.version" -}}
{{- if and .Values.version (ne .Values.version "8.19.5") (eq .Values.elasticsearch.version "8.19.5") -}}
{{- .Values.version -}}
{{- else -}}
{{- .Values.elasticsearch.version | default .Values.version | default "8.19.5" -}}
{{- end -}}
{{- end -}}

{{/*
Resolve Kibana version:
Supports one-line version bump at root level (version:) or explicit kibana.version.
*/}}
{{- define "eck-stack.kibana.version" -}}
{{- if and .Values.version (ne .Values.version "8.19.5") (eq .Values.kibana.version "8.19.5") -}}
{{- .Values.version -}}
{{- else -}}
{{- .Values.kibana.version | default .Values.elasticsearch.version | default .Values.version | default "8.19.5" -}}
{{- end -}}
{{- end -}}

{{/*
Return "true" when the given version string is Elastic Stack 9.x or newer.
*/}}
{{- define "eck-stack.is-v9" -}}
{{- if semverCompare ">=9.0.0-0" . -}}true{{- end -}}
{{- end -}}

{{/*
Resolve Elasticsearch ingress host
*/}}
{{- define "eck-stack.elasticsearch.host" -}}
{{- if .Values.ingress.elasticsearch.host -}}
{{- .Values.ingress.elasticsearch.host -}}
{{- else -}}
{{- printf "%s.%s.%s" .Values.elasticsearch.name .Values.ingress.hostIpDashed .Values.ingress.domain -}}
{{- end -}}
{{- end -}}

{{/*
Resolve secondary Elasticsearch (es02) version independently from es01.
*/}}
{{- define "eck-stack.es02.version" -}}
{{- .Values.es02.version | default "8.19.5" -}}
{{- end -}}

{{/*
Resolve secondary Elasticsearch (es02) ingress host.
*/}}
{{- define "eck-stack.es02.host" -}}
{{- if and .Values.ingress.es02 .Values.ingress.es02.host -}}
{{- .Values.ingress.es02.host -}}
{{- else -}}
{{- printf "%s.%s.%s" .Values.es02.name .Values.ingress.hostIpDashed .Values.ingress.domain -}}
{{- end -}}
{{- end -}}

{{/*
Resolve Kibana ingress host
*/}}
{{- define "eck-stack.kibana.host" -}}
{{- if .Values.ingress.kibana.host -}}
{{- .Values.ingress.kibana.host -}}
{{- else -}}
{{- printf "%s.%s.%s" .Values.kibana.name .Values.ingress.hostIpDashed .Values.ingress.domain -}}
{{- end -}}
{{- end -}}
