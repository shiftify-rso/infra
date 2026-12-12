-- Starting point for a service's first Flyway migration, run as the owner user.
-- Copy it and replace {{ .Values.service }} with the service name.

-- 1. Access: the server is shared, and by default every user may connect to every database.
--    Only the owner and the service's Debezium user may connect to this one.
REVOKE CONNECT ON DATABASE {{ .Values.service }} FROM PUBLIC;
GRANT CONNECT ON DATABASE {{ .Values.service }} TO {{ .Values.service }}_debezium;

-- 2. Transactional outbox. Debezium may read this table and nothing else.
--    No row-level security here: Debezium's re-read and the cleanup job would silently see no rows.
CREATE TABLE outbox (
  id            uuid PRIMARY KEY,
  aggregatetype text NOT NULL,
  aggregateid   text NOT NULL,
  type          text NOT NULL,
  payload       jsonb NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX outbox_created_at ON outbox (created_at);
GRANT SELECT ON outbox TO {{ .Values.service }}_debezium;

-- 3. Every tenant table: org_id, a policy, and both ENABLE and FORCE. The service connects as the table
--    owner, and Postgres skips policies for owners unless FORCE is set.
--    The service sets the org in each transaction, from the JWT or the event:
--      SELECT set_config('app.org_id', '<org id>', true)
--    Without it the policy matches no rows.
CREATE TABLE example_item (
  id     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id uuid NOT NULL,
  name   text NOT NULL
);
CREATE INDEX example_item_org ON example_item (org_id);
ALTER TABLE example_item ENABLE ROW LEVEL SECURITY;
ALTER TABLE example_item FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant ON example_item
  USING (org_id = nullif(current_setting('app.org_id', true), '')::uuid);
