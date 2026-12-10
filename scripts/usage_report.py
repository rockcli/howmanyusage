#!/usr/bin/env python3
"""Full-history token usage report from local agent session logs.

Scans the same sources the HowManyUsage app reads, over a whole window
(default: 2026-01-01 CST, "this year") instead of just "today", and renders a
self-contained HTML report. Methodology & per-source quirks: token-audit-notes.md.

  1. Codex   ~/.codex/sessions/**/*.jsonl              (canonical and legacy usage)
  2. Claude  ~/.claude/projects/**/*.jsonl             (assistant usage, request aliases)
  3. pi      ~/.pi/agent/sessions/*/*.jsonl            (provider and recorded USD cost)
  4. dsh     ~/.dsh/sessions/**/session*.jsonl.zstd    (zstd JSONL, cost estimated)

Token columns are normalized across sources:
  in_uncached / cache_read / cache_write / out (output incl. reasoning; never
  added on top of anything else). Prices mirror the app's Swift tables
  (CodexValue / ClaudeValue / PiUsage).
"""

import argparse
import glob
import hashlib
import json
import os
import re
import subprocess
from collections import defaultdict
from datetime import datetime, timedelta, timezone
from itertools import chain
from pathlib import Path
from typing import NamedTuple, Optional

CST = timezone(timedelta(hours=8))
UTC = timezone.utc
HOME = Path.home()

DEFAULT_START = datetime(2026, 1, 1, 0, 0, 0, tzinfo=CST)  # "this year" default
USD_TO_CNY = 7.2  # same rate the app displays with

# ---------------------------------------------------------------- pricing

# $/token: (input_uncached, cached_input, output) — CodexValue.swift
CODEX_PRICES = {
    "gpt-6.1-sol": (2.0e-6, 0.1e-6, 10.0e-6),
    "gpt-6-astra": (10.0e-6, 1.0e-6, 50.0e-6),
    "gpt-6-sol": (2.0e-6, 0.2e-6, 10.0e-6),
    "gpt-6-luna": (0.1e-6, 0.01e-6, 0.5e-6),
    "gpt-5.6-sol": (4.0e-6, 0.4e-6, 20.0e-6),
    "gpt-5.6-terra": (2.0e-6, 0.2e-6, 12.0e-6),
    "gpt-5.6-luna": (0.2e-6, 0.02e-6, 1.2e-6),
    "gpt-5.5": (5.0e-6, 0.5e-6, 30.0e-6),
    "gpt-5.4": (2.5e-6, 0.25e-6, 15.0e-6),
    "gpt-5.3-codex": (1.75e-6, 0.175e-6, 14.0e-6),
    "gpt-5.2-codex": (1.75e-6, 0.175e-6, 14.0e-6),
    "gpt-5.1-codex": (1.25e-6, 0.125e-6, 10.0e-6),
    "gpt-5-codex": (1.25e-6, 0.125e-6, 10.0e-6),
}
CODEX_FALLBACK = CODEX_PRICES["gpt-6.1-sol"]

# $/token: (input, cache_read, cache_create_5m, cache_create_1h, output) — ClaudeValue.swift
CLAUDE_PRICES = {
    "claude-opus-5-5": (4.0e-6, 0.2e-6, 5.0e-6, 8.0e-6, 20.0e-6),
    "claude-opus-5": (5.0e-6, 0.5e-6, 6.25e-6, 10.0e-6, 25.0e-6),
    "claude-opus-4-8": (5.0e-6, 0.5e-6, 6.25e-6, 10.0e-6, 25.0e-6),
    "claude-opus-4-5": (5.0e-6, 0.5e-6, 6.25e-6, 10.0e-6, 25.0e-6),
    "claude-opus-4-1": (15.0e-6, 1.5e-6, 18.75e-6, 30.0e-6, 75.0e-6),
    "claude-opus-4": (15.0e-6, 1.5e-6, 18.75e-6, 30.0e-6, 75.0e-6),
    "claude-sonnet-5-5": (2.0e-6, 0.1e-6, 2.5e-6, 4.0e-6, 10.0e-6),
    "claude-sonnet-4-6": (3.0e-6, 0.3e-6, 3.75e-6, 6.0e-6, 15.0e-6),
    "claude-sonnet-4-5": (3.0e-6, 0.3e-6, 3.75e-6, 6.0e-6, 15.0e-6),
    "claude-sonnet-4": (3.0e-6, 0.3e-6, 3.75e-6, 6.0e-6, 15.0e-6),
    "claude-haiku-5-5": (0.1e-6, 0.01e-6, 0.125e-6, 0.2e-6, 0.5e-6),
    "claude-haiku-4-5": (1.0e-6, 0.1e-6, 1.25e-6, 2.0e-6, 5.0e-6),
}

# $/1M tokens: (input, output, cache_read) — PiUsage.swift (dsh estimate + router models)
DEEPSEEK_PRICES = {
    "deepseek-v4-flash": (0.14, 0.28, 0.0028),
    "deepseek-v4-pro": (0.435, 0.87, 0.003625),
}
DEEPSEEK_FALLBACK = DEEPSEEK_PRICES["deepseek-v4-flash"]

# $/1M tokens: (input, output, cache_read) — Moonshot platform (platform.kimi.ai):
# Kimi K3-256k $3.00 input / $15.00 output / $0.30 cache hit. Cache creation is
# not listed separately; charged at the input rate. "kimi-for-coding" is the
# coding-plan alias of the same model — priced identically (estimate).
KIMI_PRICES = (3.0, 15.0, 0.30)


def codex_price(model):
    if model in CODEX_PRICES:
        return CODEX_PRICES[model]
    key = re.sub(r"-\d{4}-\d{2}-\d{2}$", "", model or "")
    return CODEX_PRICES.get(key, CODEX_FALLBACK)


