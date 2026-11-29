"""Forward WARNING/ERROR log lines of the Weather App to the Make webhook (-> Discord).

Pipeline: EKS -> Fluent Bit -> CloudWatch Logs -> subscription filter -> THIS Lambda -> Make -> Discord

Two kinds of events reach this function:
  1. CloudWatch Logs subscription events ({"awslogs": {"data": <base64 gzip JSON>}}),
     invoked asynchronously by CloudWatch Logs.
  2. SQS events from the dead-letter queue, only while DLQ replay is enabled
     (Terraform variable log_forwarder_replay_enabled = true).

Payload sent to Make (one HTTP POST per log line, the format the Make scenario expects):
  {"application": "...", "namespace": "...", "pod": "...", "raw_log": "..."}

Delivery semantics: at-least-once. A line that cannot be delivered after retries is written to the
DLQ instead of failing the whole batch, so lines that were already delivered are not sent twice.
Duplicates are still possible if the function crashes or times out half-way (Lambda then retries
the whole batch), which is the usual trade-off without an idempotency store.
"""
import base64
import gzip
import json
import logging
import os
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone

import boto3

LOG = logging.getLogger()
LOG.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

SECRET_ID = os.environ.get("WEBHOOK_SECRET_ID", "")
DLQ_URL = os.environ.get("DLQ_URL", "")
MAX_EVENTS = int(os.environ.get("MAX_EVENTS_PER_INVOCATION", "10"))
MAX_LOG_CHARS = int(os.environ.get("MAX_LOG_CHARS", "1500"))  # Discord message limit is 2000
POST_DELAY = float(os.environ.get("POST_DELAY_SECONDS", "0.5"))  # gentle on Make/Discord rate limits
HTTP_TIMEOUT = float(os.environ.get("HTTP_TIMEOUT_SECONDS", "5"))
HTTP_ATTEMPTS = int(os.environ.get("HTTP_ATTEMPTS", "3"))
SECRET_TTL = 300  # seconds; a rotated URL is picked up within 5 minutes

_secrets = None
_sqs = None
_cache = {"url": None, "loaded": 0.0}


class RetryableError(Exception):
    """Delivery failed in a way that may succeed later (network, 429, 5xx)."""


# ---------------------------------------------------------------- AWS clients and secret

def _secrets_client():
    global _secrets
    if _secrets is None:
        _secrets = boto3.client("secretsmanager")
    return _secrets


def _sqs_client():
    global _sqs
    if _sqs is None:
        _sqs = boto3.client("sqs")
    return _sqs


def webhook_url():
    """Read the Make webhook URL from Secrets Manager, cached for SECRET_TTL seconds."""
    now = time.time()
    if _cache["url"] is None or now - _cache["loaded"] > SECRET_TTL:
        value = _secrets_client().get_secret_value(SecretId=SECRET_ID)["SecretString"].strip()
        if not value.startswith("https://"):
            raise ValueError("webhook secret does not look like an https URL")
        _cache["url"], _cache["loaded"] = value, now
    return _cache["url"]


# ---------------------------------------------------------------- parsing

def decode_awslogs(event):
    """Decode a CloudWatch Logs subscription event (base64 + gzip + JSON)."""
    raw = base64.b64decode(event["awslogs"]["data"])
    return json.loads(gzip.decompress(raw))


