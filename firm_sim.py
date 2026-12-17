"""Replay David's backtest trades through real prop firms' evaluation rules.

Usage: python3 firm_sim.py

Rules as published (drawdown/daily/min days: pipster.io database checked 2026-09-28; targets cross-checked,
'?' = sources conflict). Every attempt starts on a different trading day; a 2-step's phase 2 starts fresh
the next day. The bot stops 1 % before every limit (like David's guards). Reports, per firm, the risk that
passes most often inside 21 trading days (~30 calendar days) and the risk that passes most often with no
time limit (cut at 150 trading days).

ponytail: closed-trade replay at David's free-run R-multiples; daily loss measured from the day's start
equity for every firm; no account-issue delay between phases; gaps/slippage not modelled.
"""
import os
import statistics
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
os.chdir(os.path.dirname(os.path.abspath(__file__)))
from challenge_sim import read_trades

B = 25_000.0
BUFFER = 0.01

# name: (phase targets, daily, max dd, dd type, min trading days, min profitable days, best-day cap of total profit)
# dd type: static | lock (trails the peak, stops at the start balance) | trail (trails forever) | eod (FTMO: trails day-start balance)
FIRMS = {
    "FTMO 2-Step":                ((.10, .05), .05, .10, "static", 4, 0, None),
    "FundedNext Stellar 2-Step":  ((.08, .05), .05, .10, "static", 5, 0, None),
    "FundingPips 2-Step":         ((.08, .05), .05, .10, "static", 3, 0, None),
    "The5ers High Stakes":        ((.10, .05), .05, .10, "static", 0, 3, None),
    "Goat Funded 2-Step":         ((.08, .06), .05, .10, "static", 3, 0, None),
    "Maven 2-Step (?)":           ((.08, .05), .04, .08, "static", 0, 3, None),
    "Alpha Pro 8% (?)":           ((.08, .05), .04, .08, "static", 3, 0, None),
    "FTMO 1-Step":                ((.10,), .03, .10, "eod", 0, 0, .50),
    "FundedNext Stellar 1-Step":  ((.10,), .03, .06, "static", 2, 0, None),
    "Goat Funded 1-Step":         ((.10,), .03, .06, "static", 3, 0, None),
    "The5ers Hyper Growth":       ((.10,), .03, .06, "static", 0, 0, None),
    "Alpha One 10%":              ((.10,), .04, .06, "lock", 1, 0, .40),
    "Blue Guardian 1-Step":       ((.09,), .04, .06, "lock", 0, 3, None),
    "E8 One (?)":                 ((.09,), .04, .06, "lock", 1, 0, None),
    "FXIFY One Phase":            ((.10,), .03, .06, "lock", 5, 0, None),
    "Maven 1-Step":               ((.08,), .03, .05, "trail", 0, 0, None),
    "Your current rules":         ((.10,), .04, .07, "trail", 0, 3, None),
}
RISKS = (0.0025, 0.005, 0.0075, 0.01, 0.0125, 0.015, 0.02, 0.025, 0.03)


def phase(trades, risk, target, daily, dd, kind, min_days, min_good, best_cap):
    """One phase from trades[0]. Returns (result, index of the next unused trade, trading days used)."""
    eq = peak = B
    day, day_ref, day_pl, days, good, best, i = None, B, 0.0, 0, 0, 0.0, 0
    eod_peak = B
    for i, (t, r) in enumerate(trades):
        if t.date() != day:
            if day is not None:
                good += day_pl >= B * 0.005
                best = max(best, day_pl)
            day, day_ref, day_pl, days = t.date(), eq, 0.0, days + 1
            eod_peak = max(eod_peak, eq)
        dd_floor = {"static": B - B * dd,
                    "lock": min(peak - B * dd, B),
                    "trail": peak - B * dd,
                    "eod": eod_peak - B * dd}[kind]
        floor = max(day_ref - B * daily, dd_floor) + B * BUFFER
        stake = min(B * risk, eq - floor)
        if stake < B * risk * 0.1:
            if eq - dd_floor - B * BUFFER < B * risk * 0.1:
                return "stuck", i, days
            continue
        eq += r * stake
        day_pl += r * stake
        peak = max(peak, eq)
        profit = eq - B
        if (profit >= B * target - 1e-6 and days >= min_days
                and good + (day_pl >= B * 0.005) >= min_good
                and (best_cap is None or max(best, day_pl) <= best_cap * profit)):
            return "pass", i + 1, days
    return "open", len(trades), days


def evaluation(trades, risk, rules, max_days):
    """Whole evaluation (all phases). Returns ('pass', trading days) or (other, days)."""
    targets, *rest = rules
    used_days = 0
    for target in targets:
        res, nxt, days = phase(trades, risk, target, *rest)
        used_days += days
        if res != "pass":
            return res, used_days
        if used_days > max_days:
            return "slow", used_days
        last = trades[nxt - 1][0].date()
        trades = [x for x in trades[nxt:] if x[0].date() > last]     # next phase starts the next day
    return ("pass", used_days) if used_days <= max_days else ("slow", used_days)


def rate(trades, risk, rules, max_days, starts):
    res = [evaluation([x for x in trades if x[0].date() >= s], risk, rules, max_days) for s in starts]
    passed = [d for r, d in res if r == "pass"]
    return len(passed) / len(res), (statistics.median(passed) if passed else None)


def _check():
    from datetime import datetime
    d = lambda day: datetime(2026, 1, day, 12)
    one_r_a_day = [(d(i), 1.0) for i in range(1, 29)]
    # +1R ($250) a day at 1 %: 10 % target on day 10
    assert evaluation(one_r_a_day, 0.01, FIRMS["FundedNext Stellar 1-Step"], 99) == ("pass", 10)
    # 2-step 10 % + 5 %: 10 days, then 5 days from a fresh balance
    assert evaluation(one_r_a_day, 0.01, FIRMS["FTMO 2-Step"], 99) == ("pass", 15)
    # a 10R day breaks FTMO 1-Step's 50 % best-day cap until total profit doubles it
    assert evaluation([(d(1), 10.0)] + one_r_a_day[1:], 0.01, FIRMS["FTMO 1-Step"], 99)[0] == "pass"
    assert phase([(d(1), 10.0)], 0.01, .10, .03, .10, "eod", 0, 0, .5)[0] == "open"


if __name__ == "__main__":
    _check()
    david = read_trades("backtests/2026-12-03/david_free.htm", of_balance=True)
    last = david[-1][0].date()
    starts = sorted({t.date() for t, _ in david if (last - t.date()).days >= 220})
    print(f"David, {len(david)} trades, {len(starts)} start days\n")
    print(f"{'firm':28s} | {'fastest: pass in 30 days':28s} | {'safest: pass, no time limit':34s}")
    for name, rules in FIRMS.items():
        fast = max(((rate(david, rk, rules, 21, starts), rk) for rk in RISKS), key=lambda x: x[0][0])
        safe = max(((rate(david, rk, rules, 150, starts), rk) for rk in RISKS), key=lambda x: (round(x[0][0], 2), -(x[0][1] or 999)))
        (fp, fm), frk = fast
        (sp, sm), srk = safe
        print(f"{name:28s} | {fp*100:4.0f}% at {frk*100:4.2f}% risk         | {sp*100:4.0f}% at {srk*100:4.2f}% risk, median {sm} days")