def claude_price(model, input_tokens=0):
    key = re.sub(r"-\d{8}$", "", model or "")
    if key == "claude-haiku-5-5" and input_tokens > 100_000:
        return (0.5e-6, 0.05e-6, 0.625e-6, 1.0e-6, 2.5e-6)
    return CLAUDE_PRICES.get(key)


def deepseek_price(model):
    return DEEPSEEK_PRICES.get((model or "").lower(), DEEPSEEK_FALLBACK)


PROVIDER_COLORS = {
    "Codex": "#10a37f",
    "Claude": "#d97757",
    "DeepSeek": "#4d6bfe",
    "Antigravity": "#a855f7",
    "Kimi": "#8B5CF6",
    "其他": "#8e8e93",
}


def classify(model):
    m = (model or "").lower()
    if m.startswith("claude") or m in ("sonnet", "haiku", "opus"):
        return "Claude"
    if "deepseek" in m:
        return "DeepSeek"
    if m.startswith("gpt") or m.startswith("codex"):
        return "Codex"
    return "其他"


# ---------------------------------------------------------------- aggregation

def new_cell():
    return {"in_uncached": 0, "cache_read": 0, "cache_write": 0, "out": 0,
            "turns": 0, "cost_usd": 0.0, "cost_cny": 0.0}


USAGE = defaultdict(new_cell)   # (day, provider, model) -> cell


def add(ts, model, provider, in_uncached=0, cache_read=0, cache_write=0, out=0,
        cost_usd=0.0, cost_cny=0.0, turns=1):
    day = ts.astimezone(CST).strftime("%Y-%m-%d")
    c = USAGE[(day, provider, model)]
    c["in_uncached"] += in_uncached
    c["cache_read"] += cache_read
    c["cache_write"] += cache_write
    c["out"] += out
    c["turns"] += turns
    c["cost_usd"] += cost_usd
    c["cost_cny"] += cost_cny


def parse_iso(s):
    try:
        ts = datetime.fromisoformat(s.replace("Z", "+00:00"))
        return ts if ts.tzinfo is not None else None
    except (AttributeError, ValueError):
        return None


def iter_lines(path, must_contain=None, binary=False):
    """Yield lines (str) from a file; prefilter by substring before JSON parse."""
    opener = open(path, "rb") if binary else open(path, "r", encoding="utf-8", errors="replace")
    with opener as fh:
        for line in fh:
            if must_contain and not any(m in line for m in must_contain):
                continue
            yield line


def json_obj(line):
    try:
        obj = json.loads(line)
        return obj if isinstance(obj, dict) else None
    except (json.JSONDecodeError, UnicodeDecodeError):
        return None


def within(ts, start, end):
    return ts is not None and start <= ts <= end


# ---------------------------------------------------------------- scanners

RETRY_EXCLUDED = {}  # day -> {"tok": int, "cost_usd": float, "sessions": int}


def recent_files(paths, start):
    cutoff = start.timestamp() if start is not None else None
    for path in paths:
        try:
            if os.path.isfile(path) and (cutoff is None or os.path.getmtime(path) >= cutoff):
                yield path
        except OSError:
            continue


def codex_files(home, start):
    return recent_files(sorted((home / ".codex" / "sessions").rglob("*.jsonl")), start)


def log_integer(value):
    if isinstance(value, float) and value.is_integer():
        value = int(value)
    if isinstance(value, str):
        try:
            value = int(value)
        except ValueError:
            return None
    return value if type(value) is int and -(2**63) <= value < 2**63 else None


def token_count(value):
    return max(0, log_integer(value) or 0)


class CodexTurn(NamedTuple):
    ts: datetime
    model: Optional[str]
    input: int
    cached: int
    output: int
    pct: Optional[float]
    response_id: Optional[str]

    @property
    def uncached(self):
        return max(0, self.input - self.cached)

    @property
    def tokens(self):
        return self.uncached + self.cached + self.output

    @property
    def cost(self):
        inp, cached, out = codex_price(self.model)
        return self.uncached * inp + self.cached * cached + self.output * out


def unique_codex_turns(turns, response_ids):
    for turn in turns:
        if turn.response_id is not None:
            if turn.response_id in response_ids:
                continue
            response_ids.add(turn.response_id)
        yield turn


def read_codex_session(path, start, end, legacy_response_ids=None):
    """Read one rollout in log order, including pre-window context and dedupe state."""
    model = cwd = prompt_ts = prompt = previous_total = None
    canonical_since_legacy = False
    file_response_ids = set()
    turns = []
    kinds = ('"session_meta"', '"turn_context"', '"user_message"', '"token_usage_record"', '"token_count"')
    for line in iter_lines(path, must_contain=kinds):
        obj = json_obj(line)
        if not obj:
            continue
        ts = parse_iso(obj.get("timestamp"))
        if ts is None or ts > end:
            continue
        kind = obj.get("type")
        payload = obj.get("payload")
        if not isinstance(payload, dict):
            continue
        if kind in ("session_meta", "turn_context"):
            if not cwd and isinstance(payload.get("cwd"), str):
                cwd = payload["cwd"]
            if kind == "turn_context":
                name = payload.get("model")
                model = name if isinstance(name, str) else None
            continue
        event = payload.get("type")
        if kind == "event_msg" and event == "user_message":
            message = payload.get("message")
            if isinstance(message, str) and (prompt_ts is None or ts < prompt_ts):
                prompt_ts, prompt = ts, message
            continue

        response_id = pct = None
        if kind == "token_usage_record":
            response_id = payload.get("response_id")
            usage = payload.get("usage")
            if not isinstance(response_id, str) or not response_id or not isinstance(usage, dict):
                continue
            canonical_since_legacy = True
            if response_id in file_response_ids:
                continue
            file_response_ids.add(response_id)
        elif kind == "event_msg" and event == "token_count":
            info = payload.get("info")
            if not isinstance(info, dict):
                continue
            total = info.get("total_token_usage")
            duplicate = False
            if isinstance(total, dict) and all(type(value) is int for value in total.values()):
                duplicate = total == previous_total
                previous_total = total
            usage = info.get("last_token_usage")
            if not isinstance(usage, dict):
                continue
            count = not canonical_since_legacy and not duplicate
            canonical_since_legacy = False
            if not count:
                continue
            limits = payload.get("rate_limits") or {}
            for slot in ("primary", "secondary"):
                limit = limits.get(slot) or {}
                if limit.get("window_minutes") == 10080 and limit.get("used_percent") is not None:
                    pct = limit["used_percent"]
                    break
        else:
            continue
        if start is not None and ts < start:
            continue
        turns.append(CodexTurn(ts, model, token_count(usage.get("input_tokens")),
                               token_count(usage.get("cached_input_tokens")),
                               token_count(usage.get("output_tokens")), pct, response_id))

    retry_key = None
    if prompt:
        digest = hashlib.sha256(prompt.encode("utf-8", errors="surrogatepass")).digest()
        retry_key = (prompt_ts.astimezone(CST).date(), cwd, digest)
    # The standalone audit still passes a set to deduplicate without retry grouping.
    if legacy_response_ids is not None:
        turns = list(unique_codex_turns(turns, legacy_response_ids))
    return retry_key, turns


