#!/usr/bin/env bash
# Smoke test for the local platform. Checks whose components are not deployed (profile) are skipped.
# Exit code: 0 if nothing failed.
source "$(dirname "$0")/lib.sh"
set +e

BASE_URL="${BASE_URL:-http://localhost}"
REALM=shiftify-dev
pass=0; fail=0; skip=0
ok()   { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  FAIL  %s: %s\n' "$1" "$2"; fail=$((fail + 1)); }
skp()  { printf '  SKIP  %s (%s)\n' "$1" "$2"; skip=$((skip + 1)); }
has()  { kc -n "$1" get "$2" >/dev/null 2>&1; }

kc cluster-info >/dev/null 2>&1 || die "cluster $CONTEXT is not reachable; run 'make up' first"
echo "Smoke test against $CONTEXT ($BASE_URL)"

# --- PostgreSQL helpers: the smoke services (charts/service-db) live on services-db.
su_sql() { # su_sql <namespace> <cluster> <database> <sql>   as superuser, inside the pod
  kc -n "$1" exec "$2-1" -c postgres -- psql -d "$3" -v ON_ERROR_STOP=1 -qAtc "$4" 2>&1
}
user_sql() { # user_sql <secret> <database> <sql>   as a service's user: over the network, with its password
  kc -n shiftify-dev exec -i services-db-1 -c postgres -- sh -c \
    'read -r PGPASSWORD; export PGPASSWORD; exec psql -h services-db-rw -U "$0" -d "$1" -v ON_ERROR_STOP=1 -qAtc "$2"' \
    "$(secret_value shiftify-dev "$1" username)" "$2" "$3" <<<"$(secret_value shiftify-dev "$1" password)" 2>&1
}
has_smoke_db() { has shiftify-dev database.postgresql.cnpg.io/smoke; }

# 1. The owner user connects over the network with its generated password; logical WAL is on for Debezium.
check_postgres() {
  local name="postgres: smoke's user connects to its database" out
  has_smoke_db || { skp "$name" "dev group not deployed"; return; }
  out=$(user_sql smoke-db-app smoke "select current_user || ' ' || current_setting('wal_level')")
  if [ "$out" = "smoke logical" ]; then ok "$name"; else bad "$name" "$out"; fi
}

# 1b. A service's users are refused on another service's database.
check_db_refused() {
  local name="postgres: smoke's users are refused on smoke2's database" secret out
  has_smoke_db || { skp "$name" "dev group not deployed"; return; }
  for secret in smoke-db-app smoke-db-debezium; do
    out=$(user_sql "$secret" smoke2 "select 'connected'")
    grep -q 'permission denied for database "smoke2"' <<<"$out" || { bad "$name" "$secret: $out"; return; }
  done
  ok "$name"
}

# 1c. On every database of both servers (the default ones too), only the owner and <database>_debezium may
#     connect. Catches a service whose migration forgot the REVOKE. Superusers are exempt, and CNPG's metrics
#     exporter may use the default databases app and postgres.
check_db_access() {
  local target ns cluster name out db bad_dbs
  for target in shiftify-dev/services-db platform/platform-db; do
    ns=${target%/*}; cluster=${target#*/}
    name="postgres: $cluster databases admit only their own users"
    has "$ns" "cluster.postgresql.cnpg.io/$cluster" || { skp "$name" "not deployed"; continue; }
    out=$(su_sql "$ns" "$cluster" postgres "
      select d.datname || ' admits ' || r.who from pg_database d
      cross join (select 'public' as who union all select rolname from pg_roles where not rolsuper and rolcanlogin) r
      where not (r.who = 'cnpg_metrics_exporter' and d.datname in ('app', 'postgres')) and d.datallowconn and has_database_privilege(r.who, d.oid, 'CONNECT')
        and r.who not in (pg_get_userbyid(d.datdba), d.datname || '_debezium')")
    db=$(su_sql "$ns" "$cluster" postgres "select count(*) from pg_database where datallowconn")
    if [ -z "$out" ] && [ "${db:-0}" -ge 3 ] 2>/dev/null; then ok "$name ($db databases)"; else bad "$name" "${out//$'\n'/, } $db"; fi
  done
}

# 1d. No service user has more rights than the template gives; only Debezium users may replicate.
check_db_rights() {
  local name="postgres: service users have no extra rights" out
  has_smoke_db || { skp "$name" "dev group not deployed"; return; }
  out=$(su_sql shiftify-dev services-db postgres "
    select string_agg(rolname, ', ') from pg_roles
    where rolname !~ '^(pg_|cnpg_)' and rolname not in ('postgres', 'streaming_replica')
      and (rolsuper or rolcreaterole or rolcreatedb or rolbypassrls
           or (rolreplication and rolname not like '%\_debezium'))")
  if [ -z "$out" ]; then ok "$name"; else bad "$name" "$out"; fi
}

# 1e. Tenant isolation: the owner user sees only the current org's rows, and none without an org.
check_rls() {
  local name="postgres: row-level security applies to the owner user" a b out
  has_smoke_db || { skp "$name" "dev group not deployed"; return; }
  a=$(cat /proc/sys/kernel/random/uuid); b=$(cat /proc/sys/kernel/random/uuid)
  out=$(user_sql smoke-db-app smoke "
    begin;
    set local app.org_id = '$a'; insert into example_item (org_id, name) values ('$a', 'a1'), ('$a', 'a2');
    set local app.org_id = '$b'; insert into example_item (org_id, name) values ('$b', 'b1');
    select 'b=' || string_agg(name, ',' order by name) from example_item;
    set local app.org_id = '$a'; select 'a=' || string_agg(name, ',' order by name) from example_item;
    set local app.org_id = '';   select 'none=' || count(*) from example_item;
    rollback;" | tr '\n' ' ')
  if [ "$out" = "b=b1 a=a1,a2 none=0 " ]; then ok "$name"; else bad "$name" "$out"; return; fi
  # Writing a row for another org is refused too.
  name="postgres: row-level security refuses writes for another org"
  out=$(user_sql smoke-db-app smoke "begin; set local app.org_id = '$a'; insert into example_item (org_id, name) values ('$b', 'x'); rollback;")
  if grep -q 'violates row-level security policy' <<<"$out"; then ok "$name"; else bad "$name" "$out"; fi
}

# 2. Kafka: declare a topic via the Topic Operator, produce one message, consume it back.
check_kafka() {
  local name="kafka: topic round-trips a message"
  has platform kafka.kafka.strimzi.io/kafka || { skp "$name" "events profile not deployed"; return; }
  local topic="smoke-$RANDOM$RANDOM" msg="hello-$(date +%s)" pod out
  pod=$(kc -n platform get pod -l strimzi.io/cluster=kafka,strimzi.io/broker-role=true -o name | head -1)
  kc apply -f - >/dev/null <<EOF
apiVersion: kafka.strimzi.io/v1
kind: KafkaTopic
metadata: {name: $topic, namespace: platform, labels: {strimzi.io/cluster: kafka}}
spec: {partitions: 1, replicas: 1}
EOF
  if ! kc -n platform wait "kafkatopic/$topic" --for=condition=Ready --timeout=60s >/dev/null; then
    bad "$name" "KafkaTopic $topic not ready"; kc -n platform delete kafkatopic "$topic" --wait=false >/dev/null; return
  fi
  echo "$msg" | kc -n platform exec -i "$pod" -c kafka -- bin/kafka-console-producer.sh \
    --bootstrap-server localhost:9092 --topic "$topic" >/dev/null 2>&1
  out=$(kc -n platform exec "$pod" -c kafka -- bin/kafka-console-consumer.sh --bootstrap-server localhost:9092 \
    --topic "$topic" --from-beginning --max-messages 1 --timeout-ms 30000 2>/dev/null)
  kc -n platform delete kafkatopic "$topic" --wait=false >/dev/null
  if [ "$out" = "$msg" ]; then ok "$name"; else bad "$name" "expected '$msg', got '$out'"; fi
}

# 3. Kafka Connect: the Debezium PostgreSQL connector plugin is loaded.
check_connect() {
  local name="connect: Debezium PostgreSQL plugin loaded"
  has platform kafkaconnect.kafka.strimzi.io/connect || { skp "$name" "events profile not deployed"; return; }
  local pod out
  pod=$(kc -n platform get pod -l strimzi.io/cluster=connect,strimzi.io/kind=KafkaConnect -o name | head -1)
  out=$(kc -n platform exec "$pod" -- curl -fsS localhost:8083/connector-plugins 2>&1)
  if grep -q 'io.debezium.connector.postgresql.PostgresConnector' <<<"$out"; then ok "$name"; else bad "$name" "$out"; fi
}

# 3b. Change data capture end to end: a row inserted into smoke's outbox table (as the owner user)
#     arrives on Kafka through the Debezium connector. This is the path every service's events take.
check_cdc() {
  local name="cdc: outbox row → Debezium → Kafka"
  has platform kafkaconnector.kafka.strimzi.io/smoke-outbox || { skp "$name" "needs profile all (events + dev)"; return; }
  if ! kc -n platform wait kafkaconnector/smoke-outbox --for=condition=Ready --timeout=120s >/dev/null 2>&1; then
    bad "$name" "connector not ready: $(kc -n platform get kafkaconnector smoke-outbox -o jsonpath='{.status.conditions[*].message}')"
    return
  fi
  # Wait until Debezium is streaming from its slot, so the insert below cannot be missed.
  local i active=""
  for i in $(seq 1 30); do
    active=$(su_sql shiftify-dev services-db postgres "select active from pg_replication_slots where slot_name = 'debezium_smoke'")
    [ "$active" = t ] && break
    sleep 2
  done
  [ "$active" = t ] || { bad "$name" "replication slot debezium_smoke not active"; return; }

  local marker="cdc-$(date +%s)-$RANDOM" pod out
  user_sql smoke-db-app smoke "insert into outbox (id, aggregatetype, aggregateid, type, payload)
     values (gen_random_uuid(), 'smoke', '1', 'SmokeTested', jsonb_build_object('marker', '$marker'))" >/dev/null \
    || { bad "$name" "insert into outbox failed"; return; }
  pod=$(kc -n platform get pod -l strimzi.io/cluster=kafka,strimzi.io/broker-role=true -o name | head -1)
  for i in 1 2 3; do
    out=$(kc -n platform exec "$pod" -c kafka -- bin/kafka-console-consumer.sh --bootstrap-server localhost:9092 \
      --topic smoke.public.outbox --from-beginning --timeout-ms 15000 2>/dev/null)
    grep -q "$marker" <<<"$out" && { ok "$name (topic smoke.public.outbox)"; return; }
  done
  bad "$name" "row with marker $marker not seen on smoke.public.outbox"
}

# 3c. Every replication slot is in use and keeps its WAL. A connector whose slot is lost still reports RUNNING,
#     so this is the only place it shows.
check_slots() {
  local name="cdc: replication slots healthy" out
  has platform kafkaconnector.kafka.strimzi.io/smoke-outbox || { skp "$name" "needs profile all (events + dev)"; return; }
  out=$(su_sql shiftify-dev services-db postgres \
    "select string_agg(slot_name || ' ' || wal_status || case when active then '' else ' inactive' end, ', ')
     from pg_replication_slots where not active or wal_status not in ('reserved', 'extended')")
  if [ -z "$out" ]; then ok "$name"; else bad "$name" "$out (recover: scripts/cdc-reset.sh <service>-outbox)"; fi
}

# 4. Apicurio: register a JSON Schema and read it back (exercises the registry and its database).
check_apicurio() {
  local name="apicurio: schema registered and read back"
  has platform apicurioregistry3.registry.apicur.io/apicurio || { skp "$name" "events profile not deployed"; return; }
  local svc id url out pod
  svc=$(kc -n platform get svc -l app.kubernetes.io/component=app,app.kubernetes.io/instance=apicurio -o name | head -1)
  [ -n "$svc" ] || { bad "$name" "registry Service not found"; return; }
  id="smoke-$RANDOM"
  url="http://${svc#service/}.platform.svc:8080/apis/registry/v3"
  # The Connect pod has curl and is part of the same profile.
  pod=$(kc -n platform get pod -l strimzi.io/cluster=connect,strimzi.io/kind=KafkaConnect -o name | head -1)
  [ -n "$pod" ] || { bad "$name" "no Kafka Connect pod to run curl from"; return; }
  out=$(kc -n platform exec "$pod" -- curl -fsS -X POST "$url/groups/smoke/artifacts" \
    -H 'Content-Type: application/json' \
    -d "{\"artifactId\":\"$id\",\"artifactType\":\"JSON\",\"firstVersion\":{\"content\":{\"contentType\":\"application/json\",\"content\":\"{\\\"type\\\":\\\"object\\\"}\"}}}" 2>&1) \
    && out=$(kc -n platform exec "$pod" -- curl -fsS "$url/groups/smoke/artifacts/$id/versions/1/content" 2>&1)
  kc -n platform exec "$pod" -- curl -fsS -X DELETE "$url/groups/smoke/artifacts/$id" >/dev/null 2>&1
  if grep -q '"type":"object"' <<<"${out// /}"; then ok "$name"; else bad "$name" "$out"; fi
}

# 5. Keycloak issues a token for the test user; 6. Envoy enforces the JWT on /echo.
TOKEN=""
check_keycloak() {
  local name="keycloak: issues a token for user 'test'"
  has platform keycloak.k8s.keycloak.org/keycloak || { skp "$name" "core profile not deployed"; return; }
  local pw resp
  pw=$(secret_value platform realm-shiftify-dev-users test-password 2>/dev/null)
  resp=$(curl -sS -X POST "$BASE_URL/auth/realms/$REALM/protocol/openid-connect/token" \
    --data-urlencode grant_type=password --data-urlencode client_id=dev-cli \
    --data-urlencode username=test --data-urlencode "password=$pw" 2>&1)
  TOKEN=$(sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p' <<<"$resp")
  if [ -n "$TOKEN" ]; then ok "$name"; else bad "$name" "${resp:0:200}"; fi
}

# 5b. Services read the organization from the access token and refuse requests without it.
check_org_id() {
  local name="keycloak: access token has org_id (uuid)"
  has platform keycloak.k8s.keycloak.org/keycloak || { skp "$name" "core profile not deployed"; return; }
  [ -n "$TOKEN" ] || { skp "$name" "no token"; return; }
  local payload claim
  payload=$(cut -d. -f2 <<<"$TOKEN" | tr '_-' '/+')
  while [ $((${#payload} % 4)) -ne 0 ]; do payload+='='; done   # JWTs drop the base64 padding
  payload=$(base64 -d <<<"$payload" 2>/dev/null)
  claim=$(grep -oE '"org_id":("[^"]*"|[^,}]*)' <<<"$payload")
  if [[ $claim =~ ^\"org_id\":\"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\"$ ]]; then ok "$name"; else bad "$name" "${claim:-claim missing}"; fi
}

# 5c. auth's client gets a token and may read users and roles (it also creates users and sends invites).
check_provisioner() {
  local name="keycloak: auth-provisioner reads users and roles with its client secret"
  has platform keycloak.k8s.keycloak.org/keycloak || { skp "$name" "core profile not deployed"; return; }
  local secret resp token users roles
  secret=$(secret_value shiftify-dev auth-provisioner client-secret 2>/dev/null)
  resp=$(curl -sS -X POST "$BASE_URL/auth/realms/$REALM/protocol/openid-connect/token" \
    --data-urlencode grant_type=client_credentials --data-urlencode client_id=auth-provisioner \
    --data-urlencode scope=kc-admin-api --data-urlencode "client_secret=$secret" 2>&1)
  token=$(sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p' <<<"$resp")
  [ -n "$token" ] || { bad "$name" "no token: ${resp:0:200}"; return; }
  users=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" \
    "$BASE_URL/auth/admin/realms/$REALM/users?max=1")
  roles=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" \
    "$BASE_URL/auth/admin/realms/$REALM/roles/employee")
  if [ "$users $roles" = "200 200" ]; then ok "$name"; else bad "$name" "users $users, roles $roles"; fi
}

check_gateway() {
  has shiftify-dev httproute/echo || { skp "envoy: JWT enforced on /echo" "core profile not deployed"; return; }
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/echo")
  if [ "$code" = 401 ]; then ok "envoy: /echo without token → 401"; else bad "envoy: /echo without token" "got $code"; fi
  if [ -z "$TOKEN" ]; then skp "envoy: /echo with token → 200" "no token"; return; fi
  code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" "$BASE_URL/echo")
  if [ "$code" = 200 ]; then ok "envoy: /echo with token → 200"; else bad "envoy: /echo with token" "got $code"; fi
  code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${TOKEN}x" "$BASE_URL/echo")
  if [ "$code" = 401 ]; then ok "envoy: /echo with tampered token → 401"; else bad "envoy: /echo with tampered token" "got $code"; fi
}

check_mailpit() {
  local name="mailpit: UI reachable at /mail"
  has platform deploy/mailpit || { skp "$name" "core profile not deployed"; return; }
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/mail/api/v1/info")
  if [ "$code" = 200 ]; then ok "$name"; else bad "$name" "got $code"; fi
}

check_postgres
check_db_refused
check_db_access
check_db_rights
check_rls
check_kafka
check_connect
check_cdc
check_slots
check_apicurio
check_keycloak
check_org_id
check_provisioner
check_gateway
check_mailpit

echo "Result: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
