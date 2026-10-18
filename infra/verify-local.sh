#!/usr/bin/env bash
# Check that the netscope ECS service is really running on the local Floci emulator.
# Usage: bash infra/verify-local.sh
set -uo pipefail

source "$(dirname "$0")/floci-env.sh" > /dev/null

CLUSTER=netscope-local
SERVICE=netscope-local
LOG_GROUP=/ecs/netscope-local
IMAGE="${IMAGE:-ghcr.io/shail-xx/netscope:0.1.1}"
WAIT_SECONDS="${WAIT_SECONDS:-120}"
failures=0

pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; failures=$((failures + 1)); }

account=$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo "unreachable")
if [ "$account" != "000000000000" ]; then
  echo "STOP: the account is '$account', expected 000000000000 (Floci). Nothing was checked."
  exit 1
fi
pass "talking to Floci (account 000000000000)"

echo "waiting up to ${WAIT_SECONDS} s for the service to run a task..."
running=0
for _ in $(seq 1 $((WAIT_SECONDS / 2))); do
  running=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
    --query 'services[0].runningCount' --output text 2>/dev/null || echo 0)
  [ "$running" = "1" ] && break
  sleep 2
done
summary=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].[status,desiredCount,runningCount,pendingCount]' --output text 2>/dev/null)
echo "service (status desired running pending): $summary"
[ "$running" = "1" ] && pass "service has 1 running task" || fail "service never reached 1 running task"

task=$(aws ecs list-tasks --cluster "$CLUSTER" --query 'taskArns[0]' --output text 2>/dev/null)
if [ -n "$task" ] && [ "$task" != "None" ]; then
  echo "task (lastStatus healthStatus launchType): $(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task" \
    --query 'tasks[0].[lastStatus,healthStatus,launchType]' --output text 2>/dev/null)"
else
  fail "no task found"
fi

cid=$(docker ps -q --filter "ancestor=$IMAGE" | head -1)
if [ -z "$cid" ]; then
  fail "no container is running the image $IMAGE"
  docker ps --format '  {{.Names}}  {{.Image}}'
else
  pass "container $cid is running $IMAGE"
  hostport=$(docker port "$cid" 8000/tcp 2>/dev/null | head -1 | sed 's/.*://')
  if [ -n "$hostport" ]; then
    base="http://127.0.0.1:$hostport"
  else
    ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$cid" | awk '{print $1}')
    base="http://$ip:8000"
  fi
  echo "reaching the container at $base"

  curl -sf --max-time 5 "$base/healthz" > /dev/null && pass "/healthz answers" || fail "/healthz does not answer"
  curl -sf --max-time 5 "$base/readyz" > /dev/null && pass "/readyz is ready" || fail "/readyz is not ready yet"
  curl -sf --max-time 5 "$base/metrics" | grep -q netscope_requests_total && pass "/metrics has netscope_requests_total" || fail "/metrics is missing netscope_requests_total"
  states=$(curl -sf --max-time 5 "$base/api/status" | python3 -c "import sys,json; print(' '.join(t['url'].split('//')[1] + '=' + t['state'] for t in json.load(sys.stdin)['targets']))" 2>/dev/null)
  echo "sites: ${states:-none}"
  [ -n "$states" ] && pass "/api/status lists the sites" || fail "/api/status gave no sites"
fi

echo "recent logs from $LOG_GROUP:"
aws logs tail "$LOG_GROUP" --since 10m 2>/dev/null | head -5 || echo "  (could not read logs)"

echo
if [ "$failures" -eq 0 ]; then echo "ALL CHECKS PASSED"; else echo "$failures CHECK(S) FAILED"; exit 1; fi