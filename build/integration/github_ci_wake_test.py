"""Signed GitHub CI failure on a seat PR -> one board wake for the owning seat.

Repos, PRs, SHAs, keys and agent identities below are invented. No production data.
"""
import hashlib
import hmac
import json
import os
from pathlib import Path
import subprocess
import urllib.error
import urllib.request

URL = os.environ['AGENTBOARD_URL']
HOOK_BYTES = os.urandom(32).hex().encode()  # Ephemeral, not a hardcoded credential.
REPO = 'fixture/repo'
REPO_ID = 4242
deliveries = 0


def rpc(expression):
    p = subprocess.run([os.environ['AGENTBOARD_BIN'], 'rpc', expression],
                       capture_output=True, text=True, timeout=60)
    assert p.returncode == 0, (p.stdout, p.stderr)
    return p.stdout


def ab(*args, owner):
    env = {k: v for k, v in os.environ.items() if not k.startswith(('PG', 'DATABASE_'))}
    env.update(AGENT_ID=owner, AGENTBOARD_MODEL='fixture-model', AGENTBOARD_HARNESS='claude',
               PATH='/usr/bin:/bin')  # No gh: PR labelling stays a local warning.
    p = subprocess.run([os.environ['AB_BINARY'], '--json', *args], env=env,
                       capture_output=True, text=True, timeout=25)
    assert p.returncode == 0, (args, p.stdout, p.stderr)
    return json.loads(p.stdout)


def hook(event, payload, delivery=None):
    global deliveries
    deliveries += 1
    body = json.dumps(payload).encode()
    digest = hmac.new(HOOK_BYTES, body, hashlib.sha256).hexdigest()
    req = urllib.request.Request(URL + '/api/v1/hooks/github', data=body, method='POST',
        headers={'Content-Type': 'application/json', 'X-Github-Event': event,
                 'X-GitHub-Delivery': delivery or f'delivery-{deliveries}',
                 'X-Hub-Signature-256': 'sha256=' + digest})
    try:
        with urllib.request.urlopen(req, timeout=10) as response:
            return response.status, json.load(response)
    except urllib.error.HTTPError as error:
        return error.code, json.load(error)


def pr(number, base_repo_id=REPO_ID):
    return dict(number=number, base=dict(ref='main', repo=dict(id=base_repo_id)))


def check_run(number, sha, conclusion='failure', prs=None, name='lint'):
    return dict(action='completed', repository=dict(full_name=REPO, id=REPO_ID),
        check_run=dict(name=name, conclusion=conclusion, head_sha=sha,
            html_url=f'https://github.com/{REPO}/runs/{number}',
            details_url='https://app.buildbuddy.io/invocation/fixture',
            pull_requests=prs if prs is not None else [pr(number)]))


def labels(number, *names, action='labeled'):
    return dict(action=action, repository=dict(full_name=REPO, id=REPO_ID),
        pull_request=dict(number=number, labels=[dict(name=n) for n in names]))


def inbox(agent):
    return [m for m in ab('msg', 'list', '--to', agent, owner=agent)['messages']
            if m['body'].startswith('CI failed on your PR')]


rpc(':ok = Oban.stop_queue(queue: :delivery_scheduler); :ok = Oban.stop_queue(queue: :delivery_polling); '
    'Application.put_env(:agentboard, :cooperation_enabled, true); '
    'Application.put_env(:agentboard, :workflow_repositories, ["fixture/repo"])')
for agent in ('seat-labelled', 'seat-owner', 'seat-linked', 'seat-coordinator'):
    ab('agent', 'register', owner=agent)
    ab('agent', 'heartbeat', '--status', 'busy', owner=agent)
hook_file = Path(os.environ['TEST_TMPDIR'], 'github-hook-material')
hook_file.write_bytes(HOOK_BYTES)
rpc('Application.put_env(:agentboard, :workflow_webhook_secret_file, ' + json.dumps(str(hook_file)) + ')')

# New events keep the signature gate and repository allowlist.
assert hook('check_run', check_run(1, 'a' * 40) | dict(repository=dict(full_name='foreign/repo')))[0] == 403
assert hook('deployment', {})[0] == 400

# Label route: the seat label wins over the linked assignee and names the PR,
# check and run URL.
ab('task', 'create', '--id', 'owned-task', '--title', 'Labelled PR', '--repo', REPO,
   '--pr', f'https://github.com/{REPO}/pull/11', owner='seat-owner')
ab('task', 'claim', 'owned-task', owner='seat-owner')
assert hook('pull_request', labels(11, 'bug', 'seat:seat-labelled')) == (
    200, {'status': 'recorded', 'seat': 'seat-labelled'})
code, result = hook('check_run', check_run(11, 'a' * 40), delivery='fixed-delivery')
assert code == 202 and result['wakes'][0]['status'] == 'woken', result
[wake] = inbox('seat-labelled')
assert wake['kind'] != 'task_order' and wake.get('task_id') is None, wake
assert inbox('seat-owner') == []
assert f'https://github.com/{REPO}/pull/11' in wake['body'] and 'lint (failure)' in wake['body']
assert 'https://app.buildbuddy.io/invocation/fixture' in wake['body']

