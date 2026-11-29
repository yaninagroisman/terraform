#!/usr/bin/env bash
# End-to-end test of the logging pipeline:
#   weather-app pod -> Fluent Bit -> CloudWatch Logs -> subscription filter -> Lambda -> Make -> Discord
#
# Writes three test lines into the stdout of the weather-app containers (INFO and WARNING from pod 1,
# ERROR from pod 2), then checks every hop it can see from AWS and prints PASS / FAIL per hop.
# Discord is the only thing it cannot see: you check that 2 messages arrived (WARNING, ERROR, no INFO).
#
# Note: the AWS CLI paginates filter-log-events and applies --query per page ("3" then "0"),
# so counts are summed with awk.
#
# Usage (from the Terraform folder, kubeconfig pointing at the cluster):
#   bash scripts/verify-logging.sh
set -uo pipefail

REGION="${REGION:-eu-north-1}"
LG="/aws/eks/infinity-weather-eks/weather-app"
LAMBDA_LG="/aws/lambda/infinity-weather-log-forwarder"
DLQ_NAME="infinity-weather-log-forwarder-dlq"
RUN="pt-$(date +%H%M%S)"            # unique tag of this test run
START_MS=$(( $(date +%s) * 1000 ))
FAILS=0

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; FAILS=$((FAILS + 1)); }
info() { printf '        %s\n' "$*"; }

