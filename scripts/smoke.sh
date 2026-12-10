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

# 1. PostgreSQL: the app user connects over the network (service, password auth); logical WAL is on for Debezium.
check_postgres() {
  local name="postgres: smoke-db accepts connections"
  has shiftify-dev cluster.postgresql.cnpg.io/smoke-db || { skp "$name" "dev group not deployed"; return; }
  local uri out
  uri=$(secret_value shiftify-dev smoke-db-app uri)
  out=$(kc -n shiftify-dev exec smoke-db-1 -c postgres -- psql "$uri" -Atc "select current_user || ' ' || current_setting('wal_level')" 2>&1)
  if [ "$out" = "smoke logical" ]; then ok "$name (user smoke, wal_level=logical)"; else bad "$name" "$out"; fi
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

# 3b. Change data capture end to end: a row inserted into smoke-db's outbox table (as the app user)
#     arrives on Kafka through the Debezium connector. This is the path every service's events take.
check_cdc() {
  local name="cdc: outbox row → Debezium → Kafka"
  has platform kafkaconnector.kafka.strimzi.io/smoke-db-outbox || { skp "$name" "needs profile all (events + dev)"; return; }
  if ! kc -n platform wait kafkaconnector/smoke-db-outbox --for=condition=Ready --timeout=120s >/dev/null 2>&1; then
    bad "$name" "connector not ready: $(kc -n platform get kafkaconnector smoke-db-outbox -o jsonpath='{.status.conditions[*].message}')"
    return
  fi
  # Wait until Debezium is streaming from its slot, so the insert below cannot be missed.
  local i active=""
  for i in $(seq 1 30); do
    active=$(kc -n shiftify-dev exec smoke-db-1 -c postgres -- psql -Atc \
      "select active from pg_replication_slots where slot_name = 'debezium_smoke'" 2>/dev/null)
    [ "$active" = t ] && break
    sleep 2
  done
  [ "$active" = t ] || { bad "$name" "replication slot debezium_smoke not active"; return; }

  local marker="cdc-$(date +%s)-$RANDOM" uri pod out
  uri=$(secret_value shiftify-dev smoke-db-app uri)
  kc -n shiftify-dev exec smoke-db-1 -c postgres -- psql "$uri" -qAtc \
    "insert into outbox (id, aggregatetype, aggregateid, type, payload)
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
check_kafka
check_connect
check_cdc
check_apicurio
check_keycloak
check_gateway
check_mailpit

echo "Result: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