def scan_codex(start, end):
    """Count one whole rollout per qualifying same-day scheduler retry group."""
    groups = defaultdict(list)
    files = 0
    for path in codex_files(HOME, start):
        try:
            retry_key, turns = read_codex_session(path, start, end)
        except OSError:
            continue
        files += 1
        if not turns:
            continue
        total = sum(turn.tokens for turn in turns)
        # Sessions without a prompt have no retry identity.
        groups[retry_key if retry_key is not None else path].append((total, path, turns))

    kept = []
    for sessions in groups.values():
        if len(sessions) > 1 and sum(total for total, _, _ in sessions) > 5_000_000:
            sessions.sort(key=lambda session: (-session[0], session[1]))
            kept.append(sessions[0])
            for _, _, turns in sessions[1:]:
                days = set()
                for turn in turns:
                    day = turn.ts.astimezone(CST).date().isoformat()
                    ex = RETRY_EXCLUDED.setdefault(day, {"tok": 0, "cost_usd": 0.0, "sessions": 0})
                    ex["tok"] += turn.tokens
                    ex["cost_usd"] += turn.cost
                    days.add(day)
                for day in days:
                    RETRY_EXCLUDED[day]["sessions"] += 1
        else:
            kept.extend(sessions)

    global_response_ids = set()
    for _, _, turns in sorted(kept, key=lambda session: session[1]):
        for turn in unique_codex_turns(turns, global_response_ids):
            add(turn.ts, turn.model or "unknown", "Codex", in_uncached=turn.uncached,
                cache_read=turn.cached, out=turn.output, cost_usd=turn.cost)
    return files


def scan_claude(start, end):
    base = HOME / ".claude" / "projects"
    parents = {}
    best = {}
    unidentified = []
    files = 0

    def root(alias):
        while parents[alias] != alias:
            parents[alias] = parents[parents[alias]]
            alias = parents[alias]
        return alias

    for path in recent_files(sorted(base.rglob("*.jsonl")), start):
        files += 1
        for line in iter_lines(path, must_contain=('"assistant"',)):
            obj = json_obj(line)
            if not obj or obj.get("type") != "assistant" or obj.get("isApiErrorMessage"):
                continue
            ts = parse_iso(obj.get("timestamp"))
            if not within(ts, start, end):
                continue
            msg = obj.get("message") or {}
            model = msg.get("model")
            aliases = [(kind, value) for kind, value in
                       (("request", obj.get("requestId")), ("message", msg.get("id")))
                       if isinstance(value, str) and value]
            roots = []
            for alias in aliases:
                parents.setdefault(alias, alias)
                key = root(alias)
                if key not in roots:
                    roots.append(key)
            if roots:
                key = roots[0]
                for other in roots[1:]:
                    parents[other] = key
                    candidate = best.pop(other, None)
                    if candidate and (key not in best or candidate[0] > best[key][0]):
                        best[key] = candidate

            usage = msg.get("usage")
            if not model or model == "<synthetic>" or not isinstance(usage, dict):
                continue
            inp = token_count(usage.get("input_tokens"))
            cache = usage.get("cache_creation") or {}
            cw1h = token_count(cache.get("ephemeral_1h_input_tokens"))
            cw_total = token_count(usage.get("cache_creation_input_tokens"))
            cw5m = log_integer(cache.get("ephemeral_5m_input_tokens"))
            cw5m = max(0, cw_total - cw1h if cw5m is None else cw5m)
            cr = token_count(usage.get("cache_read_input_tokens"))
            out = token_count(usage.get("output_tokens"))
            total = inp + cr + cw5m + cw1h + out
            if total <= 0:
                continue
            candidate = (total, ts, model, inp, cr, cw5m, cw1h, out)
            if not roots:
                unidentified.append(candidate)
            elif key not in best or total > best[key][0]:
                best[key] = candidate

    for _, ts, model, inp, cr, cw5m, cw1h, out in chain(best.values(), unidentified):
        provider = classify(model)
        cost = 0.0
        if provider == "Claude":
            price = claude_price(model, inp + cr + cw5m + cw1h)
            if price is not None:
                cost = inp * price[0] + cr * price[1] + cw5m * price[2] + cw1h * price[3] + out * price[4]
        elif provider == "DeepSeek":
            price = deepseek_price(model)
            cost = (inp * price[0] + out * price[1] + cr * price[2]) / 1e6
        add(ts, model, provider, in_uncached=inp, cache_read=cr,
            cache_write=cw5m + cw1h, out=out, cost_usd=cost)
    return files


