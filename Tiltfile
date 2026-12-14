# -*- mode: Python -*-
# Shiftify services on kind. Start with `make up` (or `make up SERVICES="staff auth"`).
# The platform itself (Postgres, Kafka, Keycloak, gateway, ...) is deployed by Argo CD from this repo
# (scripts/argocd.sh, charts/apps); Tilt only runs the services being worked on.
#
# Args (after `--`):
#   --profile <core|events|all>   repeatable; default all; must match what Argo CD runs (make passes both)
#   --services <name>             repeatable; loads ../<service>/Tiltfile (README → Plugging in a service)

version_settings(constraint='>=0.37.0')
update_settings(max_parallel_updates=4, k8s_upsert_timeout_secs=600)

CONTEXT = 'kind-shiftify'
if k8s_context() != CONTEXT:
    fail('kube context is %r, expected %r. Run `make cluster` first (it never touches other clusters).' % (k8s_context(), CONTEXT))
allow_k8s_contexts(CONTEXT)

config.define_string_list('profile')
config.define_string_list('services')
cfg = config.parse()

# --- profiles (the same groups as charts/apps/values.yaml) ---------------------
PROFILES = {
    'core': ['cluster', 'postgres', 'identity', 'edge', 'mail', 'dev'],
    'events': ['cluster', 'postgres', 'events'],
}
PROFILES['all'] = PROFILES['core'] + [g for g in PROFILES['events'] if g not in PROFILES['core']]

groups = []
for p in cfg.get('profile', ['all']):
    if p not in PROFILES:
        fail('unknown profile %r (known: %s)' % (p, ', '.join(PROFILES.keys())))
    groups += [g for g in PROFILES[p] if g not in groups]

# --- platform: wait for Argo CD ----------------------------------------------------
# Service Tiltfiles depend on these names (README → Plugging in a service). Each one waits until the
# Argo CD app that deploys it is synced and healthy.
PLATFORM = [
    # (Tilt resource, group, Argo CD app)
    ('namespaces', 'cluster', 'namespaces'),
    ('services-db', 'postgres', 'services-db'),
    ('platform-db', 'postgres', 'platform-db'),
    ('keycloak', 'identity', 'keycloak'),
    ('realm-shiftify-dev', 'identity', 'realm'),
    ('gateway', 'edge', 'gateway'),
    ('gateway-ready', 'edge', 'gateway'),
    ('mailpit', 'mail', 'mailpit'),
    ('kafka', 'events', 'kafka'),
    ('kafka-connect', 'events', 'kafka'),
    ('apicurio', 'events', 'apicurio'),
]
for name, group, app in PLATFORM:
    if group in groups:
        local_resource(name, 'scripts/argocd.sh wait-app kind ' + app, labels=['platform'], allow_parallel=True)

# --- services (each repo brings its own Tiltfile) -----------------------------------
# Contract for a service Tiltfile: deploy into namespace shiftify-dev, label resources with the
# service name, depend on platform resources by the names above (e.g. 'keycloak', 'kafka', 'services-db').
# Its database objects go through service_db() from tilt/service_db.Tiltfile.
SERVICE_DIRS = {
    'staff': 'services/staff', 'auth': 'services/auth', 'notification': 'services/notification',
    'schedule': 'services/schedule', 'rules': 'services/rules', 'availability': 'services/availability',
    'swap': 'services/swap', 'autoscheduler': 'services/autoscheduler', 'bff': 'bff', 'web': 'web',
}
SHIFTIFY_ROOT = os.getenv('SHIFTIFY_ROOT', '..')
for s in cfg.get('services', []):
    if s not in SERVICE_DIRS:
        fail('unknown service %r (known: %s)' % (s, ', '.join(SERVICE_DIRS.keys())))
    tf = os.path.join(SHIFTIFY_ROOT, SERVICE_DIRS[s], 'Tiltfile')
    if os.path.exists(tf):
        include(tf)
    else:
        warn('service %s has no Tiltfile at %s yet; skipped' % (s, tf))