echo "== 1. Weather App pods"
mapfile -t PODS < <(kubectl get pods -n weather -l app=weather-app \
  --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
if [ "${#PODS[@]}" -ge 1 ]; then pass "${#PODS[@]} running pod(s): ${PODS[*]}"; else fail "no running weather-app pods"; exit 1; fi
POD1="${PODS[0]}"; POD2="${PODS[1]:-${PODS[0]}}"

echo "== 2. Fluent Bit DaemonSet"
READY=$(kubectl get ds -n logging -o jsonpath='{.items[0].status.numberReady}/{.items[0].status.desiredNumberScheduled}' 2>/dev/null)
if [ -n "$READY" ] && [ "${READY%/*}" = "${READY#*/}" ] && [ "${READY%/*}" != "0" ]; then pass "ready $READY"; else fail "DaemonSet not ready: '${READY:-missing}'"; fi
ENVS=$(kubectl get pod -n logging -l app.kubernetes.io/name=aws-for-fluent-bit -o jsonpath='{.items[0].spec.containers[0].env[*].name}' 2>/dev/null)
if [[ "$ENVS" == *AWS_CONTAINER_CREDENTIALS_FULL_URI* ]]; then pass "Pod Identity credentials injected"; else fail "no Pod Identity env vars (restart the DaemonSet)"; fi
ERRS=$(kubectl logs -n logging -l app.kubernetes.io/name=aws-for-fluent-bit --since=15m 2>/dev/null | grep -c -E '\[error\]|AccessDenied' || true)
if [ "${ERRS:-0}" = "0" ]; then pass "no errors in Fluent Bit logs (15 min)"; else fail "$ERRS error line(s) in Fluent Bit logs"; fi

echo "== 3. Writing test lines (tag $RUN)"
say() {  # say <pod> <LEVEL> <text>  -> gunicorn-style line in the container stdout
  local ts; ts=$(date -u '+%Y-%m-%d %H:%M:%S +0000')
  kubectl exec -n weather "$1" -- sh -c "echo '[$ts] [1] [$2] $3' > /proc/1/fd/1"
}
say "$POD1" INFO    "$RUN info from pod1, must NOT reach Discord" && info "INFO    -> $POD1"
say "$POD1" WARNING "$RUN warning from pod1"                      && info "WARNING -> $POD1"
say "$POD2" ERROR   "$RUN error from pod2"                        && info "ERROR   -> $POD2"

echo "== 4. CloudWatch Logs (waiting up to 2 min for 3 lines)"
COUNT=0
for _ in $(seq 1 24); do
  COUNT=$(aws logs filter-log-events --region "$REGION" --log-group-name "$LG" --start-time "$START_MS" \
    --filter-pattern "\"$RUN\"" --query 'length(events)' --output text 2>/dev/null | awk '{s+=$1} END {print s+0}')
  [ "$COUNT" -ge 3 ] 2>/dev/null && break
  sleep 5
done
if [ "$COUNT" -ge 3 ] 2>/dev/null; then pass "all 3 test lines are in $LG"; else fail "only ${COUNT:-0}/3 test lines in CloudWatch"; fi
STREAMS=$(aws logs filter-log-events --region "$REGION" --log-group-name "$LG" --start-time "$START_MS" \
  --filter-pattern "\"$RUN\"" --query 'events[].logStreamName' --output text 2>/dev/null | tr '\t' '\n' | sort -u)
info "streams: $(echo "$STREAMS" | tr '\n' ' ')"
if [ "$POD1" != "$POD2" ]; then
  N=$(echo "$STREAMS" | grep -c . || true)
  if [ "$N" -ge 2 ]; then pass "lines from both pods arrived (one stream per pod)"; else fail "lines from only $N pod stream(s)"; fi
fi

echo "== 5. Subscription filter + Lambda (waiting up to 2 min)"
FWD=0; FAILED=0
for _ in $(seq 1 24); do
  LINES=$(aws logs filter-log-events --region "$REGION" --log-group-name "$LAMBDA_LG" --start-time "$START_MS" \
    --filter-pattern '"forwarded="' --query 'events[].message' --output text 2>/dev/null)
  FWD=$(echo "$LINES" | grep -o 'forwarded=[0-9]*' | awk -F= '{s+=$2} END {print s+0}')
  FAILED=$(echo "$LINES" | grep -o 'failed=[0-9]*' | awk -F= '{s+=$2} END {print s+0}')
  [ "${FWD:-0}" -ge 2 ] && break
  sleep 5
done
if [ "${FWD:-0}" -ge 2 ]; then pass "Lambda forwarded ${FWD} line(s) to Make"; else fail "Lambda forwarded ${FWD:-0} line(s), expected 2 (INFO must not count)"; fi
if [ "${FAILED:-0}" = "0" ]; then pass "no failed deliveries"; else fail "${FAILED} failed delivery(ies), see $LAMBDA_LG"; fi
LERR=$(aws logs filter-log-events --region "$REGION" --log-group-name "$LAMBDA_LG" --start-time "$START_MS" \
  --filter-pattern '?ERROR ?Traceback' --query 'length(events)' --output text 2>/dev/null | awk '{s+=$1} END {print s+0}')
if [ "${LERR:-0}" = "0" ]; then pass "no errors in Lambda logs"; else fail "$LERR error line(s) in Lambda logs"; fi

echo "== 6. Dead-letter queue and alarms"
DLQ_URL=$(aws sqs get-queue-url --region "$REGION" --queue-name "$DLQ_NAME" --query QueueUrl --output text 2>/dev/null)
DLQ_N=$(aws sqs get-queue-attributes --region "$REGION" --queue-url "$DLQ_URL" \
  --attribute-names ApproximateNumberOfMessages --query 'Attributes.ApproximateNumberOfMessages' --output text 2>/dev/null)
if [ "$DLQ_N" = "0" ]; then pass "DLQ is empty"; else fail "DLQ has ${DLQ_N:-?} message(s)"; fi
aws cloudwatch describe-alarms --region "$REGION" --alarm-name-prefix infinity-weather \
  --query 'MetricAlarms[].[StateValue,AlarmName]' --output text 2>/dev/null | sed 's/^/        /'

echo
if [ "$FAILS" -eq 0 ]; then
  printf '\033[32mAll AWS-side checks passed.\033[0m\n'
else
  printf '\033[31m%d check(s) failed.\033[0m\n' "$FAILS"
fi
echo "Now check Discord: exactly 2 new messages with tag $RUN (WARNING from pod1, ERROR from pod2), no INFO."
echo "In Make History the two runs should show 3 operations."
