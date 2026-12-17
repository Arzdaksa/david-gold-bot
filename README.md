![David](docs/cover.jpg)

# David, the gold bot

**An MT5 expert advisor that trades XAUUSD on M15 from scored fair-value gaps, with prop-firm risk rules built in.**

```
● live           FTMO 1-Step practice run, demo account, 1 % risk per trade
● nightly check  mon–fri 23:30, Claude reads the account and writes the journal
```

> Every result in this repo is from a **demo account or a backtest**. Nothing here is financial advice.

## How it trades

1. A three-candle **fair-value gap** forms on M15 and must be at least 0.2 × ATR(14)
2. Each gap gets a **score**: gap size, the displacement candle's body, the daily trend, its age, and order-block confluence
3. Good gaps get a **limit order**: the stop sits 2.5 × ATR beyond the gap, the target at 1.5 R
4. A **guard** sits above every prop-firm limit: daily loss, trailing drawdown from the equity peak, a leverage cap, and a 1 % safety buffer. At the floor David closes everything and stops for the day

## What's here

| Path | What it does |
| --- | --- |
| [`FvgGoldPro.mq5`](FvgGoldPro.mq5) | The EA |
| [`firm_sim.py`](firm_sim.py) | Replays backtest trades through real prop firms' published evaluation rules |
| [`challenge_sim.py`](challenge_sim.py) | Replays the trades as funded-challenge attempts: pass rate and days to target per risk level |
| [`backtests/`](backtests) | Strategy Tester reports and write-ups |

## How it fits together

<!--diagram:david-->
```mermaid
flowchart LR
  n00["MT5<br/><small>every M15 candle</small>"]
  n10["Fair-value gap<br/><small>≥ 0.2 × ATR</small>"]
  n20["Gap score<br/><small>trend, size, age</small>"]
  n30["Risk guard<br/><small>prop-firm limits</small>"]
  n40["Limit order<br/><small>1% risk</small>"]
  n50["Target<br/><small>1.5R</small>"]
  n51["Stop<br/><small>2.5 × ATR</small>"]
  n00 --> n10
  n10 --> n20
  n20 --> n30
  n30 --> n40
  n40 --> n50
  n40 --> n51
  classDef in fill:#1f1b16,color:#f7f4ee,stroke:#1f1b16
  classDef tool fill:#2f6bff,color:#ffffff,stroke:#2f6bff
  classDef out fill:#13804a,color:#ffffff,stroke:#13804a
  class n00 in
  class n10,n20,n30,n40 tool
  class n50,n51 out
```
<!--/diagram-->

**Stack** · MQL5 · Python · MetaTrader 5 under Wine · MT5 MCP

---

<sub>Part of <a href="https://arzdaksa.github.io">the Factory</a> · <a href="https://github.com/Arzdaksa/factory">factory</a> · <a href="https://github.com/Arzdaksa/video-pipeline">video-pipeline</a> · <a href="https://github.com/Arzdaksa/david-gold-bot">david-gold-bot</a> · <a href="https://github.com/Arzdaksa/glide">glide</a> · <a href="https://github.com/Arzdaksa/mymoneymove">mymoneymove</a></sub>