PI_PROVIDERS = {
    "deepseek": "DeepSeek",
    "anthropic": "Claude",
    "openai": "Codex",
    "openai-codex": "Codex",
    "codex": "Codex",
    "google": "Antigravity",
}


def scan_pi(start, end):
    base = HOME / ".pi" / "agent" / "sessions"
    files = 0
    for path in recent_files(base.glob("*/*.jsonl"), start):
        files += 1
        model = None
        for line in iter_lines(path, must_contain=('"usage"', '"model_change"')):
            obj = json_obj(line)
            if not obj:
                continue
            if obj.get("type") == "model_change":
                model = obj.get("modelId") or model
                continue
            ts = parse_iso(obj.get("timestamp"))
            if obj.get("type") != "message" or not within(ts, start, end):
                continue
            msg = obj.get("message") or {}
            provider = PI_PROVIDERS.get((msg.get("provider") or "").lower(), "其他")
            usage = msg.get("usage")
            if not msg.get("provider") or not usage:
                continue
            inp = token_count(usage.get("input"))
            cr = token_count(usage.get("cacheRead"))
            cw = token_count(usage.get("cacheWrite"))
            out = token_count(usage.get("output"))
            cost = (usage.get("cost") or {}).get("total")
            name = msg.get("modelId") or msg.get("model") or model or "unknown"
            if cost is None and provider == "DeepSeek":
                price = deepseek_price(name)
                cost = (inp * price[0] + out * price[1] + cr * price[2]) / 1e6
            add(ts, name, provider, in_uncached=inp, cache_read=cr, cache_write=cw,
                out=out, cost_usd=cost or 0.0)
    return files


DSH_VERSIONS = {"session.jsonl.zstd": 1, "session.v3.jsonl.zstd": 3, "session.v4.jsonl.zstd": 4}


def scan_dsh(start, end):
    base = HOME / ".dsh" / "sessions"
    selected = {}
    for path in base.rglob("session*.jsonl.zstd"):
        version = DSH_VERSIONS.get(path.name)
        if version and (path.parent not in selected or version > DSH_VERSIONS[selected[path.parent].name]):
            selected[path.parent] = path

    files = 0
    for path in recent_files(selected.values(), start):
        files += 1
        try:
            result = subprocess.run(["zstd", "-dc", str(path)], capture_output=True,
                                    check=True, timeout=120, encoding="utf-8", errors="replace")
        except (subprocess.SubprocessError, OSError):
            continue
        model = "deepseek-v4-flash"
        steps = {}
        unindexed = []
        for line in result.stdout.splitlines():
            obj = json_obj(line)
            if not obj:
                continue
            kind = obj.get("type")
            data = obj.get("data") or {}
            if kind == "request/context":
                name = data.get("model") or ""
                provider = data.get("provider") or ""
                if name or provider:
                    model = (name or "deepseek-v4-flash") if "deepseek" in (name + provider).lower() else None
                continue
            if kind == "request/header":
                name = ((data.get("header") or {}).get("config") or {}).get("model")
                if isinstance(name, str):
                    model = name if "deepseek" in name.lower() else None
                continue
            if kind == "assistant/message":
                usage = data.get("usage")
            elif kind == "assistant/chunk" and (data.get("chunk") or {}).get("type") == "usage":
                usage = data["chunk"].get("usage")
            else:
                continue
            if not model or not isinstance(usage, dict):
                continue
            try:
                ts = datetime.fromtimestamp(float(obj["time"]) / 1000, tz=UTC)
            except (KeyError, TypeError, ValueError, OverflowError, OSError):
                continue
            inp = token_count(usage.get("inputTokens"))
            cr = token_count(usage.get("cacheReadTokens"))
            out = token_count(usage.get("outputTokens"))
            total = max(inp + cr + out, token_count(usage.get("totalTokens")))
            row = (total, ts, model, inp, cr, out)
            turn, step = log_integer(data.get("turn")), log_integer(data.get("step"))
            if turn is not None and step is not None:
                key = (turn, step)
                if key not in steps or total > steps[key][0]:
                    steps[key] = row
            elif kind == "assistant/chunk":
                unindexed.append(row)

        for _, ts, model, inp, cr, out in chain(steps.values(), unindexed):
            if within(ts, start, end):
                price = deepseek_price(model)
                cost = (inp * price[0] + out * price[1] + cr * price[2]) / 1e6
                add(ts, model, "DeepSeek", in_uncached=inp, cache_read=cr, out=out, cost_usd=cost)
    return files


def scan_kimi(start, end):
    """kimi-code (Kimi CLI): ~/.kimi-code/sessions/<ws>/session_*/agents/*/wire.jsonl.

    Usage lines: {"type":"usage.record","model":"kimi-code/k3-256k",
      "usage":{"inputOther":N,"output":N,"inputCacheRead":N,"inputCacheCreation":N},
      "usageScope":"turn","time":<epoch ms>}.
    Only usageScope=="turn" records count — "session" records are per-session
    cumulative summaries that would double-count the turn records.
    """
    base = HOME / ".kimi-code" / "sessions"
    files = glob.glob(str(base / "*" / "session_*" / "agents" / "*" / "wire.jsonl"))
    start_utc = start.astimezone(UTC)
    scanned = 0
    for path in files:
        try:
            if os.path.getmtime(path) < start_utc.timestamp():
                continue
        except OSError:
            continue
        scanned += 1
        for line in iter_lines(path, must_contain=('"usage.record"',)):
            obj = json_obj(line)
            if not obj or obj.get("type") != "usage.record":
                continue
            if obj.get("usageScope") != "turn":
                continue
            ms = obj.get("time")
            ts = datetime.fromtimestamp(ms / 1000, tz=UTC) if isinstance(ms, (int, float)) else None
            if not within(ts, start, end):
                continue
            model = (obj.get("model") or "unknown").removeprefix("kimi-code/")
            u = obj.get("usage") or {}
            inp = u.get("inputOther") or 0          # uncached input
            cr = u.get("inputCacheRead") or 0
            cw = u.get("inputCacheCreation") or 0
            out = u.get("output") or 0
            p = KIMI_PRICES
            cost = inp / 1e6 * p[0] + out / 1e6 * p[1] + cr / 1e6 * p[2] + cw / 1e6 * p[0]
            add(ts, model, "Kimi", in_uncached=inp, cache_read=cr, cache_write=cw,
                out=out, cost_usd=cost)
    return scanned


