#!/bin/bash
set -euo pipefail

echo '=== PGBOUNCER HEALTH CHECK START ==='
echo 'Health check started at:' $(date)
echo ''

# A successful exit alone is insufficient: cloud-init can be disabled.
echo '=== WAITING: Cloud-init completion check ==='
if ! command -v cloud-init >/dev/null 2>&1; then
  echo 'BOOTSTRAP FAILURE: cloud-init is unavailable; completion cannot be confirmed' >&2
  exit 1
fi

# Suppress raw output on failure: it may contain user data. Preserve the exit
# code explicitly because cloud-init reports recoverable errors with a nonzero exit.
if CLOUD_INIT_STATUS=$(timeout 8m cloud-init status --wait 2>/dev/null); then
  # Some cloud-init versions print progress dots while waiting.
  CLOUD_INIT_STATUS=${CLOUD_INIT_STATUS##*$'\n'}
  CLOUD_INIT_STATUS=${CLOUD_INIT_STATUS#"${CLOUD_INIT_STATUS%%[!.]*}"}
  if [ "$CLOUD_INIT_STATUS" != 'status: done' ]; then
    echo 'BOOTSTRAP FAILURE: cloud-init did not confirm successful completion' >&2
    exit 1
  fi
  echo 'SUCCESS: Cloud-init has completed'
else
  CLOUD_INIT_EXIT=$?
  if [ "$CLOUD_INIT_EXIT" -eq 124 ]; then
    echo 'BOOTSTRAP TIMEOUT: cloud-init did not complete within 8 minutes' >&2
  else
    echo "BOOTSTRAP FAILURE: cloud-init reported an error (exit $CLOUD_INIT_EXIT)" >&2
  fi
  exit 1
fi

echo 'Cloud-init wait complete, now checking pgbouncer...'
echo ''

# Critical check: Verify pgbouncer service is active
echo '=== CRITICAL: PgBouncer service status ==='
if systemctl is-active --quiet pgbouncer; then
  echo 'SUCCESS: PgBouncer service is active'
  systemctl status pgbouncer --no-pager --lines=5
else
  echo 'FAILURE: PgBouncer service is NOT active' >&2
  echo 'Service status:'
  systemctl status pgbouncer --no-pager --lines=10 || echo 'Could not get service status'
  echo 'Service is-active result:' $(systemctl is-active pgbouncer)
  echo 'Service is-enabled result:' $(systemctl is-enabled pgbouncer)
  echo 'Last 20 lines of pgbouncer systemd logs:'
  journalctl -u pgbouncer --no-pager -n 20 || echo 'Could not get pgbouncer logs'
  exit 1
fi

# Critical check: Verify pgbouncer is listening on port 5432
echo '=== CRITICAL: Network listening check ==='
if ss -tlnp | grep -q ':5432.*pgbouncer' || netstat -tlnp 2>/dev/null | grep -q ':5432.*pgbouncer'; then
  echo 'SUCCESS: PgBouncer is listening on port 5432'
  ss -tlnp | grep :5432 | head -3 2>/dev/null || netstat -tlnp 2>/dev/null | grep :5432 | head -3
else
  echo 'FAILURE: PgBouncer is NOT listening on port 5432' >&2
  echo 'All processes listening on 5432:'
  ss -tlnp | grep :5432 2>/dev/null || netstat -tlnp 2>/dev/null | grep :5432 || echo 'No processes listening on port 5432'
  echo 'All pgbouncer processes:'
  ps aux | grep pgbouncer | grep -v grep || echo 'No pgbouncer processes running'
  exit 1
fi

# Critical check: Test TCP connection to pgbouncer
echo '=== CRITICAL: Connection test ==='
if timeout 10 bash -c "</dev/tcp/localhost/5432"; then
  echo 'SUCCESS: TCP connection to localhost:5432 successful'
else
  echo 'FAILURE: TCP connection to localhost:5432 failed' >&2
  echo 'Connection test failed - pgbouncer may not be responding'
  exit 1
fi

# Detailed diagnostics (only if basic checks pass)
echo '=== DIAGNOSTICS: Additional information ==='
echo 'System uptime:' $(uptime)

# Check pgbouncer configuration
if [ -f /etc/pgbouncer/pgbouncer.ini ]; then
  echo 'PgBouncer config exists:'
  ls -la /etc/pgbouncer/pgbouncer.ini
  echo 'Key config settings:'
  grep -E '^(listen_|pool_mode|max_|default_pool_size)' /etc/pgbouncer/pgbouncer.ini | head -10
else
  echo 'WARNING: PgBouncer config not found'
fi

# Check pgbouncer logs for recent activity
if [ -f /var/log/pgbouncer/pgbouncer.log ]; then
  echo 'Recent pgbouncer log entries (last 10 lines):'
  tail -n 10 /var/log/pgbouncer/pgbouncer.log
else
  echo 'PgBouncer log not found'
fi

# Check if setup is still running (should be done by now)
if pgrep -af cloud-init > /dev/null || pgrep -af 'pgbouncer.*setup' > /dev/null; then
  echo 'WARNING: Setup processes still running - this may indicate setup incomplete'
  ps aux | grep -E '(cloud-init|setup)' | grep -v grep || true
fi

echo '=== SUCCESS: All critical checks passed ==='
echo 'PgBouncer is running and accessible on port 5432'
echo 'Health check completed at:' $(date)