def _event_time(record, timestamp_ms):
    """RFC 3339 time of the line: from the container runtime (Fluent Bit "time"), else CloudWatch."""
    if record.get("time"):
        return str(record["time"])
    if timestamp_ms:
        return datetime.fromtimestamp(timestamp_ms / 1000, tz=timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
    return ""


def to_payload(message, log_stream="", timestamp_ms=None):
    """Turn one CloudWatch log event (a Fluent Bit JSON record) into the Make payload.

    raw_log = "<RFC3339 time> <application line>", the same shape as `kubectl logs --timestamps`,
    which is what the Text parser pattern of the Make scenario expects, e.g.
    2026-11-01T10:00:00.123456789Z [2026-11-01 10:00:00 +0000] [7] [ERROR] Exception in worker
    """
    try:
        record = json.loads(message)
    except (ValueError, TypeError):
        record = {"log": message}
    if not isinstance(record, dict):
        record = {"log": str(record)}

    k8s = record.get("kubernetes") or {}
    labels = k8s.get("labels") or {}
    text = str(record.get("log", message)).rstrip("\n")
    ts = _event_time(record, timestamp_ms)
    if ts:
        text = f"{ts} {text}"
    if len(text) > MAX_LOG_CHARS:
        text = text[:MAX_LOG_CHARS] + " ...[truncated]"

    return {
        "application": labels.get("app") or k8s.get("container_name") or "weather-app",
        "namespace": k8s.get("namespace_name") or "unknown",
        "pod": k8s.get("pod_name") or log_stream or "unknown",
        "raw_log": text,
    }


def payloads_from_awslogs(data):
    """All payloads of one subscription batch, capped at MAX_EVENTS plus one summary line."""
    if data.get("messageType") != "DATA_MESSAGE":  # CONTROL_MESSAGE = connectivity check
        return []
    stream = data.get("logStream", "")
    payloads = [to_payload(e.get("message", ""), stream, e.get("timestamp")) for e in data.get("logEvents", [])]
    if len(payloads) > MAX_EVENTS:
        hidden = len(payloads) - MAX_EVENTS
        first = payloads[0]
        payloads = payloads[:MAX_EVENTS] + [{
            "application": first["application"],
            "namespace": first["namespace"],
            "pod": first["pod"],
            "raw_log": f"... and {hidden} more WARNING/ERROR lines in {data.get('logGroup')} "
                       f"/ {stream}. See CloudWatch Logs.",
        }]
    return payloads


# ---------------------------------------------------------------- delivery

def post(payload):
    """POST one payload to Make with retries on network errors, 429 and 5xx."""
    body = json.dumps(payload).encode()
    for attempt in range(1, HTTP_ATTEMPTS + 1):
        req = urllib.request.Request(
            webhook_url(), data=body, method="POST",
            headers={"Content-Type": "application/json", "User-Agent": "infinity-weather-log-forwarder"},
        )
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
                resp.read()
                return
        except urllib.error.HTTPError as err:
            if err.code == 429 or err.code >= 500:
                wait = _retry_after(err) or 2 ** (attempt - 1)
                LOG.warning("Make answered %s, attempt %s/%s, waiting %.1fs", err.code, attempt, HTTP_ATTEMPTS, wait)
                if attempt == HTTP_ATTEMPTS:
                    raise RetryableError(f"HTTP {err.code}") from err
                time.sleep(wait)
            else:
                # 4xx other than 429: the request itself is wrong; retrying will not help
                raise ValueError(f"Make rejected the payload with HTTP {err.code}") from err
        except (urllib.error.URLError, TimeoutError, OSError) as err:
            LOG.warning("network error %s, attempt %s/%s", err, attempt, HTTP_ATTEMPTS)
            if attempt == HTTP_ATTEMPTS:
                raise RetryableError(str(err)) from err
            time.sleep(2 ** (attempt - 1))


def _retry_after(err):
    try:
        return min(float(err.headers.get("Retry-After", "")), 10.0)
    except (TypeError, ValueError, AttributeError):
        return None


def deliver_all(payloads):
    """Deliver payloads one by one; return the ones that failed."""
    failed = []
    for i, payload in enumerate(payloads):
        if i:
            time.sleep(POST_DELAY)
        try:
            post(payload)
        except (RetryableError, ValueError) as err:
            LOG.error("delivery failed for pod=%s: %s", payload.get("pod"), err)
            failed.append(payload)
    return failed


def to_dlq(payloads, reason):
    """Park undelivered payloads in the DLQ for a later replay."""
    if not payloads:
        return
    if not DLQ_URL:
        raise RuntimeError(f"{len(payloads)} payload(s) undelivered and no DLQ configured")
    _sqs_client().send_message(
        QueueUrl=DLQ_URL,
        MessageBody=json.dumps({"source": "log-forwarder", "reason": reason, "payloads": payloads}),
    )
    LOG.error("sent %d undelivered payload(s) to the DLQ", len(payloads))


# ---------------------------------------------------------------- DLQ replay

def payloads_from_dlq_body(body):
    """A DLQ message is either our own {"payloads": [...]} or a Lambda on-failure record."""
    msg = json.loads(body)
    if isinstance(msg, dict) and "payloads" in msg:
        return msg["payloads"]
    request = msg.get("requestPayload") if isinstance(msg, dict) else None
    if isinstance(request, dict) and "awslogs" in request:
        return payloads_from_awslogs(decode_awslogs(request))
    raise ValueError("unknown DLQ message format")


def handle_sqs(event):
    failures = []
    for record in event["Records"]:
        try:
            payloads = payloads_from_dlq_body(record["body"])
        except (ValueError, KeyError) as err:
            LOG.error("dropping unreadable DLQ message %s: %s", record.get("messageId"), err)
            continue
        if deliver_all(payloads):
            failures.append({"itemIdentifier": record["messageId"]})  # stays in the queue
    LOG.info("replayed %d DLQ message(s), %d still failing", len(event["Records"]), len(failures))
    return {"batchItemFailures": failures}


# ---------------------------------------------------------------- entry point

def lambda_handler(event, context):
    if "Records" in event and event["Records"] and event["Records"][0].get("eventSource") == "aws:sqs":
        return handle_sqs(event)

    data = decode_awslogs(event)
    payloads = payloads_from_awslogs(data)
    if not payloads:
        LOG.info("nothing to forward (messageType=%s)", data.get("messageType"))
        return {"forwarded": 0, "failed": 0}

    failed = deliver_all(payloads)
    to_dlq(failed, reason=f"{data.get('logGroup')}/{data.get('logStream')}")
    LOG.info("forwarded=%d failed=%d log_group=%s",
             len(payloads) - len(failed), len(failed), data.get("logGroup"))
    return {"forwarded": len(payloads) - len(failed), "failed": len(failed)}