def _extract_antigravity_model(obj):
    if isinstance(obj.get("model"), str) and obj["model"].strip():
        return obj["model"].strip()
    if obj.get("type") != "USER_INPUT":
        return None
    content = obj.get("content")
    if not isinstance(content, str):
        return None
    notices = re.split(r'changed setting [`"]?Model Selection[`"]? from ', content)
    if len(notices) == 1 or " to " not in notices[-1]:
        return None
    value = notices[-1].split(" to ", 1)[1]
    val = re.split(r"(?<!\d)\.|\.(?!\d)|[\r\n<]", value, maxsplit=1)[0].strip()
    if not val or val.lower() == "none":
        return None
    if val.endswith(")") and " (" in val:
        prefix, suffix = val.rsplit(" (", 1)
        if suffix[:-1].strip().lower() in ("minimal", "low", "medium", "high", "max", "thinking"):
            return prefix.strip()
    return val


def scan_antigravity(start, end):
    """Antigravity CLI and clients: ~/.gemini/{antigravity,antigravity-ide,antigravity-cli}/brain/<id>/.system_generated/logs/transcript.jsonl."""
    start_utc = start.astimezone(UTC)
    best = {}  # conv_id -> (path, mtime, size)
    for sub in ("antigravity", "antigravity-ide", "antigravity-cli"):
        brain = HOME / ".gemini" / sub / "brain"
        if not brain.exists():
            continue
        try:
            entries = list(brain.iterdir())
        except OSError:
            continue
        for conv_dir in entries:
            if conv_dir.name.startswith("."):
                continue
            p = conv_dir / ".system_generated" / "logs" / "transcript.jsonl"
            try:
                st = p.stat()
            except OSError:
                continue
            if st.st_mtime < start_utc.timestamp():
                continue
            prev = best.get(conv_dir.name)
            if prev is None or (st.st_mtime, st.st_size) > (prev[1], prev[2]):
                best[conv_dir.name] = (p, st.st_mtime, st.st_size)

    scanned = 0
    for _conv_id, (path, _mtime, _size) in best.items():
        scanned += 1
        model = "gemini"
        by_step = {}
        unindexed = []
        for line in iter_lines(path, must_contain=('"PLANNER_RESPONSE"', 'Model Selection', '"model"')):
            obj = json_obj(line)
            if not obj:
                continue
            m = _extract_antigravity_model(obj)
            if m:
                model = m
            if obj.get("type") != "PLANNER_RESPONSE":
                continue
            ts = parse_iso(obj.get("created_at") or obj.get("timestamp") or "")
            if not within(ts, start, end):
                continue
            inp = max(0, obj.get("input_tokens") or 0)
            cr = max(0, obj.get("cache_read_tokens") or 0)
            cw = max(0, obj.get("cache_write_tokens") or 0)
            out = max(0, obj.get("output_tokens") or 0)
            tot = inp + cr + cw + out
            if tot <= 0:
                continue
            step = obj.get("step_index")
            rec = (ts, model, inp, cr, cw, out, tot)
            if isinstance(step, int):
                if step not in by_step or tot > by_step[step][6]:
                    by_step[step] = rec
            else:
                unindexed.append(rec)
        for ts, m, inp, cr, cw, out, _tot in list(by_step.values()) + unindexed:
            add(ts, m, "Antigravity", in_uncached=inp, cache_read=cr, cache_write=cw, out=out)
    return scanned


# ---------------------------------------------------------------- formatting

def fmt_int(n):
    return f"{n:,}"


def fmt_tok(n):
    if n >= 1e9:
        return f"{n / 1e9:.2f}B"
    if n >= 1e6:
        return f"{n / 1e6:.2f}M"
    if n >= 1e3:
        return f"{n / 1e3:.1f}K"
    return str(n)


def fmt_cny(v):
    return f"¥{v:,.2f}"


def fmt_usd(v):
    return f"${v:,.2f}"


# ---------------------------------------------------------------- report

