"""Replay a bot's backtest trades as funded-challenge attempts.

Usage: python3 challenge_sim.py <mt5 report .htm> [--of-balance] [risk% ...]

Reads the closed deals from an MT5 Strategy Tester HTML report (a run with the
bot's own rule guards OFF, so every signal is in it), turns each into an
R-multiple, then starts a challenge on every trading day and replays the
trades under the 1-step $25k rules: 10 % target with 3 profitable days
(>= 0.5 % net each), 4 % daily loss from the day's start, 7 % trailing
drawdown from the peak, stopping 1 % before each limit like the bots do.

ponytail: closed-trade granularity; intraday floating losses beyond the stop
(gaps, slippage) aren't modelled, so real breaches can be a bit more common.
"""
import html
import re
import statistics
import sys
from datetime import datetime

BASE = 25_000.0
TARGET, MIN_DAYS, DAY_PROFIT = 0.10, 3, 0.005
DAILY, TRAIL, BUFFER = 0.04, 0.07, 0.01
RISK_AT_TEST = 0.01   # risk per trade the backtest ran with (% of BASE)


def read_trades(path, of_balance=False):
    """[(datetime, R)] for every closing deal, R = net P/L / risk at test time.

    of_balance: the bot risked RISK_AT_TEST of its balance before the trade (David),
    not of BASE (Lancy)."""
    raw = open(path, "rb").read()
    text = raw.decode("utf-16") if raw[:2] in (b"\xff\xfe", b"\xfe\xff") else raw.decode("utf-8", "replace")
    deals = text[text.find(">Deals<"):]
    trades = []
    for row in re.findall(r"<tr[^>]*>(.*?)</tr>", deals, re.S):
        cells = [html.unescape(re.sub(r"<[^>]+>", "", c)).strip() for c in re.findall(r"<td[^>]*>(.*?)</td>", row, re.S)]
        if len(cells) < 12 or cells[4] not in ("out", "in/out"):
            continue
        num = lambda s: float(s.replace(" ", "").replace("\xa0", "") or 0)
        net = num(cells[8]) + num(cells[9]) + num(cells[10])   # commission + swap + profit
        risk_money = (num(cells[11]) - net) * RISK_AT_TEST if of_balance else BASE * RISK_AT_TEST
        trades.append((datetime.strptime(cells[0], "%Y.%m.%d %H:%M:%S"), net / risk_money))
    return trades


def attempt(trades, risk):
    """Run one challenge over trades; returns ('pass'|'fail'|'stuck'|'open', trading days used)."""
    eq = hwm = BASE
    day, day_ref, day_pl, good_days, days = None, BASE, 0.0, 0, 0
    for t, r, *own in trades:                         # (t, r, risk) overrides risk per trade
        rk = own[0] if own else risk
        if t.date() != day:
            if day is not None and day_pl >= BASE * DAY_PROFIT:
                good_days += 1
            day, day_ref, day_pl, days = t.date(), eq, 0.0, days + 1
        floor = max(day_ref - BASE * DAILY, hwm - BASE * TRAIL) + BASE * BUFFER
        stake = min(BASE * rk, eq - floor)            # the bots shrink size to the room left
        if stake < BASE * rk * 0.1:                    # under ~0.01 lot: no trade
            if eq - (hwm - BASE * TRAIL + BASE * BUFFER) < BASE * rk * 0.1:
                return "stuck", days                   # trailing floor never moves down: dead attempt
            continue
        pl = r * stake
        eq += pl
        day_pl += pl
        hwm = max(hwm, eq)
        if eq <= day_ref - BASE * DAILY or eq <= hwm - BASE * TRAIL:
            return "fail", days
        if eq >= BASE + BASE * TARGET - 1e-6 and good_days + (day_pl >= BASE * DAY_PROFIT) >= MIN_DAYS:
            return "pass", days
    return "open", days


def simulate(trades, risk, min_runway_days=120):
    """Start an attempt on every trading day that has min_runway_days of data after it."""
    last = trades[-1][0].date()
    starts = sorted({x[0].date() for x in trades if (last - x[0].date()).days >= min_runway_days})
    results = [attempt([x for x in trades if x[0].date() >= s], risk) for s in starts]
    passed = [d for res, d in results if res == "pass"]
    n = len(results)
    return {
        "risk %": risk * 100 if risk else "per trade",
        "attempts": n,
        "pass %": round(100 * len(passed) / n, 1) if n else 0,
        "fail %": round(100 * sum(res == "fail" for res, _ in results) / n, 1) if n else 0,
        "stuck %": round(100 * sum(res == "stuck" for res, _ in results) / n, 1) if n else 0,
        "unfinished %": round(100 * sum(res == "open" for res, _ in results) / n, 1) if n else 0,
        "median trading days to pass": statistics.median(passed) if passed else None,
    }


def summary(trades):
    rs = [r for _, r in trades]
    wins = [r for r in rs if r > 0]
    losses = [r for r in rs if r <= 0]
    return {
        "trades": len(rs),
        "win %": round(100 * len(wins) / len(rs), 1) if rs else 0,
        "avg R": round(statistics.mean(rs), 3) if rs else 0,
        "total R": round(sum(rs), 1),
        "profit factor": round(sum(wins) / -sum(losses), 2) if losses and sum(losses) else None,
    }


def _check():
    d = lambda day: datetime(2026, 1, day, 12)
    # 1R winners every day: +$250 a day reaches +10 % on day 10 with 10 profitable days
    assert attempt([(d(i), 1.0) for i in range(1, 25)], 0.01) == ("pass", 10)
    # five 1R losers in one day: the daily guard (3 % room) stops it before -4 %
    assert attempt([(d(1), -1.0)] * 5, 0.01)[0] == "open"
    # six 1R losers over two days: the trailing floor (6 % down) leaves no room for good
    assert attempt([(d(1), -1.0)] * 3 + [(d(2), -1.0)] * 4, 0.01) == ("stuck", 2)
    # one 5R loser at 1 % risk blows the 4 % daily limit
    assert attempt([(d(1), -5.0)], 0.01) == ("fail", 1)
    # per-trade risk overrides: a 5R loser at 0.5 % stays inside the daily limit
    assert attempt([(d(1), -5.0, 0.005)], 0.01)[0] == "open"


if __name__ == "__main__":
    _check()
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    args = sys.argv[2:]
    trades = read_trades(sys.argv[1], "--of-balance" in args)
    print(summary(trades))
    for risk in [float(x) / 100 for x in args if x != "--of-balance"] or [0.005, 0.01, 0.015, 0.02, 0.03]:
        print(simulate(trades, risk))
