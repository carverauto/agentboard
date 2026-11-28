"""Signed outbound webhooks (#153) at the packaged HTTP, Oban and PostgreSQL boundaries.

All actors, targets and keys are invented fixtures. Signing keys are generated
per run in TEST_TMPDIR using the Kubernetes Secret projected layout; nothing
secret is committed. The outbound queue stays paused; dispatch is driven through
the production ledger with an injected resolver/transport boundary, so no real
network destination is contacted and production address validation is unchanged.
"""
import hashlib
import hmac
import json
import os
from pathlib import Path
import subprocess
import time
import urllib.error
import urllib.request

URL = os.environ['AGENTBOARD_URL'].rstrip('/')
CAPTAIN = 'fixture-webhook-captain-capability-0123456789'
OWNER = 'webhook-owner'
OTHER = 'webhook-other'
COORDINATOR = 'webhook-coordinator'
MODEL = 'webhook-fixture'
TOKENS = {}
SECRETS = [CAPTAIN]
TMP = Path(os.environ['TEST_TMPDIR'])
KEYS = TMP / 'webhook-keys'
KEY = os.urandom(32).hex()
SECRETS.append(KEY)
SENSITIVE = 'ghp_fixtureSensitiveQuestionText0123456789 private narrative'


def sql(statement):
    result = subprocess.run([os.environ['FIXTURE_PSQL'], '-XqAt', '-v', 'ON_ERROR_STOP=1',
                             '-c', statement], capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, ('Fixture SQL failed', result.stderr)
    return result.stdout.strip()


def rpc(expression):
    wrapped = 'value = (' + expression + '); IO.puts("WEBHOOK_RESULT:" <> Jason.encode!(value))'
    result = subprocess.run([os.environ['AGENTBOARD_BIN'], 'rpc', wrapped],
                            capture_output=True, text=True, timeout=60)
    assert result.returncode == 0, ('Fixture RPC failed', result.stdout, result.stderr)
    for line in result.stdout.splitlines():
        if line.startswith('WEBHOOK_RESULT:'):
            return json.loads(line.split(':', 1)[1])
    raise AssertionError(('Missing fixture RPC result', result.stdout, result.stderr))


def api(path, data=None, *, actor=OWNER, captain=False, status=200, method=None):
    headers = {'Content-Type': 'application/json', 'X-Agentboard-Agent': actor,
               'X-Agentboard-Model': MODEL, 'X-Agentboard-Harness': 'claude'}
    if TOKENS.get(actor):
        headers['Authorization'] = 'Bearer ' + TOKENS[actor]
    if captain:
        headers['Authorization'] = 'Bearer ' + CAPTAIN
        headers['X-Agentboard-Captain-Token'] = CAPTAIN
    request = urllib.request.Request(URL + '/api/v1/' + path,
        data=None if data is None else json.dumps(data).encode(), headers=headers, method=method)
    try:
        response = urllib.request.urlopen(request, timeout=30)
    except urllib.error.HTTPError as error:
        response = error
    with response:
        encoded = response.read()
        assert all(secret not in encoded.decode() for secret in SECRETS), 'Secret leaked in response'
        expected = status if isinstance(status, tuple) else (status,)
        assert response.status in expected, (path, response.status, encoded[:500])
        return json.loads(encoded) if encoded else None


def configure(*, enabled=True, paused=True, url='https://hooks.example.com/agentboard', key_id='k1',
              events=('decision.created', 'decision.answered', 'decision.escalated')):
    manifest = TMP / 'webhook-targets.json'
    manifest.write_text(json.dumps({'targets': [
        {'id': 'coordinator', 'url': url, 'events': list(events), 'key_id': key_id,
         'secret_file': str(KEYS / 'coordinator')},
        {'id': 'escaped', 'url': 'https://hooks2.example.com/x', 'events': ['decision.created'],
         'key_id': 'k1', 'secret_file': str(KEYS / 'escaped')}]}))
    # Changed bytes must change the cached file identity even within one second.
    os.utime(manifest, ns=(time.time_ns(), time.time_ns()))
    return rpc('Application.put_env(:agentboard, :outbound_webhooks, enabled: %s, paused: %s, '
               'targets_file: %s, secrets_dir: %s); true'
               % (str(enabled).lower(), str(paused).lower(), json.dumps(str(manifest)), json.dumps(str(KEYS))))


def install_keys():
    stamp = KEYS / '..2026_11_28_00_00_00.000000001'
    stamp.mkdir(parents=True)
    (stamp / 'coordinator').write_text(KEY + '\n')
    os.chmod(stamp / 'coordinator', 0o440)
    os.symlink('..2026_11_28_00_00_00.000000001', KEYS / '..data')
    os.symlink('..data/coordinator', KEYS / 'coordinator')
    outside = TMP / 'outside-key'
    outside.write_text(KEY)
    os.symlink(str(outside), KEYS / 'escaped')


def task(suffix):
    identifier = 'webhook-' + suffix
    api('tasks', {'id': identifier, 'title': 'Synthetic webhook ' + suffix, 'repo': 'fixture/webhooks'})
    api('tasks/' + identifier + '/claim', {})
    return identifier


def request(task_id, *, kind='merge', key=None):
    data = {'task': task_id, 'question': 'CAPTAIN-ONLY ' + SENSITIVE, 'findings': SENSITIVE,
            'options': ['Approve', 'Defer'], 'kind': kind}
    if key:
        data['request_key'] = key
    return api('decisions', data)['decision']


def deliveries(event_type=None, decision=None):
    rows = sql("SELECT coalesce(json_agg(json_build_object('id', d.id, 'state', d.state, 'reason', d.reason, "
               "'attempts', d.attempts_used, 'target', d.target_id, 'type', e.type, 'event', e.id, "
               "'source', e.source_id, 'body', convert_from(e.body, 'UTF8')) ORDER BY d.created_at, d.target_id), '[]') "
               "FROM outbound_webhook_deliveries d JOIN outbound_webhook_events e ON e.id=d.event_id"
               + (" WHERE e.type='%s'" % event_type if event_type else ''))
    rows = json.loads(rows)
    return [r for r in rows if decision is None or json.loads(r['body'])['refs'].get('decision_id') == decision]


def dispatch(delivery_id, status=200, crash=False):
    result = 'raise "fixture transport crash"' if crash else '{:ok, %d, []}' % status
    return rpc('Agentboard.OutboundWebhooks.dispatch(%s, fn uri, addr, headers, body, _timeout -> '
               ':persistent_term.put(:webhook_fixture_capture, %%{"host" => uri.host, "path" => uri.path, '
               '"address" => Tuple.to_list(addr), "headers" => Map.new(headers), "body" => body}); %s end)'
               % (json.dumps(delivery_id), result))


def captured():
    return rpc(':persistent_term.get(:webhook_fixture_capture)')


def due(delivery_id):
    sql("UPDATE outbound_webhook_deliveries SET next_eligible_at=now() - interval '1 second' WHERE id='%s'" % delivery_id)


def test_default_off():
    configure(enabled=False)
    before = sql('SELECT count(*) FROM outbound_webhook_events')
    request(task('off'))
    assert sql('SELECT count(*) FROM outbound_webhook_events') == before, 'Disabled board captured an event'


def test_capture_and_payload():
    configure()
    readiness = api('settings/outbound-webhooks', captain=True)
    assert readiness['enabled'] and readiness['paused'] and readiness['status'] == 'ready'
    signing = {t['id']: t['signing'] for t in readiness['targets']}
    assert signing == {'coordinator': 'ready', 'escaped': 'signing_unavailable'}, signing
    assert 'hooks.example.com' not in json.dumps(readiness) and str(KEYS) not in json.dumps(readiness)
    assert readiness['unsupported_events'] == ['pr.merged', 'pr.conflicted', 'ci.failed_on_main', 'coordinator.missed']

    task_id = task('created')
    decision = request(task_id, key='retry-1')
    again = request(task_id, key='retry-1')
    assert again['id'] == decision['id']
    rows = deliveries('decision.created', decision['id'])
    assert sorted(r['target'] for r in rows) == ['coordinator', 'escaped'], rows
    assert len({r['event'] for r in rows}) == 1, 'Targets must share one logical event'
    body = json.loads(rows[0]['body'])
    assert list(body) == ['schema_version', 'id', 'type', 'occurred_at', 'source', 'refs', 'summary', 'links']
    assert body['source'] == {'kind': 'decision', 'id': decision['id'], 'version': body['source']['version']}
    assert body['refs'] == {'agent_id': OWNER, 'decision_id': decision['id'], 'decision_kind': 'merge', 'task_id': task_id}
    assert body['summary'] == 'Captain merge decision requested'
    assert 'ghp_' not in rows[0]['body'] and 'private narrative' not in rows[0]['body'] and 'CAPTAIN-ONLY' not in rows[0]['body']
    jobs = sql("SELECT count(*) FROM oban_jobs WHERE queue='outbound_webhooks' AND args->>'id' IN (%s)"
               % ','.join("'%s'" % r['id'] for r in rows))
    assert jobs == '2', jobs
    return task_id, decision, rows


def test_captain_only_reads(rows):
    for actor in (OWNER, OTHER):
        api('outbound-webhooks/deliveries', actor=actor, status=(403))
        api('settings/outbound-webhooks', actor=actor, status=403)
        api('outbound-webhooks/replay', {'ids': [rows[0]['id']], 'reason': 'x'}, actor=actor, status=403)
    page = api('outbound-webhooks/deliveries?state=pending&limit=1', captain=True)
    assert len(page['deliveries']) == 1 and page['next_cursor'], page
    second = api('outbound-webhooks/deliveries?state=pending&limit=1&cursor=' + page['next_cursor'], captain=True)
    assert second['deliveries'][0]['id'] != page['deliveries'][0]['id']
    assert 'body' not in page['deliveries'][0] and SENSITIVE not in json.dumps(page)
    # Reads are non-consuming.
    assert deliveries()[0]['state'] == 'pending'


def test_signed_delivery(rows):
    target = next(r for r in rows if r['target'] == 'coordinator')
    escaped = next(r for r in rows if r['target'] == 'escaped')
    assert dispatch(target['id']) == 'paused'
    configure(paused=False)
    rpc('Application.put_env(:agentboard, :outbound_webhook_resolver, fn _ -> {:ok, [{10, 0, 0, 7}]} end); true')
    assert dispatch(target['id']) == 'parked', 'Private resolution must fail closed'
    assert deliveries()[0]['attempts'] == 0
    sql("UPDATE outbound_webhook_deliveries SET state='pending', reason=NULL WHERE id='%s'" % target['id'])
    rpc('Application.put_env(:agentboard, :outbound_webhook_resolver, fn _ -> {:ok, [{93, 184, 215, 14}]} end); true')
    assert dispatch(escaped['id']) == 'signing_unavailable'
    state = [r for r in deliveries() if r['id'] == escaped['id']][0]
    assert state['attempts'] == 0 and state['reason'] == 'signing_unavailable'

    assert dispatch(target['id'], status=503) == 'retry_wait'
    first = captured()
    due(target['id'])
    assert dispatch(target['id'], status=204) == 'delivered'
    second = captured()
    assert second['body'] == first['body'] == target['body'], 'Retries must send identical bytes'
    assert second['host'] == 'hooks.example.com' and second['address'] == [93, 184, 215, 14]
    headers = second['headers']
    assert headers['idempotency-key'] == 'agentboard:event:' + target['event'] == first['headers']['idempotency-key']
    assert headers['agentboard-event-id'] == target['event'] and headers['agentboard-key-id'] == 'k1'
    # Independent Stripe-style receiver check: HMAC over '<t>.<raw body>'.
    parts = dict(item.split('=', 1) for item in headers['agentboard-signature'].split(','))
    expected = hmac.new(KEY.encode(), (parts['t'] + '.').encode() + second['body'].encode(),
                        hashlib.sha256).hexdigest()
    assert json.loads(second['body'])['id'] == headers['agentboard-event-id']
    assert hmac.compare_digest(parts['v1'], expected) and abs(int(parts['t']) - time.time()) < 300
    attempts = api('outbound-webhooks/deliveries/%s/attempts' % target['id'], captain=True)['attempts']
    assert [a['outcome'] for a in attempts] == ['retryable', 'accepted'] and attempts[0]['http_status'] == 503
    assert KEY not in json.dumps(attempts)
    assert dispatch(target['id']) == 'terminal'


def test_budget_and_replay(task_id, decision):
    api('decisions/' + decision['id'] + '/answer', {'answer': 'Approve'}, captain=True, actor=COORDINATOR)
    answered = [r for r in deliveries('decision.answered', decision['id']) if r['target'] == 'coordinator']
    assert len(answered) == 1 and json.loads(answered[0]['body'])['summary'] == 'Captain decision answered'
    delivery = answered[0]['id']

    # Ten admitted sends; a permanent-looking 500 on the tenth exhausts the budget.
    sql("UPDATE outbound_webhook_deliveries SET attempts_used=9 WHERE id='%s'" % delivery)
    assert dispatch(delivery, status=500) == 'dead_letter'
    assert [r for r in deliveries() if r['id'] == delivery][0]['reason'] == 'exhausted'
    assert dispatch(delivery) == 'terminal', 'Dead letters never send without replay'

    replay = api('outbound-webhooks/replay', {'ids': [delivery], 'reason': 'fixture replay'}, captain=True)
    assert replay['replayed'][0]['replay_generation'] == 1
    row = [r for r in deliveries() if r['id'] == delivery][0]
    assert row['state'] == 'pending' and row['attempts'] == 0 and row['event'] == answered[0]['event']

    # A 2xx on the final admitted attempt wins over exhaustion.
    sql("UPDATE outbound_webhook_deliveries SET attempts_used=9 WHERE id='%s'" % delivery)
    assert dispatch(delivery, status=200) == 'delivered'
    assert captured()['body'] == answered[0]['body'], 'Replay must preserve event bytes'
    api('outbound-webhooks/replay', {'ids': [delivery], 'reason': 'x'}, captain=True, status=409)


def test_lease_loss_and_revision(decision_task):
    decision = request(decision_task('lease'), kind='scope')
    delivery = [r for r in deliveries('decision.created', decision['id']) if r['target'] == 'coordinator'][0]['id']
    try:
        dispatch(delivery, crash=True)
    except AssertionError:
        pass
    row = [r for r in deliveries() if r['id'] == delivery][0]
    assert row['state'] == 'sending' and row['attempts'] == 1, row
    sql("UPDATE outbound_webhook_deliveries SET lease_expires_at=now() - interval '1 second' WHERE id='%s'" % delivery)
    rpc('Agentboard.OutboundWebhooks.sweep()')
    row = [r for r in deliveries() if r['id'] == delivery][0]
    assert row['state'] == 'retry_wait' and row['reason'] == 'outcome_unknown' and row['attempts'] == 1, row
    outcomes = sql("SELECT string_agg(outcome, ',' ORDER BY sequence) FROM outbound_webhook_attempts WHERE delivery_id='%s'" % delivery)
    assert outcomes == 'outcome_unknown', outcomes

    # Changed destination revision parks old pending work instead of following it.
    configure(paused=False, url='https://hooks-new.example.com/agentboard')
    assert dispatch(delivery) == 'parked'
    row = [r for r in deliveries() if r['id'] == delivery][0]
    assert row['reason'] == 'configuration_changed' and row['attempts'] == 1
    api('outbound-webhooks/replay', {'ids': [delivery], 'reason': 'bind new revision'}, captain=True)
    assert dispatch(delivery, status=202) == 'delivered'
    assert captured()['host'] == 'hooks-new.example.com'


def test_rollback():
    configure()
    count = sql('SELECT count(*) FROM outbound_webhook_events')
    # Missing task rejects inside the source transaction: nothing is captured.
    api('decisions', {'task': 'webhook-missing', 'question': 'q', 'findings': '', 'options': ['a'], 'kind': 'scope'},
        status=(404, 409, 422))
    assert sql('SELECT count(*) FROM outbound_webhook_events') == count


def main():
    assert os.environ.get('PGSSLMODE') == 'verify-full'
    rpc('Application.put_env(:agentboard, :captain_token, %s); true' % json.dumps(CAPTAIN))
    rpc('Application.put_env(:agentboard, :agent_auth_mode, "off"); true')
    rpc('Application.put_env(:agentboard, :coordinator_id, %s); true' % json.dumps(COORDINATOR))
    rpc('Oban.pause_queue(queue: :outbound_webhooks); true')
    for actor, scope in ((OWNER, 'agent'), (OTHER, 'agent'), (COORDINATOR, 'coordinator_runner')):
        api('agents/register', {'name': actor}, actor=actor)
        issued = api('agents/' + actor + '/tokens/issue', {'scope': scope}, captain=True)
        TOKENS[actor] = issued['token']
        SECRETS.append(issued['token'])
    assert api('meta')['schema_version'] == api('meta')['required_schema_version'] == 49
    install_keys()
    test_default_off()
    task_id, decision, rows = test_capture_and_payload()
    test_captain_only_reads(rows)
    test_signed_delivery(rows)
    test_budget_and_replay(task_id, decision)
    test_lease_loss_and_revision(task)
    test_rollback()
    print('PASS outbound webhooks')


if __name__ == '__main__':
    main()