CSS = """
:root { --bg:#0f1115; --card:#181c23; --border:#262c38; --text:#e6e9ef;
        --muted:#8b93a3; --accent:#4d9fff; }
* { box-sizing:border-box; margin:0; padding:0; }
body { background:var(--bg); color:var(--text);
       font:14px/1.6 -apple-system, "PingFang SC", "Helvetica Neue", sans-serif;
       padding:32px 20px 60px; }
.wrap { max-width:1080px; margin:0 auto; }
h1 { font-size:22px; margin-bottom:4px; }
h2 { font-size:16px; margin:36px 0 12px; color:var(--text); }
.sub { color:var(--muted); font-size:13px; margin-bottom:24px; }
.cards { display:grid; grid-template-columns:repeat(auto-fit,minmax(230px,1fr));
         gap:12px; margin-bottom:8px; }
.card { background:var(--card); border:1px solid var(--border); border-radius:12px;
        padding:16px 18px; }
.card .k { color:var(--muted); font-size:12px; margin-bottom:6px; }
.card .v { font-size:24px; font-weight:650; letter-spacing:.2px; }
.card .d { color:var(--muted); font-size:12px; margin-top:4px; }
table { width:100%; border-collapse:collapse; background:var(--card);
        border:1px solid var(--border); border-radius:12px; overflow:hidden;
        font-size:13px; }
th, td { padding:8px 12px; text-align:right; border-bottom:1px solid var(--border);
         white-space:nowrap; }
th:first-child, td:first-child { text-align:left; }
th { color:var(--muted); font-weight:500; font-size:12px; background:#1c212b; }
tr:last-child td { border-bottom:none; }
td.num { font-variant-numeric:tabular-nums; }
.day { font-variant-numeric:tabular-nums; color:var(--text); }
.muted { color:var(--muted); }
.chart { background:var(--card); border:1px solid var(--border);
         border-radius:12px; padding:18px 18px 8px; }
.legend { display:flex; flex-wrap:wrap; gap:16px; padding:10px 2px 8px;
          color:var(--muted); font-size:12px; }
.legend .dot { display:inline-block; width:10px; height:10px; border-radius:3px;
               margin-right:6px; vertical-align:-1px; }
.notes { background:var(--card); border:1px solid var(--border); border-radius:12px;
         padding:16px 20px; font-size:13px; color:var(--muted); }
.notes li { margin:6px 0 6px 18px; }
.notes b { color:var(--text); font-weight:600; }
.total-row td { font-weight:650; background:#1c212b; }
.scroll { overflow-x:auto; }
.scroll table { min-width:100%; }
a { color:var(--accent); }
"""


def stacked_bar_chart(days, series, values, height=300, unit="tokens", money=False):
    """series: list of provider names; values: {(day, provider): float}."""
    W = 1000
    L, R, T, B = 56, 12, 16, 26
    plot_w, plot_h = W - L - R, height - T - B
    totals = {d: sum(values.get((d, s), 0) for s in series) for d in days}
    vmax = max(totals.values(), default=0)
    if vmax <= 0:
        label = "此期间暂无花费数据" if money else "此期间暂无 Token 用量"
        return f'<p class="muted" role="status">{label}</p>'
    # nice ceiling
    import math
    mag = 10 ** math.floor(math.log10(vmax))
    nice = [x * mag for x in (1, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10)]
    vmax = next((x for x in nice if x >= vmax), vmax)

    def y(v):
        return T + plot_h - (v / vmax) * plot_h

    parts = [f'<svg viewBox="0 0 {W} {height}" xmlns="http://www.w3.org/2000/svg" '
             f'role="img" style="width:100%;height:auto;display:block">']
    # gridlines
    for i in range(5):
        v = vmax * i / 4
        yy = y(v)
        parts.append(f'<line x1="{L}" y1="{yy:.1f}" x2="{W - R}" y2="{yy:.1f}" '
                     f'stroke="#262c38" stroke-width="1"/>')
        label = fmt_cny(v) if money else fmt_tok(v)
        parts.append(f'<text x="{L - 8}" y="{yy + 4:.1f}" fill="#8b93a3" font-size="11" '
                     f'text-anchor="end">{label}</text>')
    n = len(days)
    slot = plot_w / max(n, 1)
    bw = max(4, min(30, slot * 0.62))
    # per-bar value labels only when there is room: few bars and a tall enough bar
    show_labels = n <= 32
    for i, d in enumerate(days):
        x = L + i * slot + (slot - bw) / 2
        cum = 0.0
        total = totals[d]
        for s in series:
            v = values.get((d, s), 0)
            if v <= 0:
                continue
            y0, y1 = y(cum), y(cum + v)
            h = max(1.0, y0 - y1)
            parts.append(f'<rect x="{x:.1f}" y="{y1:.1f}" width="{bw:.1f}" height="{h:.1f}" '
                         f'fill="{PROVIDER_COLORS.get(s, "#888")}" rx="1.5">'
                         f'<title>{d} · {s}: '
                         f'{fmt_cny(v) if money else fmt_tok(v) + " tokens"}</title></rect>')
            cum += v
        if total > 0 and show_labels and (T + plot_h - y(total)) >= 20:
            tip = fmt_cny(total) if money else fmt_tok(total) + " tok"
            parts.append(f'<text x="{x + bw / 2:.1f}" y="{y(total) - 5:.1f}" fill="#8b93a3" '
                         f'font-size="10" text-anchor="middle">{tip}</text>')
        # x labels: show first, last, and every ~7th day
        show = i in (0, n - 1) or (n > 14 and i % 7 == 6) or n <= 14
        if show:
            parts.append(f'<text x="{x + bw / 2:.1f}" y="{height - 8}" fill="#8b93a3" '
                         f'font-size="10" text-anchor="middle">{d[5:]}</text>')
    parts.append("</svg>")
    return "".join(parts)


