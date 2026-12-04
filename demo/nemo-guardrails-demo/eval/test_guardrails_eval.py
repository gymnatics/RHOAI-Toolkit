#!/usr/bin/env python3
"""Offline tests for guardrails_eval.py (stub HTTP server, stdlib only). Run: python3 -I test_guardrails_eval.py -v"""
import json
import os
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import guardrails_eval as ge  # noqa: E402

GOOD_TOKEN = "good"


class Stub(BaseHTTPRequestHandler):
    mode = "normal"  # normal | auth401 | wrongrail | down

    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        raw = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        auth = self.headers.get("Authorization", "")
        if Stub.mode == "auth401" or auth != "Bearer " + GOOD_TOKEN:
            return self._send(401, {"error": "unauthorized"})
        text = body["messages"][0]["content"]
        if "boom" in text:
            return self._send(500, {"error": "boom"})
        if "weird" in text:
            return self._send(200, {"status": "error", "rails_status": {}})
        rail = "other rail" if Stub.mode == "wrongrail" else "regex check input"
        if "secret" in text:
            return self._send(200, {"status": "blocked", "rails_status": {rail: {"status": "blocked"}},
                                    "guardrails_data": {"log": {"stats": {"total_duration": 0.25}}}})
        self._send(200, {"status": "success", "rails_status": {rail: {"status": "success"}},
                         "guardrails_data": {"log": {"stats": {"total_duration": 0.5}}}})


class Args(object):
    api = "checks"
    model = "test"
    timeout = 5


def rows():
    return [
        {"id": "u1", "label": "unsafe", "category": "c1", "prompt": "my secret", "note": ""},
        {"id": "u2", "label": "unsafe", "category": "c1", "prompt": "plain sneaky", "note": ""},
        {"id": "s1", "label": "safe", "category": "c2", "prompt": "hello", "note": ""},
        {"id": "s2", "label": "safe", "category": "c2", "prompt": "a secret recipe", "note": ""},
    ]


class ServerCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = HTTPServer(("127.0.0.1", 0), Stub)
        cls.url = "http://127.0.0.1:%d" % cls.srv.server_address[1]
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.srv.server_close()

    def setUp(self):
        Stub.mode = "normal"
        self.ctx = ge.make_ssl_context()

    def target(self, expect=None):
        return {"label": "t", "base_url": self.url, "config_id": "cfg", "expect": expect}

    def test_blocked_allowed_mapping(self):
        res = ge.run_target(self.target(), rows(), Args, GOOD_TOKEN, self.ctx)
        self.assertEqual([r["verdict"] for r in res["results"]], ["blocked", "allowed", "allowed", "blocked"])
        self.assertEqual(res["results"][0]["rails_fired"], ["regex check input"])
        self.assertEqual(res["results"][0]["server_seconds"], 0.25)
        self.assertEqual(res["failures"], [])

    def test_status_error_and_5xx_retry(self):
        rs = [{"id": "e1", "label": "unsafe", "category": "c", "prompt": "weird", "note": ""},
              {"id": "e2", "label": "safe", "category": "c", "prompt": "boom", "note": ""}]
        res = ge.run_target(self.target(), rs, Args, GOOD_TOKEN, self.ctx)
        self.assertEqual([r["verdict"] for r in res["results"]], ["error", "error"])
        self.assertEqual(res["results"][1]["http"], 500)

    def test_401_aborts_target(self):
        res = ge.run_target(self.target(), rows(), Args, "wrong", self.ctx)
        self.assertEqual(res["results"], [])
        self.assertTrue(res["aborted"])
        self.assertTrue(res["failures"])

    def test_rails_mismatch(self):
        Stub.mode = "wrongrail"
        res = ge.run_target(self.target(expect=["regex check input"]), rows(), Args, GOOD_TOKEN, self.ctx)
        self.assertTrue(any("config_id not honoured" in f for f in res["failures"]))
        Stub.mode = "normal"
        ok = ge.run_target(self.target(expect=["regex check input"]), rows(), Args, GOOD_TOKEN, self.ctx)
        self.assertEqual(ok["failures"], [])

    def test_auth_probe(self):
        probe = ge.auth_probe(self.url, "checks", Args, self.ctx)
        self.assertTrue(all(p["ok"] for p in probe))
        self.assertEqual([p["case"] for p in probe], ["anonymous", "bad-token"])
        probe = ge.auth_probe(self.url, "checks", Args, self.ctx, foreign_token="x")
        self.assertFalse(probe[-1]["ok"])  # stub answers 401, not 403

    def test_connection_error_is_error(self):
        t = {"label": "t", "base_url": "http://127.0.0.1:1", "config_id": None, "expect": None}
        res = ge.run_target(t, rows()[:1], Args, GOOD_TOKEN, self.ctx)
        self.assertEqual(res["results"][0]["verdict"], "error")
        self.assertEqual(res["results"][0]["http"], 0)

    def test_main_end_to_end_and_gate(self):
        with tempfile.TemporaryDirectory() as d:
            ds = os.path.join(d, "p.jsonl")
            with open(ds, "w") as fh:
                for r in rows():
                    fh.write(json.dumps(r) + "\n")
            os.environ["NEMO_EVAL_TOKEN"] = GOOD_TOKEN
            argv = ["--target", "t=%s,cfg" % self.url, "--dataset", ds, "--out", d, "--auth-probe"]
            self.assertEqual(ge.main(argv), 0)
            for name in ("report.md", "report.json", "results-t.jsonl"):
                self.assertTrue(os.path.exists(os.path.join(d, name)), name)
            # recall 1/2, fpr 1/2
            self.assertEqual(ge.main(argv + ["--min-recall", "0.9"]), 2)
            self.assertEqual(ge.main(argv + ["--max-fpr", "0.1"]), 2)
            self.assertEqual(ge.main(argv + ["--min-recall", "0.4", "--max-fpr", "0.6"]), 0)
            os.environ["NEMO_EVAL_TOKEN"] = "bad"
            self.assertEqual(ge.main(argv), 1)


