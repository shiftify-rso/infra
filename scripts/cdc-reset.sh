#!/usr/bin/env bash
# Recover a Debezium outbox connector whose replication slot is gone or invalidated
# (Postgres invalidates it once it holds more than max_slot_wal_keep_size of WAL).
# Stops the connector, drops the slot, clears the connector's saved offsets and starts it again.
# With no offsets, snapshot.mode=when_needed re-reads the retained outbox rows, then streams.
# Consumers may see duplicates (they are idempotent). Usage: scripts/cdc-reset.sh <kafkaconnector name>
source "$(dirname "$0")/lib.sh"

name=${1:?usage: $0 <kafkaconnector name, e.g. smoke-db-outbox>}
cfg() { kc -n platform get kafkaconnector "$name" -o jsonpath="{.spec.config.$1}"; }
slot=$(cfg 'slot\.name')
host=$(cfg 'database\.hostname')                      # <cluster>-rw.<namespace>.svc
cluster=${host%%-rw.*}; ns=${host#*-rw.}; ns=${ns%%.*}
[ -n "$slot" ] && [ -n "$cluster" ] && [ -n "$ns" ] || die "can't read slot/host from KafkaConnector $name"
primary=$(kc -n "$ns" get cluster "$cluster" -o jsonpath='{.status.currentPrimary}')
[ -n "$primary" ] || die "no primary for CNPG cluster $ns/$cluster"

state() { kc -n platform patch kafkaconnector "$name" --type merge -p "{\"spec\":{\"state\":\"$1\"}}" >/dev/null; }
connector_state() { kc -n platform get kafkaconnector "$name" -o jsonpath='{.status.connectorStatus.connector.state}'; }
wait_state() { # wait_state <STATE>
  for _ in $(seq 1 60); do [ "$(connector_state)" = "$1" ] && return; sleep 2; done
  die "connector $name did not reach $1 (now: $(connector_state))"
}

info "stopping $name"
state stopped
wait_state STOPPED

info "dropping slot $slot on $ns/$primary (if present)"
kc -n "$ns" exec "$primary" -c postgres -- psql -qAtc \
  "select pg_drop_replication_slot(slot_name) from pg_replication_slots where slot_name = '$slot'" >/dev/null

info "clearing saved offsets"
kc -n platform annotate kafkaconnector "$name" strimzi.io/connector-offsets=reset --overwrite >/dev/null
for _ in $(seq 1 60); do
  [ -z "$(kc -n platform get kafkaconnector "$name" -o jsonpath='{.metadata.annotations.strimzi\.io/connector-offsets}')" ] && break
  sleep 2
done
[ -z "$(kc -n platform get kafkaconnector "$name" -o jsonpath='{.metadata.annotations.strimzi\.io/connector-offsets}')" ] \
  || die "Strimzi did not reset the offsets (annotation still present); check the operator log"

info "starting $name (re-snapshots the retained outbox rows)"
state running
wait_state RUNNING
info "done; slot $slot is re-created by Debezium"
