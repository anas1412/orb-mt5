# Data files

The raw bars are here, and so is every script that turns them into the rest. You
do not need MetaTrader to reproduce any of this — only to regenerate the raw
bars themselves, which is what `BarDump.mq5` does.

## bars_XAUUSD_2024_2026.csv

**The raw input. Everything else here is derived from this file.**

803,704 one-minute bars, 2 Jan 2024 to 16 Sep 2026, broker hours 01 to 23
(broker is UTC+3 in summer, UTC+2 in winter, so this covers roughly 22:00 to
16:00 UTC). Exported from MetaTrader with `BarDump.mq5`; the most recent ~30 days come from
`SyncDump.mq5` on a live chart and carry all 24 hours.

    time,open,high,low,close,ticks,volume
    2024.01.02 01:05,2063.10,2063.35,2062.95,2063.20,88,0

`time` is broker time, not UTC. `ticks` is tick volume, populated on every row.
`volume` is real volume, always 0 — the broker does not report it for CFDs, so
tick count is the only activity measure available.

45 MB, plain CSV, no compression. It is in the repo so you never need
MetaTrader or a broker feed to rebuild anything below it.

## sessions_2024_2026.csv

One row per Asia session, 696 of them. **This is the dataset for session-quality
modelling** — the question of whether a session is worth trading at all, rather
than which trades to filter.

Built by `build_sessions.py` from raw M1 bars.

| Feature (known at 00:15 UTC) | Meaning |
|---|---|
| `range_high` `range_low` `range_usd` | the 15-minute box |
| `price_ref` | close of the 00:14 candle, the reference price |
| `range_pct` | `range_usd / price_ref * 100` |
| `close_pos` | where the 00:14 candle closed in the box, 0 = low, 1 = high |
| `range_ticks` | tick volume during the range, an activity proxy |
| `range_dir` | last close minus first open across the range |
| `prev_range_pct` `med5_range_pct` `med20_range_pct` | rolling context, prior sessions only |
| `dow` | weekday |

| Label (what happened after) | Meaning |
|---|---|
| `broke` `break_min` `break_dir` | first M1 close outside the box, by 00:29 |
| `same_half` | did the break match the half the range closed in |
| `traded_by_ea` | would the EA have taken it |
| `R` `exit_kind` `spread_pts` | realised result, where one exists |

**No lookahead.** Every feature is computable at 00:15 UTC, before any entry
decision exists. The rolling columns use earlier sessions only.

**It reproduces the EA.** Filter to 2026 and Monday–Thursday: 147 eligible
sessions, 75 trades, 52.0% win rate, +0.582 R per trade, +43.6 R total —
identical to the MT5 backtest, reached from raw bars by a separate path.

**Rows cover Monday–Friday; the EA trades Monday–Thursday.** Filter on `dow`
before comparing.

<!-- replayed:start -->
Every row in both trade files came from the Strategy Tester.
<!-- replayed:end -->

## trades_live_config.csv

274 trades, the configuration actually traded: half-of-the-range filter on at
0.50, Friday off, stop at the midpoint, 2R target, stop move +0.5R → −0.5R,
90-minute cap. 79 of these are 2026, and they are the headline numbers.

## trades_all_breaks.csv

371 trades, same configuration with the half filter **off**, so every break that
happened carries its outcome. Use this when you need both classes — the trades
the filter allowed and the ones it rejected.

Columns in both: `entry_time`, `range_pts`, `spread_pts`, `mins_after_range`,
`dir`, `entry`, `sl`, `risk_money`, `profit_money`, `R`, `exit`, `close_pos`.

Note `close_pos` here is direction-adjusted — already flipped for sells, so
≥ 0.50 always means "broke the half it closed in". In
`sessions_2024_2026.csv` it is raw, 0 = low and 1 = high. Different conventions,
same idea.

## A caveat on all of it

`R` divides realised money by the price risk at entry. Commission is inside the
money but not inside the risk, so a clean full stop reads about −1.03 to −1.05 R
rather than exactly −1.00.
