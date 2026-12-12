{{/* 공통 라벨 */}}
{{- define "meety-app.labels" -}}
app.kubernetes.io/name: {{ .Values.name }}
app.kubernetes.io/part-of: meety
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
meety.io/worker-group: {{ .Values.workerGroup }}
{{- end -}}

{{/* Pod 선택 라벨. 한 번 만든 Deployment의 selector는 바꿀 수 없으므로 이름 하나만 쓴다 */}}
{{- define "meety-app.selectorLabels" -}}
app.kubernetes.io/name: {{ .Values.name }}
{{- end -}}

{{- define "meety-app.serviceAccountName" -}}
{{- default .Values.name .Values.serviceAccount.name -}}
{{- end -}}