def build_html(start, end, day_totals, model_totals, provider_totals, files_seen,
               month_totals=None):
    days = sorted(day_totals.keys())
    providers = [p for p in ("Codex", "Claude", "DeepSeek", "Antigravity", "Kimi", "其他")
                 if any((p == k[1]) for k in USAGE)]
    months = sorted(month_totals.keys()) if month_totals else []
    m_providers = [p for p in providers if any(p in month_totals[m]["providers"] for m in months)]
    month_tok_vals = {(m, p): month_totals[m]["providers"][p]["tok"]
                      for m in months for p in month_totals[m]["providers"]}
    month_cost_vals = {(m, p): month_totals[m]["providers"][p]["cny_eq"]
                       for m in months for p in month_totals[m]["providers"]}

    tok_vals = {(d, p): day_totals[d]["providers"][p]["tok"] for d in days for p in day_totals[d]["providers"]}
    cost_vals = {(d, p): day_totals[d]["providers"][p]["cny_eq"] for d in days for p in day_totals[d]["providers"]}

    grand = {
        "in_uncached": sum(c["in_uncached"] for c in USAGE.values()),
        "cache_read": sum(c["cache_read"] for c in USAGE.values()),
        "cache_write": sum(c["cache_write"] for c in USAGE.values()),
        "out": sum(c["out"] for c in USAGE.values()),
    }
    grand["total"] = sum(grand.values())
    total_usd = sum(c["cost_usd"] for c in USAGE.values())
    total_cny = sum(c["cost_cny"] for c in USAGE.values())
    total_turns = sum(c["turns"] for c in USAGE.values())
    cny_eq = total_usd * USD_TO_CNY + total_cny
    active_days = len([d for d in days if day_totals[d].get("__total_tok", 0) > 0])
    peak_day = max(days, key=lambda d: day_totals[d].get("__total_tok", 0)) if active_days else "-"

    now = datetime.now(CST).strftime("%Y-%m-%d %H:%M")
    h = [f"""<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Token 花费报告 {start:%Y-%m-%d} → {end:%Y-%m-%d}</title>
<style>{CSS}</style></head><body><div class="wrap">
<h1>Token 花费报告</h1>
<div class="sub">统计期间 {start:%Y-%m-%d} → {end:%Y-%m-%d}（CST 日界，与 App 一致）· 生成于 {now} ·
数据源：Codex / Claude / pi / dsh / kimi-code 本地会话日志（{files_seen} 个文件）</div>
<div class="cards">
  <div class="card"><div class="k">总 Token（输入+输出+缓存读写）</div>
    <div class="v">{fmt_tok(grand["total"])}</div>
    <div class="d">输入 {fmt_tok(grand["in_uncached"])} · 输出 {fmt_tok(grand["out"])}<br>
    缓存读 {fmt_tok(grand["cache_read"])} · 缓存写 {fmt_tok(grand["cache_write"])}</div></div>
  <div class="card"><div class="k">API 等价总花费（按官方价目折算）</div>
    <div class="v">{fmt_cny(cny_eq)}</div>
    <div class="d">≈ {fmt_usd(total_usd)}（Codex/Claude/DeepSeek/Kimi，×{USD_TO_CNY}）<br>
    + {fmt_cny(total_cny)}（DeepSeek，原生计价）</div></div>
  <div class="card"><div class="k">LLM 调用次数</div>
    <div class="v">{fmt_int(total_turns)}</div>
    <div class="d">Claude 请求按 requestId 与 message.id 合并</div></div>
  <div class="card"><div class="k">活跃天数 / 峰值日</div>
    <div class="v">{active_days} 天</div>
    <div class="d">峰值 {peak_day}（{fmt_tok(day_totals[peak_day]["__total_tok"] if peak_day in day_totals else 0)} tokens）</div></div>
</div>

<h2>每日 Token 消耗（按供应商堆叠）</h2>
<div class="chart">{stacked_bar_chart(days, providers, tok_vals)}
<div class="legend">""" + "".join(
        f'<span><span class="dot" style="background:{PROVIDER_COLORS[p]}"></span>{p} '
        f'{fmt_tok(provider_totals[p]["tok"])}</span>' for p in providers) + f"""</div></div>

<h2>按月汇总</h2>
<div class="chart">{stacked_bar_chart(months, m_providers, month_tok_vals, height=240)}
<div class="legend">""" + "".join(
        f'<span><span class="dot" style="background:{PROVIDER_COLORS[p]}"></span>{p}</span>'
        for p in m_providers) + f"""</div></div>

<h2>每日花费（折合人民币，API 价目等价）</h2>
<div class="chart">{stacked_bar_chart(days, providers, cost_vals, height=240, money=True)}</div>
"""]

    h.append(f"""
<h2>统计口径与注意事项</h2>
<div class="notes"><ul>
<li><b>统计范围</b>：{start:%Y-%m-%d} → {end:%Y-%m-%d}（2026 年内本地留存的全部记录，CST 日界，
与 App 一致）。各来源实际覆盖起点不同：Codex 2026-05-25 起、Claude 更早、pi 2026-08-10 起、
Kimi 2026-07-31 → 08-15（日志保留范围有限）。</li>
<li><b>Token 口径</b>：输入(未命中缓存)、缓存读、缓存写、输出(含 reasoning)四列相加；
reasoning 是输出的子集，不重复计入。Codex 日志的 input_tokens 含缓存部分，已做拆分。
Kimi 只计 usageScope=turn 的记录（session 级累计行不重复计）。</li>
<li><b>花费口径</b>：Codex / Claude 为订阅套餐，费用按官方 API 价目折算的"等价价值"（与 App 内
Plan value 同一价格表），并非现金支出；<b>DeepSeek 为真实按量支出</b>（pi 记录精确成本，dsh
与经 Claude Code 路由的调用按模型价目估算）；<b>Kimi（k3-256k）按 Moonshot 平台价 $3/$15、缓存命中 $0.30 每百万 token 估算</b>
（kimi-for-coding 为同一模型的套餐别名，按同价估算），Kimi Coding 套餐额度内实际不产生现金。</li>
<li><b>已知误差</b>：Claude 同一请求保留 Token 数最高的记录，未识别型号仅统计用量；dsh 的费用为估算值；Codex 逐轮
累加比日志自带累计账本高约 1%（失败轮次回冲）。Cursor / Gemini CLI / opencode 本地无可用
用量记录，未纳入。</li>
""" + ("""<li><b>调度重试</b>：同日同项目同提示词的重复会话（调度器反复拉起）未计入，
共 """ + fmt_tok(sum(v["tok"] for v in RETRY_EXCLUDED.values())) + " tokens ≈" +
     fmt_cny(sum(v["cost_usd"] for v in RETRY_EXCLUDED.values()) * USD_TO_CNY) + """，已剔除。</li>
"""
 if RETRY_EXCLUDED else "") + f"""
<li>汇率按 {USD_TO_CNY}（与 App 显示一致）。</li>
</ul></div>
</div></body></html>""")
    return "".join(h)


