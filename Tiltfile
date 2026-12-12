# -*- mode: Python -*-
# Shiftify local platform on kind. Start with `make up` (or `tilt up -- --profile core`).
#
# Args (after `--`):
#   --profile <core|events|all>   repeatable; default all          (README → Profiles)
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

# --- versions ---------------------------------------------------------------
def read_env(path):
    out = {}
    for line in str(read_file(path)).splitlines():
        line = line.strip()
        if line and not line.startswith('#') and '=' in line:
            k, v = line.split('=', 1)
            out[k] = v
    return out

V = read_env('versions.env')

# --- profiles ---------------------------------------------------------------
# A profile is a set of groups; a group is a set of resources (shown as labels in the Tilt UI).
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

def enabled(group):
    return group in groups

# --- helpers ----------------------------------------------------------------
# Operator-managed custom resources Tilt should treat as workloads (pods tracked via owner references).
# (k8s_kind takes a regex, hence the anchors: 'Kafka' alone would also match KafkaNodePool.)
k8s_kind('^Cluster$', api_version='postgresql.cnpg.io/v1', pod_readiness='wait')
k8s_kind('^Keycloak$', api_version='k8s.keycloak.org/v2beta1', pod_readiness='wait')
k8s_kind('^Kafka$', api_version='kafka.strimzi.io/v1', pod_readiness='wait')
k8s_kind('^KafkaConnect$', api_version='kafka.strimzi.io/v1', image_json_path='{.spec.image}', pod_readiness='wait')
k8s_kind('^ApicurioRegistry3$', api_version='registry.apicur.io/v1', pod_readiness='wait')

load('./tilt/service_db.Tiltfile', 'service_db')

WORKLOAD_KINDS = ['Deployment', 'StatefulSet', 'DaemonSet', 'ReplicaSet', 'Job', 'CronJob', 'Pod',
                  'Cluster', 'Keycloak', 'Kafka', 'KafkaConnect', 'ApicurioRegistry3']

def chart(name, version, oci=None, repo=None):
    """Pull a pinned chart once into .cache/charts and return its local path (rendered with `helm template`)."""
    d = '.cache/charts/%s-%s' % (name, version)
    if not os.path.exists(d + '/' + name):
        src = [oci] if oci else [name, '--repo', repo]
        local(['helm', 'pull'] + src + ['--version', version, '--untar', '--untardir', d], quiet=True)
    return d + '/' + name

def deploy(name, rendered, group, deps=[], main=None, names={}):
    """Apply rendered YAML as Tilt resource `name`: its main workload (default: the first) plus every
    non-workload object (CRDs, RBAC, Services, ...). Any other workload becomes its own resource
    (renamed via `names`) that starts after `name`."""
    k8s_yaml(rendered)
    workloads, objects, kinds = [], [], {}
    for o in decode_yaml_stream(rendered):
        md = o['metadata']
        if o['kind'] in WORKLOAD_KINDS:
            workloads.append(md['name'])
            kinds[md['name']] = o['kind']
        elif o['kind'] == 'Service':
            pass  # Tilt attaches a Service to the workload it selects
        else:
            # Tilt selectors are name:kind:namespace; colons inside names must be escaped.
            sel = '%s:%s' % (md['name'].replace(':', '\\:'), o['kind'].lower())
            if md.get('namespace'):
                sel += ':' + md['namespace']
            objects.append(sel)
    if not workloads:
        k8s_resource(new_name=name, objects=objects, labels=[group], resource_deps=deps)
        return
    main = main or workloads[0]
    k8s_resource(workload=main, new_name=name, objects=objects, labels=[group], resource_deps=deps)
    for w in workloads:
        if w != main:
            # A CronJob has no pods until its schedule fires, so don't wait for them.
            ready = 'ignore' if kinds[w] == 'CronJob' else 'wait'
            k8s_resource(workload=w, new_name=names.get(w, w), labels=[group], resource_deps=deps + [name],
                         pod_readiness=ready)

def only(rendered, kinds):
    return encode_yaml_stream([o for o in decode_yaml_stream(rendered) if o['kind'] in kinds])

def without(rendered, kinds):
    return encode_yaml_stream([o for o in decode_yaml_stream(rendered) if o['kind'] not in kinds])

def wait_for(name, cmd, group, deps):
    """A readiness gate for things Tilt cannot see (e.g. Gateway programmed)."""
    local_resource(name, cmd, labels=[group], resource_deps=deps, allow_parallel=True)

KC = 'kubectl --context %s ' % CONTEXT

