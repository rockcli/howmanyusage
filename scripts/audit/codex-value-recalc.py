#!/usr/bin/env python3
"""Recompute the Codex plan-value estimate from raw local data.

Why this exists: the app extrapolates `monthly = Σlocal cost / official used_percent`
(CodexValue.extrapolate). That assumes every quota point was earned by tokens in
`~/.codex/sessions`. On an account where part of the weekly quota is consumed by
surfaces that never touch this Mac's Codex client (Codex Cloud executor, remote
control, Dot), the ratio is diluted and the multiple collapses toward 1x.

This script reports both numbers side by side:
  * naive   = Σcost / Δpct            (what the app shows)
  * local   = Σcost / Δpct, counting only 15-minute bins in which the local client
              actually produced tokens (the community calibration in
              stakeswky/Balance docs/subscription-quota-value-algorithm.md §11/§12)

Read-only: parses rollout JSONL + the app's state.json. No network, no writes.

Usage:
  python3 scripts/audit/codex-value-recalc.py
"""

import collections
import datetime
import json
import sys
from pathlib import Path

# Direct execution starts with scripts/audit on the import path.
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
if __name__ == "__main__":
    sys.dont_write_bytecode = True  # Keep the CLI read-only when importing the shared parser.
from usage_report import codex_files, read_codex_session

HOME = Path.home()
STATE = HOME / ".config/howmanyusage/state.json"
APPLE_EPOCH_OFFSET = 978307200  # state.json encodes Date as seconds since 2001-01-01
BIN = datetime.timedelta(minutes=15)

PLAN_PRICE_USD = {"pro 5x": 100.0, "pro 20x": 200.0, "plus": 20.0}


def read_state():
    with open(STATE, encoding="utf-8") as handle:
        return json.load(handle)


def window_bounds(state):
    """(start, official used percent, reset) for the current Codex weekly window.

    Note the two encodings in state.json: `lastResetAt` stores a Unix epoch string,
    while `history[].ts` (and providerCache reset markers) are Date values encoded
    as seconds since 2001-01-01.
    """
    reset_raw = state.get("lastResetAt", {}).get("codex.weekly")
    reset = datetime.datetime.fromtimestamp(float(reset_raw)) if reset_raw else None
    start = reset - datetime.timedelta(days=7) if reset else None

    anchors = []
    for entry in state.get("history", []):
        pct = entry.get("codexWeekly")
        if pct is None:
            continue
        ts = datetime.datetime.fromtimestamp(entry["ts"] + APPLE_EPOCH_OFFSET)
        if start and ts < start:
            continue
        anchors.append((ts, float(pct)))
    anchors.sort()
    used = anchors[-1][1] if anchors else None
    if used is None:  # history trimmed/empty: fall back to the cached provider reading
        used = ((state.get("providerCache", {}).get("codex") or {}).get("weekly") or {}).get("usedPercent")
        used = float(used) if used is not None else None
    return start, used, reset, anchors


def collect_turns(start, end=None):
    """Collect canonical and legacy usage events inside the audit window."""
    lower = start.astimezone() if start is not None else None
    upper = end.astimezone() if end is not None else datetime.datetime.now().astimezone()
    response_ids = set()
    turns = []
    for path in codex_files(Path(HOME), lower):
        try:
            _, events = read_codex_session(path, lower, upper, response_ids)
        except OSError:
            continue
        for event in events:
            ts = event.ts.astimezone().replace(tzinfo=None)
            turns.append(dict(ts=ts, cost=event.cost, tokens=event.input + event.output,
                              model=event.model, pct=event.pct))
    turns.sort(key=lambda t: t["ts"])
    return turns


def split_by_local_activity(turns, anchors, start):
    """Attribute percent rises to 15-minute bins; split local vs external."""
    cost = collections.Counter()
    tokens = collections.Counter()
    models = collections.defaultdict(collections.Counter)
    for turn in turns:
        key = int((turn["ts"] - start).total_seconds() // BIN.total_seconds())
        cost[key] += turn["cost"]
        tokens[key] += turn["tokens"]
        models[key][turn["model"]] += 1

    rises = collections.Counter()
    previous = None
    for ts, pct in anchors:
        if previous is not None:
            delta = pct - previous[1]
            # Ignore resets and gaps longer than two sample intervals (attribution
            # would be meaningless); the app has the same blind spot.
            if 0 < delta <= 25 and (ts - previous[0]) <= datetime.timedelta(minutes=30):
                rises[int((ts - start).total_seconds() // BIN.total_seconds())] += delta
        previous = (ts, pct)

    local_points = external_points = 0
    local_cost = local_tokens = 0.0
    local_models = collections.Counter()
    for key in set(list(rises) + list(cost)):
        delta = rises.get(key, 0.0)
        if delta <= 0:
            continue
        if cost.get(key, 0.0) > 0:
            local_points += delta
            local_cost += cost[key]
            local_tokens += tokens[key]
            local_models.update(models[key])
        else:
            external_points += delta
    return dict(
        local_points=local_points,
        external_points=external_points,
        local_cost=local_cost,
        local_tokens=local_tokens,
        local_models=local_models,
    )


def report(rate_usd_per_point, label, plan="pro 5x"):
    weekly = rate_usd_per_point * 100
    monthly = weekly * 30.44 / 7
    price = PLAN_PRICE_USD.get(plan, 100.0)
    return "%-22s $%7.3f/point -> week $%8.2f -> month $%9.2f -> %5.1fx on %s ($%.0f)" % (
        label,
        rate_usd_per_point,
        weekly,
        monthly,
        monthly / price,
        plan,
        price,
    )


def main():
    state = read_state()
    start, used, reset, anchors = window_bounds(state)
    if start is None or not used:
        print("no Codex weekly window found in state.json")
        return
    turns = collect_turns(start, min(reset, datetime.datetime.now()))
    total_cost = sum(t["cost"] for t in turns)
    mix = collections.Counter(t["model"] for t in turns)

    print("Codex plan-value recalculation (read-only)")
    print("  window        : %s -> %s" % (start.strftime("%Y-%m-%d %H:%M"), reset.strftime("%Y-%m-%d %H:%M")))
    print("  official used : %.0f%%   (API samples: %d)" % (used, len(anchors)))
    print("  local turns   : %d priced, API-equivalent $%.2f" % (len(turns), total_cost))
    print("  model mix     : %s" % dict(mix.most_common(4)))
    print()

    naive = total_cost / used
    print(report(naive, "naive (what app shows)"))

    split = split_by_local_activity(turns, anchors, start)
    points = split["local_points"] + split["external_points"]
    if split["local_points"] > 0:
        local_rate = split["local_cost"] / split["local_points"]
        print(report(local_rate, "local-active bins only"))
        print()
        print("  local-active points : %.0f  ($%.2f, %s tokens, %.2fM tokens/point)"
              % (split["local_points"], split["local_cost"],
                 format(int(split["local_tokens"]), ","),
                 split["local_tokens"] / split["local_points"] / 1e6))
        print("  top models there    : %s" % dict(split["local_models"].most_common(3)))
    if points:
        print("  no-local-spend points: %.0f of %.0f  (%.0f%% of this window has no local token behind it)"
              % (split["external_points"], points, 100 * split["external_points"] / points))
    print()
    print("  Note: the local-active rate is still a lower bound — concurrent non-local")
    print("  burn inside an active bin inflates the denominator (fewer $ per point).")


if __name__ == "__main__":
    main()
