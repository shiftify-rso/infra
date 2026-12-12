{{- define "service-db.labels" -}}
app.kubernetes.io/name: {{ required "service is required" .Values.service }}
app.kubernetes.io/component: database
app.kubernetes.io/part-of: shiftify
{{- end }}

{{- define "service-db.containerSecurity" -}}
{allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
{{- end }}

{{/* psql/libpq environment of the owner user */}}
{{- define "service-db.ownerEnv" -}}
- {name: PGHOST, value: {{ .Values.server }}-rw}
- {name: PGDATABASE, value: {{ .Values.service }}}
- name: PGUSER
  valueFrom: {secretKeyRef: {name: {{ .Values.service }}-db-app, key: username}}
- name: PGPASSWORD
  valueFrom: {secretKeyRef: {name: {{ .Values.service }}-db-app, key: password}}
{{- end }}
