{{- define "workerd-operator.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "workerd-operator.fullname" -}}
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

{{- define "workerd-operator.labels" -}}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version | replace "+" "_" }}
app.kubernetes.io/part-of: workerd-operator
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "workerd-operator.rpcServiceName" -}}
{{- printf "%s-rpc" (include "workerd-operator.fullname" .) -}}
{{- end -}}

{{- define "workerd-operator.rpcHeadlessName" -}}
{{- printf "%s-rpc-headless" (include "workerd-operator.fullname" .) -}}
{{- end -}}

{{- define "workerd-operator.apiServiceName" -}}
{{- printf "%s-api" (include "workerd-operator.fullname" .) -}}
{{- end -}}

{{- define "workerd-operator.bindingsConfigMapName" -}}
{{- printf "%s-bindings" (include "workerd-operator.fullname" .) -}}
{{- end -}}
