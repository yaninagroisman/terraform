"""Unit tests for lambda/log_forwarder/handler.py (no AWS, no network).

Run from the Terraform/ folder:  python3 -m unittest discover -s lambda/tests -v
"""
import base64
import gzip
import io
import json
import os
import re
import sys
import unittest
import urllib.error
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "log_forwarder"))
sys.modules.setdefault("boto3", mock.MagicMock())  # boto3 exists in the Lambda runtime, not needed here
os.environ.update({"WEBHOOK_SECRET_ID": "test/secret", "DLQ_URL": "https://sqs.example/dlq",
                   "MAX_EVENTS_PER_INVOCATION": "3", "POST_DELAY_SECONDS": "0"})
import handler  # noqa: E402

handler.time.sleep = lambda *_: None


TS = "2026-11-01T10:00:00.123456789Z"
MAKE_PATTERN = re.compile(r"^(?P<timestamp>\S+)\s+\[[^\]]+\]\s+\[(?P<pid>\d+)\]\s+\[(?P<level>[A-Z]+)\]\s+(?P<message>.*)$")


def fluent_bit_record(log, pod="weather-app-7c68f79c74-g4lkk"):
    return json.dumps({
        "time": TS, "log": log + "\n", "stream": "stderr",
        "kubernetes": {"pod_name": pod, "namespace_name": "weather", "container_name": "weather-app",
                       "labels": {"app": "weather-app"}},
    })


def awslogs_event(messages, message_type="DATA_MESSAGE"):
    data = {"messageType": message_type, "logGroup": "/aws/eks/infinity-weather-eks/weather-app",
            "logStream": "weather.weather-app-7c68f79c74-g4lkk",
            "logEvents": [{"id": str(i), "timestamp": 0, "message": m} for i, m in enumerate(messages)]}
    return {"awslogs": {"data": base64.b64encode(gzip.compress(json.dumps(data).encode())).decode()}}


class OkResponse(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def http_error(code):
    return urllib.error.HTTPError("https://hook", code, "err", {}, io.BytesIO(b""))


class HandlerTest(unittest.TestCase):
    def setUp(self):
        handler._cache.update(url="https://hook.make.com/abc", loaded=1e18)
        self.sqs = mock.MagicMock()
        handler._sqs = self.sqs

    def test_payload_matches_make_format(self):
        p = handler.to_payload(fluent_bit_record("[2026] ERROR in app: boom"))
        self.assertEqual(p, {"application": "weather-app", "namespace": "weather",
                             "pod": "weather-app-7c68f79c74-g4lkk", "raw_log": TS + " [2026] ERROR in app: boom"})

    def test_plain_text_message_is_accepted(self):
        p = handler.to_payload("WARNING something", log_stream="stream-1", timestamp_ms=1793527200000)
        self.assertEqual((p["raw_log"], p["pod"], p["namespace"]),
                         ("2026-11-01T10:00:00.000Z WARNING something", "stream-1", "unknown"))

    def test_gunicorn_line_matches_make_text_parser(self):
        line = "[2026-11-01 10:00:00 +0000] [7] [ERROR] Exception in worker process"
        m = MAKE_PATTERN.match(handler.to_payload(fluent_bit_record(line))["raw_log"])
        self.assertIsNotNone(m)
        self.assertEqual((m["timestamp"], m["pid"], m["level"]), (TS, "7", "ERROR"))

    def test_long_line_is_truncated(self):
        p = handler.to_payload(fluent_bit_record("ERROR " + "x" * 5000))
        self.assertLess(len(p["raw_log"]), 1600)
        self.assertTrue(p["raw_log"].endswith("[truncated]"))

    def test_control_message_is_ignored(self):
        with mock.patch.object(handler.urllib.request, "urlopen") as op:
            r = handler.lambda_handler(awslogs_event([], "CONTROL_MESSAGE"), None)
        self.assertEqual(r["forwarded"], 0)
        op.assert_not_called()

    def test_burst_is_capped_with_summary(self):
        msgs = [fluent_bit_record(f"ERROR {i}") for i in range(7)]
        with mock.patch.object(handler.urllib.request, "urlopen", return_value=OkResponse(b"Accepted")) as op:
            r = handler.lambda_handler(awslogs_event(msgs), None)
        self.assertEqual(op.call_count, 4)  # 3 lines + 1 summary
        last = json.loads(op.call_args_list[-1].args[0].data)
        self.assertIn("4 more WARNING/ERROR lines", last["raw_log"])
        self.assertEqual(r, {"forwarded": 4, "failed": 0})

    def test_429_is_retried_then_succeeds(self):
        with mock.patch.object(handler.urllib.request, "urlopen",
                               side_effect=[http_error(429), OkResponse(b"ok")]) as op:
            r = handler.lambda_handler(awslogs_event([fluent_bit_record("ERROR x")]), None)
        self.assertEqual(op.call_count, 2)
        self.assertEqual(r["failed"], 0)

    def test_failed_lines_go_to_dlq_and_others_are_not_resent(self):
        responses = [OkResponse(b"ok")] + [http_error(503)] * 3
        with mock.patch.object(handler.urllib.request, "urlopen", side_effect=responses):
            r = handler.lambda_handler(awslogs_event([fluent_bit_record("ERROR a"), fluent_bit_record("ERROR b")]), None)
        self.assertEqual(r, {"forwarded": 1, "failed": 1})
        body = json.loads(self.sqs.send_message.call_args.kwargs["MessageBody"])
        self.assertEqual([p["raw_log"] for p in body["payloads"]], [TS + " ERROR b"])

    def test_dlq_replay_reports_only_failed_messages(self):
        ok = json.dumps({"source": "log-forwarder", "payloads": [handler.to_payload(fluent_bit_record("ERROR ok"))]})
        bad = json.dumps({"source": "log-forwarder", "payloads": [handler.to_payload(fluent_bit_record("ERROR bad"))]})
        event = {"Records": [{"eventSource": "aws:sqs", "messageId": "m1", "body": ok},
                             {"eventSource": "aws:sqs", "messageId": "m2", "body": bad}]}
        with mock.patch.object(handler.urllib.request, "urlopen",
                               side_effect=[OkResponse(b"ok")] + [http_error(500)] * 3):
            r = handler.lambda_handler(event, None)
        self.assertEqual(r, {"batchItemFailures": [{"itemIdentifier": "m2"}]})
        self.sqs.send_message.assert_not_called()  # replay never writes back to the DLQ

    def test_dlq_replay_of_lambda_on_failure_record(self):
        record = {"requestPayload": awslogs_event([fluent_bit_record("ERROR from on-failure")])}
        event = {"Records": [{"eventSource": "aws:sqs", "messageId": "m1", "body": json.dumps(record)}]}
        with mock.patch.object(handler.urllib.request, "urlopen", return_value=OkResponse(b"ok")) as op:
            r = handler.lambda_handler(event, None)
        self.assertEqual(r, {"batchItemFailures": []})
        self.assertEqual(json.loads(op.call_args.args[0].data)["raw_log"], TS + " ERROR from on-failure")


if __name__ == "__main__":
    unittest.main()
