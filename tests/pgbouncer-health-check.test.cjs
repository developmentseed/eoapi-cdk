const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');

const script = path.resolve(__dirname, '../lib/database/lambda/pgbouncer-health-check/health-check.sh');

function runHealthCheck(options = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'pgbouncer-health-'));
  try {
    const fake = (name, body) => {
      fs.writeFileSync(path.join(dir, name), `#!/bin/bash\n${body}\n`, { mode: 0o755 });
    };
    fake('cloud-init', `
      [ "$*" = 'status --wait' ] || exit 99
      echo "${options.status ?? 'status: done'}"
      echo 'sensitive-cloud-init-data' >&2
      exit ${options.exitCode ?? 0}`);
    fake('timeout', `
      if [ "$1" = 8m ]; then
        ${options.timeout ? 'exit 124' : 'shift; exec "$@"'}
      fi
      [ "$1" = 10 ] || exit 99
      exit 0`);
    fake('systemctl', `
      if [ "$1" = is-active ] && [ "$2" = --quiet ]; then
        exit ${options.serviceFailure ? 1 : 0}
      fi
      echo 'pgbouncer service status'
      exit 0`);
    fake('journalctl', 'exit 0');
    fake('ss', "echo 'LISTEN 0 128 0.0.0.0:5432 0.0.0.0:* users:((\"pgbouncer\",pid=1))'");
    fake('pgrep', 'exit 1');

    return spawnSync('/bin/bash', [script], {
      encoding: 'utf8',
      env: { ...process.env, PATH: `${dir}:/usr/bin:/bin` },
      timeout: 5000,
    });
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

test('confirmed completion reaches the service, listening port and TCP checks', () => {
  const result = runHealthCheck();
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /Cloud-init has completed/);
  assert.match(result.stdout, /PgBouncer service is active/);
  assert.match(result.stdout, /PgBouncer is listening on port 5432/);
  assert.match(result.stdout, /TCP connection to localhost:5432 successful/);
  assert.doesNotMatch(result.stdout + result.stderr, /sensitive-cloud-init-data/);
});

for (const exitCode of [1, 2]) {
  test(`cloud-init exit ${exitCode} fails before readiness checks without leaking output`, () => {
    const result = runHealthCheck({ status: 'sensitive-cloud-init-data', exitCode });
    assert.equal(result.status, 1);
    assert.match(result.stderr, new RegExp(`BOOTSTRAP FAILURE:.*exit ${exitCode}`));
    assert.doesNotMatch(result.stdout + result.stderr, /sensitive-cloud-init-data|CRITICAL: PgBouncer/);
  });
}

test('cloud-init progress output is accepted when the final status is done', () => {
  const result = runHealthCheck({ status: '...\n...status: done' });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /TCP connection to localhost:5432 successful/);
});

test('bootstrap timeout fails before readiness checks', () => {
  const result = runHealthCheck({ timeout: true });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /BOOTSTRAP TIMEOUT:.*8 minutes/);
  assert.doesNotMatch(result.stdout, /CRITICAL: PgBouncer/);
});

for (const status of ['status: disabled', 'status: error', 'status: running', '']) {
  test(`unconfirmed cloud-init status ${JSON.stringify(status)} fails closed`, () => {
    const result = runHealthCheck({ status });
    assert.equal(result.status, 1);
    assert.match(result.stderr, /BOOTSTRAP FAILURE:.*did not confirm/);
    assert.doesNotMatch(result.stdout, /CRITICAL: PgBouncer/);
  });
}

test('service failure has a distinct readiness error', () => {
  const result = runHealthCheck({ serviceFailure: true });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /FAILURE: PgBouncer service is NOT active/);
  assert.doesNotMatch(result.stderr, /BOOTSTRAP/);
  assert.doesNotMatch(result.stdout + result.stderr, /sensitive-cloud-init-data|cloud-init-output\.log/);
});