# ---------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--start", default=None, help="CST 起始日 YYYY-MM-DD（默认 2026-01-01）")
    ap.add_argument("--end", default=None, help="CST 结束日 YYYY-MM-DD（默认今天）")
    ap.add_argument("--out", default=None, help="输出 HTML 路径")
    args = ap.parse_args()

    try:
        start = (datetime.strptime(args.start, "%Y-%m-%d").replace(tzinfo=CST)
                 if args.start else DEFAULT_START)
        end = (datetime.strptime(args.end, "%Y-%m-%d").replace(tzinfo=CST)
               + timedelta(days=1, microseconds=-1) if args.end else datetime.now(CST))
    except (ValueError, OverflowError):
        ap.error("--start 和 --end 必须是有效的 YYYY-MM-DD 日期")
    if start.date() > end.date():
        ap.error("--start 不能晚于 --end")
    out = args.out or str(Path(__file__).resolve().parent.parent / "usage-report.html")

    n = {}
    n["codex"] = scan_codex(start, end)
    n["claude"] = scan_claude(start, end)
    n["pi"] = scan_pi(start, end)
    n["dsh"] = scan_dsh(start, end)
    n["antigravity"] = scan_antigravity(start, end)
    n["kimi"] = scan_kimi(start, end)
    files_seen = sum(n.values())

    # (day, provider) totals for charts and the daily table
    day_totals = defaultdict(lambda: {
        "providers": defaultdict(lambda: {"tok": 0, "usd": 0.0, "cny": 0.0, "cny_eq": 0.0}),
        "__total_tok": 0, "__total_cost": 0.0})
    provider_totals = defaultdict(lambda: {"tok": 0, "usd": 0.0, "cny": 0.0, "cny_eq": 0.0, "turns": 0})
    for (day, provider, model), c in USAGE.items():
        tok = c["in_uncached"] + c["cache_read"] + c["cache_write"] + c["out"]
        dt = day_totals[day]
        pv = dt["providers"][provider]
        pv["tok"] += tok
        pv["usd"] += c["cost_usd"]
        pv["cny"] += c["cost_cny"]
        pv["cny_eq"] = pv["usd"] * USD_TO_CNY + pv["cny"]
        dt["__total_tok"] += tok
        dt["__total_cost"] += c["cost_usd"] * USD_TO_CNY + c["cost_cny"]
        pt = provider_totals[provider]
        pt["tok"] += tok
        pt["usd"] += c["cost_usd"]
        pt["cny"] += c["cost_cny"]
        pt["turns"] += c["turns"]

    # monthly aggregation (chart + table)
    month_totals = defaultdict(lambda: {
        "providers": defaultdict(lambda: {"tok": 0, "usd": 0.0, "cny": 0.0, "cny_eq": 0.0}),
        "__total_tok": 0, "__total_cost": 0.0})
    for (day, provider, model), c in USAGE.items():
        tok = c["in_uncached"] + c["cache_read"] + c["cache_write"] + c["out"]
        month = day[:7]
        mt = month_totals[month]
        pv = mt["providers"][provider]
        pv["tok"] += tok
        pv["usd"] += c["cost_usd"]
        pv["cny"] += c["cost_cny"]
        pv["cny_eq"] = pv["usd"] * USD_TO_CNY + pv["cny"]
        mt["__total_tok"] += tok
        mt["__total_cost"] += c["cost_usd"] * USD_TO_CNY + c["cost_cny"]

    model_totals = sorted(USAGE.items(), key=lambda kv: -sum(
        kv[1][k] for k in ("in_uncached", "cache_read", "cache_write", "out")))

    html_doc = build_html(start, end, day_totals,
                          [((k[2], k[1]), c) for k, c in model_totals],
                          provider_totals, files_seen, month_totals)
    Path(out).write_text(html_doc, encoding="utf-8")

    # stdout summary for quick verification
    grand_total = sum(c["in_uncached"] + c["cache_read"] + c["cache_write"] + c["out"]
                      for c in USAGE.values())
    total_usd = sum(c["cost_usd"] for c in USAGE.values())
    total_cny = sum(c["cost_cny"] for c in USAGE.values())
    print(f"files scanned: {n}")
    print(f"window: {start:%Y-%m-%d} → {end:%Y-%m-%d} (CST)")
    print(f"total tokens: {grand_total:,}")
    for p in ("Codex", "Claude", "DeepSeek", "Antigravity", "Kimi", "其他"):
        pt = provider_totals.get(p)
        if pt:
            print(f"  {p:9s} tok={pt['tok']:>13,} turns={pt['turns']:>7,} "
                  f"usd=${pt['usd']:,.2f} cny=¥{pt['cny']:,.2f}")
    print(f"cost: ${total_usd:,.2f} + ¥{total_cny:,.2f} (≈¥{total_usd * USD_TO_CNY + total_cny:,.2f})")
    if RETRY_EXCLUDED:
        ex_tok = sum(v["tok"] for v in RETRY_EXCLUDED.values())
        ex_cost = sum(v["cost_usd"] for v in RETRY_EXCLUDED.values())
        print(f"excluded scheduler retries: {ex_tok:,} tok (≈¥{ex_cost * USD_TO_CNY:,.2f}) "
              f"on {len(RETRY_EXCLUDED)} days: " +
              ", ".join(f"{d}({v['sessions']})" for d, v in sorted(RETRY_EXCLUDED.items())))
    print(f"report: {out}")


if __name__ == "__main__":
    main()