# Redelivery and further failures on the same head do not wake again.
assert hook('check_run', check_run(11, 'a' * 40), delivery='fixed-delivery') == (200, {'status': 'duplicate'})
code, result = hook('check_suite', dict(action='completed', repository=dict(full_name=REPO, id=REPO_ID),
    check_suite=dict(conclusion='failure', head_sha='a' * 40, app=dict(name='GitHub Actions'),
                     pull_requests=[pr(11)])))
assert code == 202 and result['wakes'][0]['status'] == 'duplicate', result
assert len(inbox('seat-labelled')) == 1

# A new head that fails wakes again; success and foreign-base PRs never do.
assert hook('check_run', check_run(11, 'b' * 40, conclusion='success')) == (200, {'status': 'ignored'})
assert hook('check_run', check_run(11, 'c' * 40, prs=[pr(11, base_repo_id=1)])) == (200, {'status': 'ignored'})
# A PR-branch run wakes the seat without a default-branch cue (no GitHub read).
code, result = hook('workflow_run', dict(action='completed',
    repository=dict(full_name=REPO, id=REPO_ID, default_branch='main'),
    workflow_run=dict(id=77, name='CI', conclusion='timed_out', head_sha='d' * 40, head_branch='seat-branch',
        html_url=f'https://github.com/{REPO}/actions/runs/77', pull_requests=[pr(11)])))
assert code == 202 and result['queued'] is False and result['wakes'][0]['status'] == 'woken', result
# A pull_request run whose head branch is named like the default is still a PR run.
assert hook('workflow_run', dict(action='completed',
    repository=dict(full_name=REPO, id=REPO_ID, default_branch='main'),
    workflow_run=dict(id=78, name='CI', event='pull_request', conclusion='success', head_sha='e' * 40,
        head_branch='main', html_url=f'https://github.com/{REPO}/actions/runs/78', pull_requests=[pr(11)])))[1] == {
    'queued': False, 'reason': 'not_default_branch', 'wakes': []}
assert rpc('IO.puts(Enum.count(Ash.read!(Agentboard.Delivery.WorkflowRun)))').strip().splitlines()[-1] == '0'
woken = inbox('seat-labelled')
assert len(woken) == 2 and any('CI (timed_out)' in m['body'] for m in woken), woken
assert inbox('seat-owner') == []

# Without a label the board task's PR link routes to its current assignee.
ab('task', 'create', '--id', 'linked-task', '--title', 'Linked PR', '--repo', REPO,
   '--pr', f'https://github.com/{REPO}/pull/12', owner='seat-linked')
ab('task', 'claim', 'linked-task', owner='seat-linked')
assert hook('check_run', check_run(12, 'e' * 40))[0] == 202
[wake] = inbox('seat-linked')
assert wake['task_id'] == 'linked-task'

# A label naming an unregistered seat falls back to the link; a suite with no
# run link points at the PR's checks page.
assert hook('pull_request', labels(12, 'seat:7-retired-seat'))[1]['seat'] == '7-retired-seat'
code, result = hook('check_suite', dict(action='completed', repository=dict(full_name=REPO, id=REPO_ID),
    check_suite=dict(conclusion='failure', head_sha='9' * 40, app=dict(name='GitHub Actions'),
                     pull_requests=[pr(12)])))
assert code == 202 and result['wakes'] == [
    {'pr': f'https://github.com/{REPO}/pull/12', 'status': 'woken'}], result
suite_wakes = [m for m in inbox('seat-linked') if f'Run: https://github.com/{REPO}/pull/12/checks.' in m['body']]
assert len(suite_wakes) == 1 and suite_wakes[0]['task_id'] == 'linked-task', suite_wakes

# Removing the seat label routes the same PR's next failing head to the
# linked assignee; unknown PRs stay unrouted.
assert hook('pull_request', labels(11, 'bug', action='unlabeled'))[1]['seat'] is None
assert hook('check_run', check_run(11, '8' * 40))[0] == 202
[wake] = inbox('seat-owner')
assert wake['kind'] == 'task_order' and wake['task_id'] == 'owned-task', wake
assert len(inbox('seat-labelled')) == 2
code, result = hook('check_run', check_run(13, 'f' * 40))
assert code == 202 and result['wakes'][0]['status'] == 'unrouted', result
assert inbox('seat-coordinator') == []

# Cooperation off is the rollback switch: no wake is sent or recorded.
rpc('Application.put_env(:agentboard, :cooperation_enabled, false)')
code, result = hook('check_run', check_run(12, '1' * 40))
assert result['wakes'][0]['status'] == 'cooperation_disabled', result
assert len(inbox('seat-linked')) == 2

print('Signed CI failures woke the labelled or linked seat once per PR head')
