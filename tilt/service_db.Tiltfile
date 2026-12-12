# -*- mode: Python -*-
# Orders a service's database objects (templates from charts/service-db) under Tilt:
#   <service>-db-credentials   password Job; runs before the users exist
#   <service>-db               users, database, publication (objects without pods)
#   <service>-db-ready         waits until CNPG has created them; let the service depend on this
#   <service>-outbox[-ready]   connector, only with events=True (profiles events/all)
#   any other Job/CronJob      after <service>-db-ready
# From a service's Tiltfile:
#   load('../../infra/tilt/service_db.Tiltfile', 'service_db')
#   rest = service_db('staff', helm('chart', name='staff', namespace='shiftify-dev', values=['chart/values-dev.yaml']))
#   k8s_yaml(rest)     # the service's own objects; let them depend on 'staff-db-ready'

def _is_db(o):
    return o['metadata'].get('labels', {}).get('app.kubernetes.io/component') == 'database'

def _selector(o):
    md = o['metadata']
    return '%s:%s:%s' % (md['name'], o['kind'].lower(), md['namespace'])

KC = 'kubectl --context kind-shiftify '

def service_db(service, rendered, label=None, events=True):
    """Declares the database resources of `service` and returns the remaining objects of `rendered`."""
    label = label or service
    db, rest = [], []
    for o in decode_yaml_stream(rendered):
        (db if _is_db(o) else rest).append(o)
    if not events:
        db = [o for o in db if o['kind'] != 'KafkaConnector']
    k8s_yaml(encode_yaml_stream(db))

    creds, jobs = service + '-db-credentials', []
    groups = {'credentials': [], 'db': [], 'outbox': []}
    for o in db:
        if o['kind'] in ['Job', 'CronJob']:
            if o['metadata']['name'] != creds:
                jobs.append(o)
        elif o['metadata']['name'] == creds:
            groups['credentials'].append(_selector(o))
        elif o['kind'] == 'KafkaConnector':
            groups['outbox'].append(_selector(o))
        else:
            groups['db'].append(_selector(o))

    k8s_resource(workload=creds, objects=groups['credentials'], labels=[label], resource_deps=['namespaces'])
    k8s_resource(new_name=service + '-db', objects=groups['db'], labels=[label],
                 resource_deps=['services-db', creds])
    # Without this a migration's first attempts fail, because the users and the database don't exist yet.
    applied = [KC + '-n %s wait %s/%s --for=jsonpath={.status.applied}=true --timeout=300s' %
               (o['metadata']['namespace'], o['kind'].lower(), o['metadata']['name'])
               for o in db if o['kind'] in ['DatabaseRole', 'Database']]
    local_resource(service + '-db-ready', ' && '.join(applied), labels=[label], resource_deps=[service + '-db'],
                   allow_parallel=True)
    for o in jobs:
        # A CronJob has no pods until its schedule fires, so don't wait for them.
        k8s_resource(workload=o['metadata']['name'], labels=[label], resource_deps=[service + '-db-ready'],
                     pod_readiness='ignore' if o['kind'] == 'CronJob' else 'wait')
    if groups['outbox']:
        k8s_resource(new_name=service + '-outbox', objects=groups['outbox'], labels=[label],
                     resource_deps=[service + '-db-ready', 'kafka-connect'])
        local_resource(service + '-outbox-ready',
                       KC + '-n platform wait kafkaconnector/%s-outbox --for=condition=Ready --timeout=600s' % service,
                       labels=[label], resource_deps=[service + '-outbox'], allow_parallel=True)
    return encode_yaml_stream(rest) if rest else blob('')