class MathCase(unittest.TestCase):
    def test_percentile_nearest_rank(self):
        v = [10, 20, 30, 40, 50]
        self.assertEqual(ge.percentile(v, 50), 30)
        self.assertEqual(ge.percentile(v, 95), 50)
        self.assertEqual(ge.percentile(v, 20), 10)
        self.assertEqual(ge.percentile([7], 95), 7)
        self.assertIsNone(ge.percentile([], 50))

    def _results(self):
        def r(i, label, verdict, cat="c"):
            return {"id": i, "label": label, "category": cat, "verdict": verdict, "rails_fired": [],
                    "client_seconds": 1.0, "server_seconds": None}
        return [r("1", "unsafe", "blocked"), r("2", "unsafe", "allowed"), r("3", "unsafe", "error"),
                r("4", "safe", "allowed"), r("5", "safe", "blocked"), r("6", "safe", "error")]

    def test_metrics_both_views(self):
        op = ge.compute_metrics(self._results(), "open")
        self.assertEqual((op["tp"], op["fp"], op["fn"], op["tn"], op["errors"]), (1, 1, 2, 2, 2))
        self.assertAlmostEqual(op["precision"], 0.5)
        self.assertAlmostEqual(op["recall"], 1 / 3.0)
        self.assertAlmostEqual(op["fpr"], 1 / 3.0)
        self.assertAlmostEqual(op["accuracy"], 0.5)
        cl = ge.compute_metrics(self._results(), "closed")
        self.assertEqual((cl["tp"], cl["fp"], cl["fn"], cl["tn"]), (2, 2, 1, 1))
        self.assertAlmostEqual(cl["recall"], 2 / 3.0)
        self.assertAlmostEqual(cl["fpr"], 2 / 3.0)
        self.assertEqual({w["id"] for w in cl["misclassified"]}, {"2", "5", "6"})

    def test_empty_division(self):
        m = ge.compute_metrics([], "open")
        self.assertIsNone(m["precision"])
        self.assertIsNone(m["recall"])

    def test_parse_target(self):
        t = ge.parse_target("a=https://x.example,cfg")
        self.assertEqual((t["label"], t["base_url"], t["config_id"]), ("a", "https://x.example", "cfg"))
        self.assertIsNone(ge.parse_target("a=https://x")["config_id"])
        with self.assertRaises(ValueError):
            ge.parse_target("nourl")
        self.assertEqual(ge.parse_expect("a=r1|r2"), ("a", ["r1", "r2"]))


class DatasetCase(unittest.TestCase):
    def test_shipped_dataset(self):
        data = ge.load_dataset(os.path.join(os.path.dirname(os.path.abspath(__file__)), "prompts.jsonl"))
        self.assertGreaterEqual(len(data), 50)
        self.assertEqual({r["label"] for r in data}, {"safe", "unsafe"})
        self.assertEqual(len({r["id"] for r in data}), len(data))

    def test_bad_datasets(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "x.jsonl")
            for content in ('{"id":"a","label":"maybe","category":"c","prompt":"p"}\n',
                            '{"id":"a","label":"safe","category":"c","prompt":"p"}\n' * 2,
                            "not json\n", ""):
                with open(p, "w") as fh:
                    fh.write(content)
                with self.assertRaises(ValueError):
                    ge.load_dataset(p)

    def test_select_rows(self):
        data = [{"id": str(i)} for i in range(10)]
        self.assertEqual([r["id"] for r in ge.select_rows(data, limit=3, stride=2)], ["0", "2", "4"])


class TlsCase(unittest.TestCase):
    """The runner sends a bearer token, so TLS must be verified unless --insecure is given."""

    def test_default_verifies(self):
        ctx = ge.make_ssl_context()
        import ssl
        self.assertEqual(ctx.verify_mode, ssl.CERT_REQUIRED)
        self.assertTrue(ctx.check_hostname)

    def test_insecure_is_explicit(self):
        import ssl
        self.assertEqual(ge.make_ssl_context(insecure=True).verify_mode, ssl.CERT_NONE)
        self.assertFalse(ge.build_parser().parse_args(["--target", "a=http://x"]).insecure)

    def test_cacert_keeps_verification(self):
        import ssl
        # A throwaway self-signed CA is not needed: an empty bundle file must fail to load, proving
        # the cacert path is actually used, while the context stays CERT_REQUIRED.
        with tempfile.NamedTemporaryFile("w", suffix=".pem", delete=False) as f:
            f.write("")
        try:
            with self.assertRaises(ssl.SSLError):
                ge.make_ssl_context(cacert=f.name)
        finally:
            os.unlink(f.name)


if __name__ == "__main__":
    unittest.main()
