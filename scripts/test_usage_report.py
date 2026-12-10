import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from unittest.mock import patch

from scripts import usage_report as report


SCRIPTS = Path(__file__).resolve().parent
AUDIT_PATH = SCRIPTS / "audit" / "codex-value-recalc.py"
spec = importlib.util.spec_from_file_location("codex_value_recalc", AUDIT_PATH)
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)

START = report.parse_iso("2026-11-16T00:00:00+08:00")
END = START + timedelta(days=1, microseconds=-1)
STAMP = "2026-11-16T00:01:00Z"


def event(kind, payload, stamp=STAMP):
    return {"timestamp": stamp, "type": kind, "payload": payload}


def context(model, stamp=STAMP):
    return event("turn_context", {"model": model, "cwd": "/fixture"}, stamp)


def prompt(message, stamp=STAMP):
    return event("event_msg", {"type": "user_message", "message": message}, stamp)


def legacy(inp, cached=0, out=0, *, stamp=STAMP, total=None, limits=None):
    info = {"last_token_usage": {
        "input_tokens": inp, "cached_input_tokens": cached, "output_tokens": out}}
    if total is not None:
        info["total_token_usage"] = {"input_tokens": total[0], "output_tokens": total[1]}
    return event("event_msg", {"type": "token_count", "info": info, "rate_limits": limits}, stamp)


def canonical(response_id, inp, cached=0, out=0, stamp=STAMP):
    return event("token_usage_record", {"response_id": response_id, "usage": {
        "input_tokens": inp, "cached_input_tokens": cached, "output_tokens": out}}, stamp)


def tokens(cell):
    return sum(cell[key] for key in ("in_uncached", "cache_read", "cache_write", "out"))


class ReportTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        for module in (report, audit):
            fixture_home = patch.object(module, "HOME", self.home)
            fixture_home.start()
            self.addCleanup(fixture_home.stop)
        report.USAGE.clear()
        report.RETRY_EXCLUDED.clear()

    def write_log(self, relative, rows, mtime=START):
        path = self.home / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        data = "".join(json.dumps(row) + "\n" for row in rows)
        if path.suffix == ".zstd":
            compressed = subprocess.run(["zstd", "-q", "-c"], input=data.encode(),
                                        capture_output=True, check=True, timeout=10)
            path.write_bytes(compressed.stdout)
        else:
            path.write_text(data, encoding="utf-8")
        os.utime(path, (mtime.timestamp(), mtime.timestamp()))
        return path

    def codex_log(self, name, rows, **kwargs):
        return self.write_log(f".codex/sessions/2020/01/01/{name}.jsonl", rows, **kwargs)

    def run_script(self, script, *args):
        env = dict(os.environ, HOME=str(self.home), TZ="UTC", PYTHONDONTWRITEBYTECODE="1")
        return subprocess.run([sys.executable, str(script), *args], env=env,
                              capture_output=True, text=True, timeout=10)

    def run_report(self, start="2026-11-16", end="2026-11-16"):
        return self.run_script(SCRIPTS / "usage_report.py",
                               "--start", start, "--end", end, "--out", str(self.home / "report.html"))

    def provider_models(self, provider):
        return {model: tokens(cell) for (_, p, model), cell in report.USAGE.items() if p == provider}

    def test_codex_one_session_keeps_both_models(self):
        self.codex_log("mixed", [prompt("one session"), context("gpt-6.1-sol"),
                                 legacy(3_000_000), context("gpt-5.6-sol"), legacy(2_500_000)])
        self.assertEqual(report.scan_codex(START, END), 1)
        self.assertEqual(self.provider_models("Codex"), {"gpt-6.1-sol": 3_000_000, "gpt-5.6-sol": 2_500_000})
        self.assertEqual(sum(map(tokens, report.USAGE.values())), 5_500_000)
        self.assertEqual(report.RETRY_EXCLUDED, {})

    def test_codex_deduplicates_whole_sessions_using_full_earliest_prompt(self):
        prefix = "x" * 60
        self.codex_log("a-original", [prompt("later prompt", "2026-11-16T00:02:00Z"),
                                      prompt(prefix + "original"), context("gpt-6.1-sol"),
                                      legacy(3_000_000), context("gpt-5.6-sol"),
                                      legacy(2_500_000, stamp="2026-11-16T16:00:00Z")])
        self.codex_log("b-retry", [prompt(prefix + "original"), context("gpt-6.1-sol"),
                                   legacy(1_000_000), context("gpt-5.5"), legacy(2_000_000)])
        self.codex_log("c-distinct", [prompt(prefix + "distinct"), context("gpt-6-astra"), legacy(1_000_000)])
        report.scan_codex(START, END + timedelta(days=1))
        self.assertEqual(self.provider_models("Codex"),
                         {"gpt-6.1-sol": 3_000_000, "gpt-5.6-sol": 2_500_000, "gpt-6-astra": 1_000_000})
        self.assertIn(("2026-11-17", "Codex", "gpt-5.6-sol"), report.USAGE)
        self.assertEqual(report.RETRY_EXCLUDED["2026-11-16"]["tok"], 3_000_000)
        self.assertEqual(report.RETRY_EXCLUDED["2026-11-16"]["sessions"], 1)

    def test_codex_selects_retry_winner_before_cross_file_deduplication(self):
        shared = canonical("shared", 4_000_000)
        first = self.codex_log("a", [prompt("retry"), context("gpt-6.1-sol"), shared])
        second = self.codex_log("b", [prompt("retry"), context("gpt-5.6-sol"), shared,
                                      canonical("unique", 3_000_000)])

        for paths in ((first, second), (second, first)):
            with self.subTest(order=[path.name for path in paths]):
                report.USAGE.clear()
                report.RETRY_EXCLUDED.clear()
                with patch.object(report, "codex_files", return_value=paths):
                    self.assertEqual(report.scan_codex(START, END), 2)
                self.assertEqual(self.provider_models("Codex"), {"gpt-5.6-sol": 7_000_000})
                excluded = report.RETRY_EXCLUDED["2026-11-16"]
                self.assertEqual((excluded["tok"], excluded["sessions"]), (4_000_000, 1))

    def test_codex_swift_170_token_fixture_reaches_both_entry_points(self):
        first = canonical("fixture-response", 100, 80, 10, "2026-11-16T00:01:05Z")
        notice = legacy(100, 80, 10, stamp="2026-11-16T00:01:06Z", total=(100, 10),
                        limits={"primary": {"window_minutes": 300, "used_percent": 83},
                                "secondary": {"window_minutes": 10080, "used_percent": 7}})
        self.codex_log("resumed", [
            context("gpt-6.1-terra"), first, first, notice, notice,
            legacy(50, 0, 10, stamp="2026-11-16T00:02:00Z", total=(150, 20)),
        ], mtime=report.parse_iso("2026-11-16T00:02:00Z"))
        self.assertEqual(report.scan_codex(START, END), 1)
        cell = report.USAGE["2026-11-16", "Codex", "gpt-6.1-terra"]
        self.assertEqual(tokens(cell), 170)
        self.assertEqual(cell["turns"], 2)
        self.assertAlmostEqual(cell["cost_usd"], 0.000348)
        turns = audit.collect_turns(START, END)
        self.assertEqual([turn["tokens"] for turn in turns], [110, 60])
        self.assertAlmostEqual(sum(turn["cost"] for turn in turns), 0.000348)

        result = self.run_report()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("total tokens: 170", result.stdout)
        state = self.home / ".config/howmanyusage/state.json"
        state.parent.mkdir(parents=True)
        start = report.parse_iso("2026-11-16T00:00:00Z")
        state.write_text(json.dumps({
            "lastResetAt": {"codex.weekly": str((start + timedelta(days=7)).timestamp())},
            "history": [
                {"ts": start.timestamp() - audit.APPLE_EPOCH_OFFSET, "codexWeekly": 0},
                {"ts": start.timestamp() - audit.APPLE_EPOCH_OFFSET + 180, "codexWeekly": 7},
            ],
        }), encoding="utf-8")
        result = self.run_script(AUDIT_PATH)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("2 priced", result.stdout)
        self.assertIn("170 tokens", result.stdout)

    def test_codex_mtime_timestamp_bounds_and_cross_file_response_id(self):
        before = "2026-11-15T15:59:59Z"
        midnight = "2026-11-15T16:00:00Z"
        last = "2026-11-16T15:59:59.999999Z"
        after = "2026-11-16T16:00:00Z"
        first = canonical("shared", 20, stamp=midnight)
        self.codex_log("a", [context("gpt-5.6-sol", before), canonical("old", 1000, stamp=before),
                            legacy(1000, stamp=midnight, total=(1000, 0)), first,
                            legacy(1000, stamp=last, total=(1020, 0)),
                            legacy(30, stamp=last, total=(1050, 0)),
                            canonical("future", 1000, stamp=after)])
        self.codex_log("b", [first, legacy(1000, stamp=last)])
        self.codex_log("stale", [canonical("stale", 100, stamp=midnight)],
                       mtime=START - timedelta(seconds=1))
        self.assertEqual(report.scan_codex(START, END), 2)
        self.assertEqual(self.provider_models("Codex"), {"gpt-5.6-sol": 50})
        self.assertEqual(sum(turn["tokens"] for turn in audit.collect_turns(START, END)), 50)
        self.assertIn("total tokens: 50", self.run_report().stdout)
        self.assertEqual(sum(turn["tokens"] for turn in audit.collect_turns(None, END)), 1150)

    def test_pi_attributes_tokens_and_exact_cost_by_actual_provider(self):
        providers = {"deepseek": "DeepSeek", "anthropic": "Claude", "openai": "Codex",
                     "codex": "Codex", "google": "Antigravity", "custom": "其他"}
        rows = [{"type": "message", "timestamp": STAMP, "message": {
            "provider": provider, "model": "deepseek-model-" + provider,
            "usage": {"input": count, "output": 1, "cost": {"total": count / 10}}}}
            for count, provider in enumerate(providers, 1)]
        self.write_log(".pi/agent/sessions/project/session.jsonl", rows)
        self.assertEqual(report.scan_pi(START, END), 1)
        for count, (provider, group) in enumerate(providers.items(), 1):
            cell = report.USAGE["2026-11-16", group, "deepseek-model-" + provider]
            self.assertEqual(tokens(cell), count + 1)
            self.assertEqual(cell["cost_usd"], count / 10)

    def test_dsh_versions_context_legacy_and_step_peaks(self):
        def usage(count, *, kind="assistant/chunk", turn=1, step=1, offset=0):
            u = {"inputTokens": count, "cacheReadTokens": 20, "outputTokens": 10}
            body = {"usage": u} if kind == "assistant/message" else {"chunk": {"type": "usage", "usage": u}}
            if turn is not None:
                body.update(turn=turn, step=step)
            return {"type": kind, "time": (START.timestamp() + offset) * 1000, "data": body}

        base = ".dsh/sessions"
        self.write_log(f"{base}/legacy/session.jsonl.zstd", [
            usage(1, turn=None), usage(2, turn=None), usage(1000, turn=None, kind="assistant/message"),
        ])
        self.write_log(f"{base}/mixed/session.jsonl.zstd", [usage(1000)])
        self.write_log(f"{base}/mixed/session.v3.jsonl.zstd", [usage(1000)])
        self.write_log(f"{base}/mixed/session.v4.jsonl.zstd", [
            {"type": "request/context", "data": {"model": "deepseek-v4-pro", "provider": "deepseek-official"}},
            usage(80, offset=-1), usage(100, kind="assistant/message"), usage(100, kind="assistant/message"),
            usage(60, turn=2), usage(100, step=2, offset=-1), usage(100, step=2),
            {"type": "request/context", "data": {"model": "claude-opus-5-5", "provider": "anthropic"}},
            usage(1000, step=3),
        ])
        self.write_log(f"{base}/v3/session.v3.jsonl.zstd", [
            {"type": "request/header", "data": {"header": {"config": {"model": "claude-opus-5-5"}}}},
            usage(1000),
            {"type": "request/header", "data": {"header": {"config": {"model": "deepseek-v4-flash"}}}},
            usage(3, step=2),
        ])
        self.assertEqual(report.scan_dsh(START, END), 3)
        self.assertEqual(self.provider_models("DeepSeek"),
                         {"deepseek-v4-flash": 96, "deepseek-v4-pro": 220})
        self.assertEqual(report.USAGE["2026-11-16", "DeepSeek", "deepseek-v4-pro"]["turns"], 2)

    def test_dsh_provider_only_context_uses_default_deepseek_model(self):
        def usage(turn, count):
            return {"type": "assistant/message", "time": START.timestamp() * 1000, "data": {
                "turn": turn, "step": 1, "usage": {"inputTokens": count}}}

        self.write_log(".dsh/sessions/provider-only/session.v4.jsonl.zstd", [
            {"type": "request/context", "data": {"provider": "deepseek-official"}},
            usage(1, 100),
            {"type": "request/context", "data": {}},
            usage(2, 200),
            {"type": "request/context", "data": {"provider": "anthropic"}},
            usage(3, 1000),
        ])
        self.assertEqual(report.scan_dsh(START, END), 1)
        self.assertEqual(self.provider_models("DeepSeek"), {"deepseek-v4-flash": 300})

    def test_claude_merges_partial_full_and_cross_file_aliases_in_both_orders(self):
        def assistant(output, request=None, message=None):
            return {"type": "assistant", "timestamp": STAMP, "requestId": request, "message": {
                "id": message, "model": "claude-opus-5-5",
                "usage": {"input_tokens": 3, "output_tokens": output} if output is not None else None}}

        rows = [assistant(1, request="r1"), assistant(10, message="m1"),
                assistant(2, request="r1", message="m2"), assistant(None, request="r2", message="m2"),
                assistant(2, request="r2", message="m1")]
        for offset, records in enumerate((rows, list(reversed(rows)))):
            with self.subTest(reversed=bool(offset)):
                for index, row in enumerate(records):
                    self.write_log(f".claude/projects/project/{index}.jsonl", [row])
                report.USAGE.clear()
                self.assertEqual(report.scan_claude(START, END), 5)
                cell = report.USAGE["2026-11-16", "Claude", "claude-opus-5-5"]
                self.assertEqual(tokens(cell), 13)
                self.assertEqual(cell["turns"], 1)
                self.assertAlmostEqual(cell["cost_usd"], 0.000212)

    def test_prices_follow_swift_exact_ids_suffixes_and_haiku_context(self):
        self.assertEqual(report.codex_price("gpt-5.6-sol"), (4e-6, 0.4e-6, 20e-6))
        self.assertEqual(report.codex_price("gpt-5.6-sol-2026-10-22"), report.codex_price("gpt-5.6-sol"))
        for name in (None, "gpt-5.6-sol-experimental", "codex-auto-review"):
            self.assertEqual(report.codex_price(name), report.codex_price("gpt-6.1-sol"))
        self.assertEqual(report.claude_price("claude-opus-5-5"), (4e-6, 0.2e-6, 5e-6, 8e-6, 20e-6))
        self.assertEqual(report.claude_price("claude-opus-5-5-20261022"), report.claude_price("claude-opus-5-5"))
        self.assertIsNone(report.claude_price("claude-opus-5-5-experimental"))
        self.assertEqual(report.claude_price("claude-haiku-5-5", 100_000)[0], 0.1e-6)
        self.assertEqual(report.claude_price("claude-haiku-5-5-20261022", 100_001)[0], 0.5e-6)

        row = {"type": "assistant", "timestamp": STAMP, "requestId": "haiku", "message": {
            "model": "claude-haiku-5-5", "usage": {
                "input_tokens": 1, "cache_creation_input_tokens": 100_000, "output_tokens": 1,
                "cache_creation": {"ephemeral_1h_input_tokens": 50_000}}}}
        self.write_log(".claude/projects/project/haiku.jsonl", [row])
        report.scan_claude(START, END)
        cell = report.USAGE["2026-11-16", "Claude", "claude-haiku-5-5"]
        self.assertEqual(tokens(cell), 100_002)
        self.assertAlmostEqual(cell["cost_usd"], 0.081253)

    def test_empty_home_empty_interval_and_zero_totals_render_placeholders(self):
        for rows in (None, [], [legacy(0)], [legacy(100, stamp="2026-11-15T15:59:59Z")]):
            with self.subTest(rows=rows):
                if rows is not None:
                    self.codex_log("empty", rows)
                result = self.run_report()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("total tokens: 0", result.stdout)
                html = (self.home / "report.html").read_text(encoding="utf-8")
                self.assertIn("此期间暂无 Token 用量", html)
                self.assertIn("此期间暂无花费数据", html)
                self.assertNotIn("<svg", html)

    def test_reversed_dates_exit_nonzero(self):
        result = self.run_report(start="2026-11-17")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--start 不能晚于 --end", result.stderr)
        self.assertFalse((self.home / "report.html").exists())

    def test_antigravity_preserves_decimal_versions_and_reads_quoted_notifications(self):
        rows = []
        for index, (marker, model) in enumerate([
            ("`Model Selection`", "Gemini 3.7 Flash"),
            ('"Model Selection"', "Gemini 3.8 Flash"),
            ("Model Selection", "Gemini 3.9 Flash"),
        ], 1):
            notification = {"type": "USER_INPUT",
                            "content": f"The user changed setting {marker} from None to {model} (High). No need to comment."}
            self.assertEqual(report._extract_antigravity_model(notification), model)
            rows.extend([notification, {"type": "PLANNER_RESPONSE", "step_index": index,
                                        "created_at": STAMP, "input_tokens": index}])
        self.write_log(".gemini/antigravity/brain/session/.system_generated/logs/transcript.jsonl", rows)
        self.assertEqual(report.scan_antigravity(START, END), 1)
        self.assertEqual(self.provider_models("Antigravity"),
                         {"Gemini 3.7 Flash": 1, "Gemini 3.8 Flash": 2, "Gemini 3.9 Flash": 3})


if __name__ == "__main__":
    unittest.main()