# --- cluster ----------------------------------------------------------------
if enabled('cluster'):
    ns = str(kustomize('platform/namespaces')) + '\n---\n' + str(read_file('envs/dev/namespace.yaml'))
    deploy('namespaces', blob(ns), 'cluster')
    local_resource('dev-secrets', 'scripts/dev-secrets.sh', labels=['cluster'], resource_deps=['namespaces'])
    deploy('metrics-server', helm(
        chart('metrics-server', V['METRICS_SERVER_CHART_VERSION'], repo='https://kubernetes-sigs.github.io/metrics-server/'),
        name='metrics-server', namespace='kube-system',
        values=['clusters/kind/metrics-server/values.yaml']), 'cluster', deps=['namespaces'])

# --- postgres (CloudNativePG) ------------------------------------------------
if enabled('postgres'):
    deploy('cnpg-operator', helm(
        chart('cloudnative-pg', V['CNPG_CHART_VERSION'], repo='https://cloudnative-pg.github.io/charts'),
        name='cnpg', namespace='cnpg-system', values=['platform/cnpg/values.yaml']),
        'postgres', deps=['namespaces'])
    wait_for('cnpg-webhook', 'scripts/wait-cnpg-webhook.sh', 'postgres', ['cnpg-operator'])
    deploy('postgres-images', kustomize('platform/postgres'), 'postgres', deps=['cnpg-webhook'])
    PG = ['cnpg-operator', 'cnpg-webhook', 'postgres-images']
    # The two shared servers (SPEC decision 11). platform-db's password Job runs before the server is created.
    pdb = kustomize('platform/platform-db')
    cnpg = ['Cluster', 'DatabaseRole']
    deploy('platform-db-credentials', without(pdb, cnpg), 'postgres', deps=['namespaces'])
    deploy('platform-db', only(pdb, cnpg), 'postgres', deps=PG + ['platform-db-credentials'])
    deploy('services-db', kustomize('envs/dev/services-db'), 'postgres', deps=PG)

# --- identity (Keycloak) -----------------------------------------------------
if enabled('identity'):
    deploy('keycloak-operator', kustomize('platform/keycloak-operator'), 'identity', deps=['namespaces'])
    deploy('keycloak', kustomize('clusters/kind/keycloak'), 'identity', deps=['keycloak-operator', 'platform-db'])
    deploy('realm-shiftify-dev', kustomize('envs/dev/realm'), 'identity', deps=['keycloak', 'dev-secrets'])

# --- edge (Envoy Gateway) ----------------------------------------------------
if enabled('edge'):
    # The certgen Job creates the control-plane certs the controller mounts, so it goes first.
    deploy('envoy-gateway-certgen', helm(
        chart('gateway-helm', V['ENVOY_GATEWAY_CHART_VERSION'], oci='oci://docker.io/envoyproxy/gateway-helm'),
        name='eg', namespace='envoy-gateway-system', values=['platform/envoy-gateway/values.yaml']),
        'edge', deps=['namespaces'], main='eg-gateway-helm-certgen')
    deploy('gateway', kustomize('clusters/kind/gateway'), 'edge', deps=['envoy-gateway'])
    wait_for('gateway-ready',
             KC + '-n platform wait gateway/shiftify --for=condition=Programmed --timeout=300s',
             'edge', deps=['gateway'])
    deploy('echo', kustomize('envs/dev/echo'), 'edge', deps=['gateway'])

# --- mail ----------------------------------------------------------------------
if enabled('mail'):
    deploy('mailpit', kustomize('platform/mailpit'), 'mail', deps=['namespaces'])

# --- dev environment extras ----------------------------------------------------
# Two databases from the service template (charts/service-db), without an app: they test the template itself,
# the separation between databases, and (with events) outbox → Debezium → Kafka.
if enabled('dev'):
    for s in ['smoke', 'smoke2']:
        service_db(s, helm('charts/service-db', name=s, namespace='shiftify-dev',
                           set=['service=' + s, 'migrationJob=true']),
                   label='dev', events=enabled('events'))

# --- events (Kafka, Connect, Apicurio) -------------------------------------------
if enabled('events'):
    deploy('strimzi-operator', helm(
        chart('strimzi-kafka-operator', V['STRIMZI_CHART_VERSION'], oci='oci://quay.io/strimzi-helm/strimzi-kafka-operator'),
        name='strimzi', namespace='strimzi-system', values=['platform/strimzi/values.yaml']),
        'events', deps=['namespaces'])
    docker_build('shiftify/kafka-connect', 'platform/kafka-connect-image')
    kafka = decode_yaml_stream(kustomize('platform/kafka'))
    deploy('kafka', encode_yaml_stream([o for o in kafka if o['kind'] != 'KafkaConnect']), 'events',
           deps=['strimzi-operator'])
    deploy('kafka-connect', encode_yaml_stream([o for o in kafka if o['kind'] == 'KafkaConnect']), 'events',
           deps=['kafka'])
    deploy('apicurio-operator', kustomize('platform/apicurio-operator'), 'events', deps=['namespaces'])
    deploy('apicurio', kustomize('platform/apicurio'), 'events', deps=['apicurio-operator', 'platform-db'])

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
