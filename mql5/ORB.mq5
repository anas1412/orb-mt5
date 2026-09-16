//+------------------------------------------------------------------+
//| ORB.mq5                                                          |
//| Opening range breakout.                                          |
//|                                                                  |
//| Builds a high/low range over a window that starts at a fixed wall |
//| clock time in a chosen city, then trades the break of it.         |
//|                                                                  |
//| Session times resolve through TimeZones.mqh, so the range opens   |
//| at the same local moment year round and the host clock is never   |
//| consulted. Identical results on Windows and on Wine.              |
//+------------------------------------------------------------------+
#property strict

#include <Trade/Trade.mqh>
#include <TimeZones.mqh>

enum ENUM_ENTRY_MODE
  {
   ENTRY_MARKET_ON_CLOSE,  // signal bar closes past the level -> market
   ENTRY_STOP_AT_LEVEL,    // stop order resting at the level
   ENTRY_LIMIT_RETEST,     // close past the level -> limit back at it
   ENTRY_FIRST_CANDLE      // no break: trade the range's own direction at its close
  };

enum ENUM_SL_MODE
  {
   SL_PERCENT_OF_RANGE,    // 50 = midpoint, 100 = opposite side, 0 = at the level
   SL_FIXED_POINTS
  };

enum ENUM_TP_MODE
  {
   TP_RR,
   TP_FIXED_POINTS,
   TP_RANGE_MULTIPLE,
   TP_NONE
  };

enum ENUM_LOT_MODE
  {
   LOT_FIXED,
   LOT_RISK_PERCENT,
   LOT_RISK_MONEY        // fixed cash risk -- does not compound
  };

input bool             InpShowPanel       = true;          // Show the on-chart control panel

input group                 "Session"
input ENUM_SESSION_TZ  InpTimeZone        = TZ_UTC;        // Session timezone
input int              InpStartHour       = 0;             // Session start hour (in that zone)
input int              InpStartMinute     = 0;             // Session start minute
input int              InpRangeMinutes    = 15;            // Range length (minutes)
input ENUM_TIMEFRAMES  InpSignalTF        = PERIOD_M1;     // Signal timeframe
input int              InpNoEntryAfterMin = 15;            // No entry after (min from range close, 0=off)
input int              InpForceCloseMin   = 360;           // Force close all (min from range close, 0=off)
input int              InpMaxHoldMinutes  = 90;            // Max hold per position (min from its fill, 0=off)

input group                 "Broker time"
input int              InpWinterOffset    = 2;             // Broker winter offset (hours ahead of UTC)
input bool             InpFollowsUSDST    = true;          // Broker uses US DST dates (false = EU)

input group                 "Entry"
input ENUM_ENTRY_MODE  InpEntryMode       = ENTRY_MARKET_ON_CLOSE;  // Entry mode
input int              InpMaxTradesPerDay = 1;             // Max trades per day
input double           InpMaxSpreadPoints = 0;             // Max spread (points, 0=off)
input double           InpMinRangePoints  = 0;             // Min range size (points, 0=off)
input double           InpMinRangePercent = 0.14;          // Min range size (percent of price, 0=off)
input double           InpMaxRangePoints  = 0;             // Max range size (points, 0=off)
input int              InpRangeLookback   = 0;             // Rolling filter: sessions to compare against (0=off)
input double           InpMinRangeRatio   = 1.25;          // Rolling filter: range must be this x the median
input double           InpMinClosePos     = 0.50;          // Trade only the half the range closed in (0.50=midpoint, 0=off)
input bool             InpYdayFilter      = false;         // Skip breaks against yesterday's daily candle (off: not in the published config)
input double           InpYdayMinBody     = 30.0;          // ...only when that candle's body is at least this (price units)
input bool             InpTradeLongs      = true;          // Trade upside breaks
input bool             InpTradeShorts     = true;          // Trade downside breaks
input bool             InpTradeMon        = true;          // Trade Monday
input bool             InpTradeTue        = true;          // Trade Tuesday
input bool             InpTradeWed        = true;          // Trade Wednesday
input bool             InpTradeThu        = true;          // Trade Thursday
input bool             InpTradeFri        = false;         // Trade Friday (off: only losing day of the week)

input group                 "Stop loss"
input ENUM_SL_MODE     InpSLMode          = SL_PERCENT_OF_RANGE;    // SL mode
input double           InpSLPercentOfRange= 50.0;          // SL percent of range (50=midpoint, 100=far side)
input double           InpSLFixedPoints   = 0;             // SL fixed distance (points)

input group                 "Stop management"
input double           InpStopMoveAtR     = 0.5;           // Move stop when trade reaches (R, 0=off)
input double           InpStopMoveToR     = -0.5;          // Move stop to (R: 0=entry, -0.5=half risk left)

input group                 "Take profit"
input ENUM_TP_MODE     InpTPMode          = TP_RR;         // TP mode
input double           InpRR              = 2.0;           // Reward:risk multiple
input double           InpTPFixedPoints   = 0;             // TP fixed distance (points)
input double           InpTPRangeMultiple = 1.0;           // TP as multiple of range size

input group                 "Risk"
input ENUM_LOT_MODE    InpLotMode         = LOT_RISK_PERCENT;       // Lot sizing mode
input double           InpLots            = 0.01;          // Fixed lot size
input double           InpRiskPercent     = 2.0;           // Risk per trade (percent of balance)
input double           InpRiskMoney       = 100.0;         // Risk per trade (account currency, LOT_RISK_MONEY)
input double           InpMaxDailyLossPct = 3.5;           // Stop opening trades once down this much today (0=off)
input long             InpMagic           = 20260821;      // Magic number

input group                 "Analysis"
input bool             InpWriteCsv        = true;          // Write one CSV row per trade (Common\\Files)

CTrade   g_trade;
double   g_point;
int      g_digits;

//--- session state. Every field is rebuilt from history, never trusted
//--- across a restart. See RefreshSession().
datetime g_sessionStart = 0;
datetime g_rangeEnd     = 0;
double   g_rangeHigh    = 0;
double   g_rangeLow     = 0;
bool     g_rangeReady   = false;
double   g_rangeLastClose = 0;   // close of the range's final bar, for the half-of-the-range rule
double   g_rangeFirstOpen = 0;   // open of the range's first bar, for ENTRY_FIRST_CANDLE
bool     g_daySkipped   = false;
datetime g_lastSignalBar= 0;

//--- CSV trade log. Written to the terminal's Common\Files so the path is
//--- the same under the tester, live, Windows and Wine.
int      g_csv          = INVALID_HANDLE;
ulong    g_openTicket   = 0;      // position we are waiting to see close
double   g_openRange    = 0;      // its context, captured at entry
double   g_openSpread   = 0;
double   g_openRisk     = 0;
double   g_openEntry    = 0;
double   g_openSL       = 0;
bool     g_openIsBuy    = false;
datetime g_openTime     = 0;
int      g_openMinsLate = 0;      // minutes from range close to the entry
double   g_openClosePos = 0;      // where in the range it closed, 0-1 toward the traded side

//--- Live settings. Seeded from the inputs in OnInit, then owned by the panel.
//    MQL5 inputs are read-only at runtime, so anything the panel edits needs a
//    mutable home. The panel only lets these change while trading is OFF and
//    flat, so no open position can ever see one of them move underneath it.
bool             g_tradingOn  = false;   // safety: nothing trades until you switch it on
ENUM_LOT_MODE    g_lotMode    = LOT_RISK_PERCENT;
double           g_riskPercent = 2.0;
double           g_riskMoney   = 100.0;
double           g_rr          = 2.0;
double           g_moveAtR     = 0.5;
double           g_moveToR     = -0.5;
bool             g_stopMoveOn  = true;
int              g_startHour   = 0;
int              g_startMinute = 0;
int              g_rangeMinutes = 15;
int              g_noEntryAfterMin = 15;
bool             g_ydayFilter  = false;
double           g_ydayMinBody = 30.0;

#include <Panel.mqh>

//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpRangeMinutes <= 0)
     {
      Print("RangeMinutes must be positive");
      return INIT_PARAMETERS_INCORRECT;
     }
   if(InpStartHour < 0 || InpStartHour > 23 || InpStartMinute < 0 || InpStartMinute > 59)
     {
      Print("session start is not a valid wall clock time");
      return INIT_PARAMETERS_INCORRECT;
     }
   if(InpLotMode == LOT_RISK_PERCENT && InpRiskPercent <= 0)
     {
      Print("RiskPercent must be positive");
      return INIT_PARAMETERS_INCORRECT;
     }
   if(InpSLMode == SL_FIXED_POINTS && InpSLFixedPoints <= 0)
     {
      Print("SLFixedPoints must be positive in that SL mode");
      return INIT_PARAMETERS_INCORRECT;
     }

   g_point  = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   g_digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);

   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetTypeFillingBySymbol(_Symbol);
   g_trade.SetMarginMode();

   if(InpWriteCsv)
     {
      // Separate files for tester and live. They share Common\Files, and a
      // live instance re-initialising mid-backtest would otherwise truncate
      // the tester's output — which is exactly what happened the first time.
      const string name = StringFormat("ORB_%s_%I64d%s.csv", _Symbol, InpMagic,
                                       MQLInfoInteger(MQL_TESTER) ? "_tester" : "_live");

      // Append rather than truncate, so a recompile or a reload does not
      // discard the run so far.
      g_csv = FileOpen(name, FILE_READ|FILE_WRITE|FILE_CSV|FILE_ANSI|FILE_COMMON, ',');
      if(g_csv == INVALID_HANDLE)
         PrintFormat("could not open %s for writing: %d", name, GetLastError());
      else
        {
         const bool fresh = (FileSize(g_csv) == 0);
         FileSeek(g_csv, 0, SEEK_END);
         if(fresh)
            FileWrite(g_csv, "entry_time", "range_pts", "spread_pts", "mins_after_range",
                             "dir", "entry", "sl", "risk_money", "profit_money", "R", "exit",
                          "close_pos");
         PrintFormat("trade log: %s", name);
        }
     }

   // A recompile reloads the EA mid-session and wipes everything above.
   // Rebuild immediately rather than waiting for the next tick, so a
   // reload during the range window cannot lose the range.
   RefreshSession(TimeCurrent());

   // Seed the live settings from the inputs. PanelInit may then replace them
   // with whatever was last set on this chart.
   g_lotMode     = InpLotMode;
   g_riskPercent = InpRiskPercent;
   g_riskMoney   = InpRiskMoney;
   g_rr          = InpRR;
   g_moveAtR     = InpStopMoveAtR;
   g_moveToR     = InpStopMoveToR;
   g_stopMoveOn  = (InpStopMoveAtR > 0);
   g_startHour   = InpStartHour;
   g_startMinute = InpStartMinute;
   g_rangeMinutes    = InpRangeMinutes;
   g_noEntryAfterMin = InpNoEntryAfterMin;
   g_ydayFilter  = InpYdayFilter;
   g_ydayMinBody = InpYdayMinBody;
   PanelInit(InpMagic, InpShowPanel);

   return INIT_SUCCEEDED;
  }

//+------------------------------------------------------------------+
//| Panel clicks and edits. The panel owns its own objects, so this   |
//| just forwards.                                                    |
//+------------------------------------------------------------------+
void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
  {
   PanelEvent(id, lparam, dparam, sparam);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   PanelDeinit();
   if(g_csv != INVALID_HANDLE)
     {
      FileClose(g_csv);
      g_csv = INVALID_HANDLE;
     }
  }

//+------------------------------------------------------------------+
//| A tracked position has closed: pull its realised result from the  |
//| deal history and write the row. Called every tick, but does work  |
//| only on the tick after a close.                                   |
//+------------------------------------------------------------------+
void FlushClosedTrade()
  {
   if(g_openTicket == 0)
      return;
   if(PositionSelectByTicket(g_openTicket))
      return;                       // still open

   double profit = 0;
   string exit   = "";
   if(HistorySelectByPosition(g_openTicket))
      for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
        {
         const ulong t = HistoryDealGetTicket(i);
         if(t == 0)
            continue;
         profit += HistoryDealGetDouble(t, DEAL_PROFIT)
                 + HistoryDealGetDouble(t, DEAL_COMMISSION)
                 + HistoryDealGetDouble(t, DEAL_SWAP);
         if(HistoryDealGetInteger(t, DEAL_ENTRY) == DEAL_ENTRY_OUT && exit == "")
            exit = HistoryDealGetString(t, DEAL_COMMENT);
        }

   if(g_csv != INVALID_HANDLE && g_openRisk > 0)
      FileWrite(g_csv,
                TimeToString(g_openTime, TIME_DATE|TIME_MINUTES),
                DoubleToString(g_openRange, 0),
                DoubleToString(g_openSpread, 0),
                IntegerToString(g_openMinsLate),
                g_openIsBuy ? "buy" : "sell",
                DoubleToString(g_openEntry, g_digits),
                DoubleToString(g_openSL, g_digits),
                DoubleToString(g_openRisk, 2),
                DoubleToString(profit, 2),
                DoubleToString(profit / g_openRisk, 3),
                exit,
                DoubleToString(g_openClosePos, 3));
   if(g_csv != INVALID_HANDLE)
      FileFlush(g_csv);

   g_openTicket = 0;
  }


//+------------------------------------------------------------------+
//| The range as it stands right now, and whether it clears the       |
//| minimum, for the panel.                                           |
//|                                                                   |
//| Read from CLOSED M1 bars, the same way BuildRange does, so the     |
//| number on the chart is the number the rule will use. Accumulating  |
//| it tick by tick would drift from the tester and from itself after  |
//| a restart.                                                         |
//+------------------------------------------------------------------+
string RangeLine(const datetime now, color &col)
  {
   col = K_MUT;
   if(g_sessionStart == 0 || now < g_sessionStart)
      return "range opens " + TimeToString(g_sessionStart, TIME_MINUTES);

   double hi = 0, lo = 0;
   bool   done = g_rangeReady;
   if(done)
     {
      hi = g_rangeHigh; lo = g_rangeLow;
     }
   else
     {
      // one second before the bar we are standing in, so only closed bars count
      const datetime to = (datetime)(MathMin((long)now, (long)g_rangeEnd) - 1);
      if(to < g_sessionStart)
         return "range building, no closed bar yet";
      MqlRates bars[];
      const int n = CopyRates(_Symbol, PERIOD_M1, g_sessionStart, to, bars);
      if(n <= 0)
         return "range building, no bars";
      hi = bars[0].high; lo = bars[0].low;
      for(int i = 1; i < n; i++)
        {
         hi = MathMax(hi, bars[i].high);
         lo = MathMin(lo, bars[i].low);
        }
     }

   const double rng = hi - lo;
   // Once the box is closed the filter divides by its final close, so match it
   // exactly. While it is still building that variable still holds YESTERDAY's
   // close -- it is only ever assigned in BuildRange and never reset -- so use
   // the live price instead of a number from another day.
   const double px  = done ? g_rangeLastClose : SymbolInfoDouble(_Symbol, SYMBOL_BID);
   const long   pts = (long)MathRound(rng / _Point);
   if(InpMinRangePercent <= 0 || px <= 0)
      return StringFormat("range %s%d pts", done ? "" : "so far ", pts);

   const double pct = 100.0 * rng / px;
   const bool   ok  = pct >= InpMinRangePercent;
   col = ok ? K_POS : K_NEG;
   // While it is still building a small range is not yet a verdict: it can
   // only grow, so say "needs" rather than "skip" until the box closes.
   return StringFormat("range %s%d pts  %.3f%%  %s %.2f%%",
                       done ? "" : "so far ", pts, pct,
                       ok ? "OK, min" : (done ? "SKIP, under" : "needs"),
                       InpMinRangePercent);
  }

//+------------------------------------------------------------------+
//| One line describing what the EA currently thinks, for the panel. |
//+------------------------------------------------------------------+
string StatusLine(const datetime now)
  {
   if(g_daySkipped)
      return "day skipped";
   if(!g_rangeReady)
      return (now < g_rangeEnd)
             ? StringFormat("range building, closes %s", TimeToString(g_rangeEnd, TIME_MINUTES))
             : "waiting for the range";

   const double rng = g_rangeHigh - g_rangeLow;
   const string half = (rng > 0 && g_rangeLastClose > 0)
                       ? (((g_rangeLastClose - g_rangeLow) / rng >= 0.5) ? "top" : "bottom")
                       : "?";
   if(PHasPosition())
      return StringFormat("in a %s, %s half", g_openIsBuy ? "long" : "short", half);
   if(CountTradesToday() >= InpMaxTradesPerDay)
      return "done for today";

   const datetime deadline = g_rangeEnd + g_noEntryAfterMin * 60;
   if(g_noEntryAfterMin > 0 && now >= deadline)
      return "entry window closed, no trade";
   return StringFormat("%s half -> %s only, until %s", half,
                       half == "top" ? "longs" : "shorts",
                       TimeToString(deadline, TIME_MINUTES));
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   const datetime now = TimeCurrent();

   FlushClosedTrade();
   PanelSetStatus(StatusLine(now));
   color rcol;
   PanelSetRange(RangeLine(now, rcol), rcol);

   RefreshSession(now);
   if(g_daySkipped)
      return;

   ManageOpenPosition();
   CloseExpiredPositions(now);

   if(InpForceCloseMin > 0 && now >= g_rangeEnd + InpForceCloseMin * 60)
     {
      CloseEverything("force close");
      return;
     }

   if(!g_rangeReady)
     {
      if(now >= g_rangeEnd)
         BuildRange();
      return;
     }

   // Trading off blocks NEW entries only. Everything above this line -- the
   // stop move, the time cap, the force close -- keeps running, so switching
   // off never abandons a live position without management.
   if(!g_tradingOn)
      return;

   if(CountTradesToday() >= InpMaxTradesPerDay)
      return;
   if(InpEntryMode == ENTRY_STOP_AT_LEVEL)
      return;  // orders already rest at the levels

   if(InpEntryMode == ENTRY_FIRST_CANDLE)
     {
      EnterOnRangeDirection();
      return;
     }

   LookForBreak();
  }

//+------------------------------------------------------------------+
//| Detect the session rollover and reset state.                     |
//|                                                                  |
//| Derived entirely from the clock and history, so it produces the   |
//| same answer whether the EA has been running all day or was just   |
//| dropped on the chart.                                            |
//+------------------------------------------------------------------+
void RefreshSession(const datetime now)
  {
   const datetime start = SessionStartInBrokerTime(now, InpTimeZone,
                                                   g_startHour, g_startMinute,
                                                   InpWinterOffset, InpFollowsUSDST);
   if(start == g_sessionStart)
      return;

   g_sessionStart  = start;
   g_rangeEnd      = start + g_rangeMinutes * 60;
   g_rangeHigh     = 0;
   g_rangeLow      = 0;
   g_rangeReady    = false;
   g_lastSignalBar = 0;
   g_daySkipped    = !IsTradingDay(start);

   CancelPendingOrders();  // anything left resting from yesterday

   PrintFormat("session %s -> range closes %s%s",
               TimeToString(g_sessionStart, TIME_DATE|TIME_MINUTES),
               TimeToString(g_rangeEnd, TIME_DATE|TIME_MINUTES),
               g_daySkipped ? "  [skipped: day of week]" : "");

   // Mid-session attach: the range window may already be behind us.
   if(!g_daySkipped && now >= g_rangeEnd)
      BuildRange();
  }

//+------------------------------------------------------------------+
bool IsTradingDay(const datetime t)
  {
   MqlDateTime dt;
   TimeToStruct(t, dt);
   switch(dt.day_of_week)
     {
      case 1: return InpTradeMon;
      case 2: return InpTradeTue;
      case 3: return InpTradeWed;
      case 4: return InpTradeThu;
      case 5: return InpTradeFri;
     }
   return false;  // weekend
  }

//+------------------------------------------------------------------+
//| Build the range from closed M1 bars.                             |
//|                                                                  |
//| Read from history rather than accumulated tick by tick, so a      |
//| restart mid-session reproduces it exactly and the tester and live |
//| agree.                                                           |
//+------------------------------------------------------------------+
void BuildRange()
  {
   MqlRates bars[];
   const int n = CopyRates(_Symbol, PERIOD_M1, g_sessionStart, g_rangeEnd - 1, bars);
   if(n <= 0)
     {
      // Holiday, session break, or history not loaded this far back.
      // Skip the day rather than inventing a range from whatever is there.
      g_daySkipped = true;
      PrintFormat("no M1 bars in the range window %s..%s — day skipped",
                  TimeToString(g_sessionStart, TIME_DATE|TIME_MINUTES),
                  TimeToString(g_rangeEnd, TIME_DATE|TIME_MINUTES));
      return;
     }

   g_rangeHigh      = bars[0].high;
   g_rangeLow       = bars[0].low;
   g_rangeFirstOpen = bars[0].open;
   g_rangeLastClose = bars[n-1].close;   // ascending order, so n-1 is the final bar
   for(int i = 1; i < n; i++)
     {
      g_rangeHigh = MathMax(g_rangeHigh, bars[i].high);
      g_rangeLow  = MathMin(g_rangeLow,  bars[i].low);
     }

   const double sizePoints = (g_rangeHigh - g_rangeLow) / g_point;

   // A minimum in POINTS drifts as the instrument reprices: 636 points was a
   // wide gold range in 2024 and a narrow one in 2026. Measured against price,
   // the Asia range ran 0.079% in 2024, 0.142% in 2025 and 0.261% in 2026, and
   // pooling all three years the narrowest quarter of sessions won 14.7% of the
   // time for -0.474 R while the widest won 44.9% for +0.381. So the percent
   // form is the one that keeps meaning the same thing. ON by default at 0.14%,
   // which is what the published numbers use; set it to 0 to trade every session.
   if(InpMinRangePercent > 0 && g_rangeLastClose > 0)
     {
      const double pct = 100.0 * (g_rangeHigh - g_rangeLow) / g_rangeLastClose;
      if(pct < InpMinRangePercent)
        {
         g_daySkipped = true;
         PrintFormat("range %.4f%% of price below minimum %.4f%% - day skipped",
                     pct, InpMinRangePercent);
         return;
        }
     }
   if(InpMinRangePoints > 0 && sizePoints < InpMinRangePoints)
     {
      g_daySkipped = true;
      PrintFormat("range %.0f pts below minimum %.0f — day skipped", sizePoints, InpMinRangePoints);
      return;
     }
   if(InpMaxRangePoints > 0 && sizePoints > InpMaxRangePoints)
     {
      g_daySkipped = true;
      PrintFormat("range %.0f pts above maximum %.0f — day skipped", sizePoints, InpMaxRangePoints);
      return;
     }

   if(InpRangeLookback > 0 && InpMinRangeRatio > 0)
     {
      const double ref = MedianPastRange(InpRangeLookback);
      if(ref > 0)
        {
         const double ratio = (g_rangeHigh - g_rangeLow) / ref;
         if(ratio < InpMinRangeRatio)
           {
            g_daySkipped = true;
            PrintFormat("range %.0f pts is %.2f x the %d-session median %.0f — below %.2f, day skipped",
                        sizePoints, ratio, InpRangeLookback, ref / g_point, InpMinRangeRatio);
            return;
           }
        }
     }

   g_rangeReady = true;
   // The percentage is what the minimum-range filter reads, so log it beside
   // the points -- a box is narrow or wide relative to price, never in points.
   // Reached only by a range that passed every filter above -- the ones that
   // do not each print their own reason and return.
   PrintFormat("range %s / %s  (%.0f pts, %.3f%% of price, %d bars)",
               DoubleToString(g_rangeHigh, g_digits),
               DoubleToString(g_rangeLow,  g_digits),
               sizePoints,
               g_rangeLastClose > 0 ? 100.0 * (g_rangeHigh - g_rangeLow) / g_rangeLastClose : 0.0,
               n);

   if(InpEntryMode == ENTRY_STOP_AT_LEVEL)
      PlaceStopOrders();
  }

//+------------------------------------------------------------------+
//| Median range of the previous `count` sessions.                    |
//|                                                                   |
//| Recomputed from history rather than carried in a buffer, so it     |
//| survives a restart and the tester and live agree. Only sessions    |
//| strictly before today are used — the yardstick must never see the  |
//| day it is judging.                                                 |
//|                                                                   |
//| Every session counts, including days that never broke out. Taking  |
//| the median over traded days only would quietly raise the bar.      |
//+------------------------------------------------------------------+
double MedianPastRange(const int count)
  {
   double vals[];
   ArrayResize(vals, 0);

   // Walk back far enough to clear weekends and holidays.
   const int maxBack = count * 2 + 20;
   for(int back = 1; back <= maxBack && ArraySize(vals) < count; back++)
     {
      const datetime probe = g_sessionStart - back * 86400;

      MqlDateTime dt;
      TimeToStruct(probe, dt);
      if(dt.day_of_week == 0 || dt.day_of_week == 6)
         continue;

      const datetime start = SessionStartInBrokerTime(probe, InpTimeZone,
                                                      g_startHour, g_startMinute,
                                                      InpWinterOffset, InpFollowsUSDST);
      MqlRates bars[];
      const int n = CopyRates(_Symbol, PERIOD_M1, start, start + g_rangeMinutes * 60 - 1, bars);
      if(n < g_rangeMinutes)
         continue;                       // incomplete session, not a real range

      double hi = bars[0].high, lo = bars[0].low;
      for(int i = 1; i < n; i++)
        {
         hi = MathMax(hi, bars[i].high);
         lo = MathMin(lo, bars[i].low);
        }
      if(hi <= lo)
         continue;

      const int k = ArraySize(vals);
      ArrayResize(vals, k + 1);
      vals[k] = hi - lo;
     }

   const int n = ArraySize(vals);
   if(n < count)
      return 0;                          // not enough history yet: filter stays out of the way

   ArraySort(vals);
   return (n % 2 == 1) ? vals[n/2] : 0.5 * (vals[n/2 - 1] + vals[n/2]);
  }

//+------------------------------------------------------------------+
//| Watch closed signal bars for a break. Bar 0 is still forming and  |
//| is never consulted.                                              |
//|                                                                  |
//| The entry deadline is tested against the bar's own open time, not |
//| against the current clock. A bar stamped 00:59 only closes at     |
//| 01:00:00, so a wall-clock cutoff at 01:00 would discard the last  |
//| eligible bar. With a 15 minute range from 00:00 and a 45 minute   |
//| deadline, 00:59 is the final bar that can trade and 01:00 is out. |
//+------------------------------------------------------------------+
void LookForBreak()
  {
   MqlRates bars[];
   if(CopyRates(_Symbol, InpSignalTF, 1, 1, bars) != 1)
      return;
   if(bars[0].time <= g_lastSignalBar || bars[0].time < g_rangeEnd)
      return;
   if(g_noEntryAfterMin > 0 && bars[0].time >= g_rangeEnd + g_noEntryAfterMin * 60)
      return;
   g_lastSignalBar = bars[0].time;

   const bool isBuy = (bars[0].close > g_rangeHigh);
   if(!isBuy && bars[0].close >= g_rangeLow)
      return;                              // no break either way

   if(!DirectionAllows(isBuy))
     {
      g_daySkipped = true;                 // one shot per day, as tested
      return;
     }
   if(!ClosePositionAllows(isBuy))
     {
      g_daySkipped = true;                 // one shot per day, as tested
      return;
     }
   if(!YesterdayAllows(isBuy))
     {
      g_daySkipped = true;                 // same one-shot rule: rejection ends the day
      return;
     }

   Enter(isBuy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);
  }

//+------------------------------------------------------------------+
//| Record the context a trade was taken in, so FlushClosedTrade can  |
//| pair it with the realised result. Without this the range size is  |
//| unrecoverable once the run is over.                               |
//+------------------------------------------------------------------+
void TrackOpenPosition(const double fill, const bool isBuy,
                       const double sl, const double lots)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      const ulong t = PositionGetTicket(i);
      if(t == 0 || !PositionSelectByTicket(t))
         continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol ||
         PositionGetInteger(POSITION_MAGIC) != InpMagic)
         continue;
      g_openTicket   = t;
      g_openRange    = (g_rangeHigh - g_rangeLow) / g_point;
      g_openSpread   = (SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID)) / g_point;
      g_openRisk     = RiskOf(lots, fill, sl);
      g_openEntry    = fill;
      g_openSL       = sl;
      g_openIsBuy    = isBuy;
      g_openTime     = TimeCurrent();
      g_openMinsLate = (int)((TimeCurrent() - g_rangeEnd) / 60);
      const double rr0 = g_rangeHigh - g_rangeLow;
      const double cp0 = (rr0 > 0) ? (g_rangeLastClose - g_rangeLow) / rr0 : 0.5;
      g_openClosePos = isBuy ? cp0 : 1.0 - cp0;
      return;
     }
  }

//+------------------------------------------------------------------+
//| ENTRY_FIRST_CANDLE: no breakout is required.                      |
//|                                                                   |
//| The range is treated as one candle. If it closed above where it    |
//| opened, buy at its close; if below, sell. The stop goes at the     |
//| range extreme behind the trade, so risk is the whole range depth   |
//| on that side rather than a fraction of it — InpSLPercentOfRange    |
//| does not apply in this mode.                                       |
//|                                                                   |
//| This is the published ORB shape (Zarattini & Aziz 2023): momentum  |
//| continuation of the opening interval, a far target, and a hold to  |
//| the session close. It only makes sense paired with a large InpRR   |
//| and an InpForceCloseMin that reaches the cash close, because the   |
//| edge lives entirely in a small number of very large winners.       |
//+------------------------------------------------------------------+
void EnterOnRangeDirection()
  {
   if(g_rangeFirstOpen <= 0)
      return;
   if(MathAbs(g_rangeLastClose - g_rangeFirstOpen) < g_point)
      {
       g_daySkipped = true;          // doji open, no direction to follow
       return;
      }

   const bool isBuy = (g_rangeLastClose > g_rangeFirstOpen);
   if(!SpreadIsAcceptable() || DailyLossExceeded())
      return;

   const double sl = isBuy ? g_rangeLow : g_rangeHigh;
   const double e  = isBuy ? SymbolInfoDouble(_Symbol, SYMBOL_ASK)
                           : SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(MathAbs(e - sl) <= 0)
      return;

   const double lots = LotsFor(e, sl);
   if(lots <= 0)
      return;

   if(!(isBuy ? g_trade.Buy(lots, _Symbol, 0, sl, 0)
              : g_trade.Sell(lots, _Symbol, 0, sl, 0)))
     {
      PrintFormat("first-candle order rejected: %d %s",
                  g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription());
      return;
     }

   const double fill = g_trade.ResultPrice();
   AnchorTakeProfitToFill(fill, isBuy, sl);
   TrackOpenPosition(fill, isBuy, sl, lots);
   g_daySkipped = true;              // one shot per session
  }

//+------------------------------------------------------------------+
//| Half-of-the-range rule.                                           |
//|                                                                   |
//| At the default 0.50 this is simply: split the range box in half,   |
//| and trade only in the direction of the half the final range bar    |
//| closed in. Top half -> up-breaks only. Bottom half -> down-breaks  |
//| only. The 0-1 position below is the general form, so other         |
//| thresholds still work, but 0.50 is the rule as traded.             |
//|                                                                   |
//| Breaking the other half means price crossed the entire range       |
//| first - a reversal wearing a breakout's clothes. 2026 Mon-Thu:     |
//| the correct half went 38-34 for +0.615 R a trade, the opposite     |
//| half 7-16 for +0.049.                                             |
//|                                                                   |
//| Rejection ends the day rather than waiting for a break the other   |
//| way. That is deliberate - it matches how the rule was measured,    |
//| and the opposite break is allowed by construction, so permitting   |
//| it would turn every rejection into a coin flip on the other side.  |
//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Direction filter. Both sides on by default, so the published      |
//| configuration is unchanged.                                       |
//|                                                                   |
//| A one-sided session is a bet on drift, not on the range, so this  |
//| is off unless a spec asks for it. Rejection ends the day like the  |
//| other filters: the first break decides the session, and a break   |
//| the wrong way means no trade rather than waiting for a better one. |
//+------------------------------------------------------------------+
bool DirectionAllows(const bool isBuy)
  {
   if(isBuy ? InpTradeLongs : InpTradeShorts)
      return true;

   PrintFormat("%s break, but %s are switched off - skipping",
               isBuy ? "upside" : "downside", isBuy ? "longs" : "shorts");
   return false;
  }

//+------------------------------------------------------------------+
bool ClosePositionAllows(const bool isBuy)
  {
   if(InpMinClosePos <= 0)
      return true;

   const double rng = g_rangeHigh - g_rangeLow;
   if(rng <= 0 || g_rangeLastClose <= 0)
      return true;

   const double cp    = (g_rangeLastClose - g_rangeLow) / rng;
   const double score = isBuy ? cp : 1.0 - cp;

   if(score >= InpMinClosePos)
      return true;

   PrintFormat("range closed in the %s half, but the break is to the %s - skipping "
               "(wrong half, %.2f < %.2f)", cp >= 0.5 ? "top" : "bottom",
               isBuy ? "upside" : "downside", score, InpMinClosePos);
   return false;
  }

//+------------------------------------------------------------------+
//| Yesterday's-candle rule. OFF by default; not in the published      |
//| numbers.                                                          |
//|                                                                   |
//| The half-of-the-range rule reads a 15 minute box and nothing       |
//| before it. In late Aug 2026 gold fell $280 in six sessions and the |
//| box closed top-half on four of them, so the EA bought into a       |
//| crash four times. Measured on 2026: a break WITH the previous      |
//| daily candle (body >= $30) went 59% for +0.83 R a trade, a break    |
//| AGAINST it 33% for +0.09. Skipping the latter cost 2.2 R over the  |
//| year and cut the worst drawdown from 10.3% to 4.2%.               |
//|                                                                   |
//| D1 bar 1 is the last COMPLETED daily candle in broker days - on a  |
//| Monday that is Friday's. A body under the threshold has no         |
//| opinion. Rejection ends the day, like the half rule, because that  |
//| is how it was measured.                                           |
//+------------------------------------------------------------------+
bool YesterdayAllows(const bool isBuy)
  {
   if(!g_ydayFilter)
      return true;

   const double o = iOpen(_Symbol, PERIOD_D1, 1);
   const double c = iClose(_Symbol, PERIOD_D1, 1);
   if(o <= 0 || c <= 0)
     {
      Print("yesterday filter: no completed daily candle available, not blocking");
      return true;
     }

   const double body = c - o;
   if(MathAbs(body) < g_ydayMinBody)
      return true;
   if((body > 0) == isBuy)
      return true;

   PrintFormat("yesterday's daily candle closed %+.2f, but the break is to the %s - skipping "
               "(against yesterday, body %.2f >= %.2f)", body,
               isBuy ? "upside" : "downside", MathAbs(body), g_ydayMinBody);
   return false;
  }

//+------------------------------------------------------------------+
void Enter(const ENUM_ORDER_TYPE dir)
  {
   if(!SpreadIsAcceptable())
      return;
   if(DailyLossExceeded())
      return;

   const bool   isBuy = (dir == ORDER_TYPE_BUY);
   const double level = isBuy ? g_rangeHigh : g_rangeLow;
   const double sl    = StopLossFor(isBuy, level);

   if(InpEntryMode == ENTRY_LIMIT_RETEST)
     {
      // A pending order fills at its own price, so that price is both
      // the sizing basis and the anchor for the target.
      const double price = NormalizeDouble(level, g_digits);
      const double lots  = LotsFor(price, sl);
      if(lots <= 0)
         return;

      const double tp = TakeProfitFrom(isBuy, price, sl);
      if(!(isBuy ? g_trade.BuyLimit(lots, price, _Symbol, sl, tp)
                 : g_trade.SellLimit(lots, price, _Symbol, sl, tp)))
         PrintFormat("limit order rejected: %d %s", g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription());
      return;
     }

   // Market entry. Size from the price we are about to pay, not from
   // the range level: the breakout candle closed somewhere past the
   // level, so the real stop distance is wider and sizing off the level
   // risks more than the configured percent on every single trade.
   const double entry = isBuy ? SymbolInfoDouble(_Symbol, SYMBOL_ASK)
                              : SymbolInfoDouble(_Symbol, SYMBOL_BID);
   const double lots  = LotsFor(entry, sl);
   if(lots <= 0)
      return;

   // The stop is structural, so it ships with the order. The target has
   // to wait for the fill.
   if(!(isBuy ? g_trade.Buy(lots, _Symbol, 0, sl, 0)
              : g_trade.Sell(lots, _Symbol, 0, sl, 0)))
     {
      PrintFormat("market order rejected: %d %s", g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription());
      return;
     }

   const double fill = g_trade.ResultPrice();
   AnchorTakeProfitToFill(fill, isBuy, sl);

   TrackOpenPosition(fill, isBuy, sl, lots);

   // Spread is logged as a share of the money at risk, because that is
   // the form the cost actually takes: a fixed spread against a stop
   // distance set by the day's range. MT5 keeps no spread column in the
   // deals table, so without this the drag is unmeasurable after the run.
   const double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   const double risk    = RiskOf(lots, fill, sl);
   const double spread  = SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(fill > 0 && balance > 0 && risk > 0)
      PrintFormat("%s %.2f lots at %s, stop %s, risk %.2f%% of balance, "
                  "range %.0f pts, spread %.0f pts = %.1f%% of risk",
                  isBuy ? "buy" : "sell", lots,
                  DoubleToString(fill, g_digits), DoubleToString(sl, g_digits),
                  100.0 * risk / balance,
                  (g_rangeHigh - g_rangeLow) / g_point,
                  spread / g_point,
                  100.0 * RiskOf(lots, fill + (isBuy ? spread : -spread), fill) / risk);
  }

//+------------------------------------------------------------------+
//| Account-wide daily loss guard.                                    |
//|                                                                   |
//| A prop firm's daily limit counts every trade on the account, so    |
//| this sums all deals since broker midnight regardless of magic,     |
//| plus open floating P&L, and compares against the balance the day   |
//| started with. Several instances of this EA on different sessions   |
//| cannot see each other's trades, which is exactly how an account    |
//| breaches the limit on the third trade of the day.                  |
//|                                                                   |
//| It blocks opening new risk. It never closes anything — the limit   |
//| is about what you put on, and force-closing into a loss locks it   |
//| in for no benefit.                                                 |
//+------------------------------------------------------------------+
bool DailyLossExceeded()
  {
   if(InpMaxDailyLossPct <= 0)
      return false;

   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   dt.hour = 0;
   dt.min  = 0;
   dt.sec  = 0;
   const datetime dayStart = StructToTime(dt);

   double realized = 0;
   if(HistorySelect(dayStart, TimeCurrent() + 1))
      for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
        {
         const ulong t = HistoryDealGetTicket(i);
         if(t == 0)
            continue;
         realized += HistoryDealGetDouble(t, DEAL_PROFIT)
                   + HistoryDealGetDouble(t, DEAL_COMMISSION)
                   + HistoryDealGetDouble(t, DEAL_SWAP);
        }

   double floating = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      const ulong t = PositionGetTicket(i);
      if(t == 0 || !PositionSelectByTicket(t))
         continue;
      floating += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
     }

   const double openingBalance = AccountInfoDouble(ACCOUNT_BALANCE) - realized;
   if(openingBalance <= 0)
      return false;

   const double lossPct = -100.0 * (realized + floating) / openingBalance;
   if(lossPct < InpMaxDailyLossPct)
      return false;

   PrintFormat("down %.2f%% today, limit %.2f%% — no new trades", lossPct, InpMaxDailyLossPct);
   return true;
  }

//+------------------------------------------------------------------+
//| Money at risk if the stop is hit, for the given size.            |
//+------------------------------------------------------------------+
double RiskOf(const double lots, const double entry, const double sl)
  {
   const double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   const double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickValue <= 0 || tickSize <= 0)
      return 0;
   return MathAbs(entry - sl) / tickSize * tickValue * lots;
  }

//+------------------------------------------------------------------+
//| Set the target once the fill price is known, measuring R from the |
//| fill to the stop rather than from the range level. Without this,  |
//| RR=2 produces whatever ratio the breakout gap happened to leave.  |
//+------------------------------------------------------------------+
void AnchorTakeProfitToFill(const double fill, const bool isBuy, const double sl)
  {
   if(InpTPMode == TP_NONE)
      return;
   if(fill <= 0)
     {
      Print("broker reported no fill price, target deferred to the next tick");
      return;
     }

   const double tp = TakeProfitFrom(isBuy, fill, sl);
   if(tp <= 0)
      return;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      const ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic)
         continue;

      if(!g_trade.PositionModify(ticket, sl, tp))
         PrintFormat("could not set target on #%I64u: %d %s", ticket,
                     g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription());
      return;
     }

   // Fell through the loop: the position is not visible yet. Broker execution
   // is not always instant, and this runs the moment the order returns. Say so
   // rather than returning quietly -- ManageOpenPosition will fill it in.
   PrintFormat("position not visible yet, target deferred to the next tick");
  }

//+------------------------------------------------------------------+
void PlaceStopOrders()
  {
   if(!SpreadIsAcceptable())
      return;

   const double slBuy  = StopLossFor(true,  g_rangeHigh);
   const double slSell = StopLossFor(false, g_rangeLow);
   // Stop orders fill at the level, so the level is the anchor.
   const double tpBuy  = TakeProfitFrom(true,  g_rangeHigh, slBuy);
   const double tpSell = TakeProfitFrom(false, g_rangeLow,  slSell);
   const double lotBuy = LotsFor(g_rangeHigh, slBuy);
   const double lotSell= LotsFor(g_rangeLow,  slSell);

   if(lotBuy > 0)
      g_trade.BuyStop(lotBuy, NormalizeDouble(g_rangeHigh, g_digits), _Symbol, slBuy, tpBuy);
   if(lotSell > 0)
      g_trade.SellStop(lotSell, NormalizeDouble(g_rangeLow, g_digits), _Symbol, slSell, tpSell);
  }

//+------------------------------------------------------------------+
double StopLossFor(const bool isBuy, const double level)
  {
   double distance;
   if(InpSLMode == SL_FIXED_POINTS)
      distance = InpSLFixedPoints * g_point;
   else
      distance = (g_rangeHigh - g_rangeLow) * (InpSLPercentOfRange / 100.0);

   if(distance <= 0)
      return 0;

   const double sl = isBuy ? level - distance : level + distance;
   return NormalizeDouble(sl, g_digits);
  }

//+------------------------------------------------------------------+
//| `anchor` is the price the trade actually enters at. In RR mode the |
//| risk is the anchor-to-stop distance, so RR is the ratio you get.   |
double TakeProfitFrom(const bool isBuy, const double anchor, const double sl)
  {
   double distance = 0;
   switch(InpTPMode)
     {
      case TP_NONE:           return 0;
      case TP_FIXED_POINTS:   distance = InpTPFixedPoints * g_point;                     break;
      case TP_RANGE_MULTIPLE: distance = (g_rangeHigh - g_rangeLow) * InpTPRangeMultiple; break;
      case TP_RR:             distance = MathAbs(anchor - sl) * g_rr;                    break;
     }
   if(distance <= 0)
      return 0;

   const double tp = isBuy ? anchor + distance : anchor - distance;
   return NormalizeDouble(tp, g_digits);
  }

//+------------------------------------------------------------------+
//| Position size. In risk mode, solve for the lot count whose loss   |
//| at the stop equals the configured share of the balance.          |
//|                                                                  |
//| `entry` must be the price the trade actually opens at, not the    |
//| range level, or realised risk exceeds InpRiskPercent by however   |
//| far the breakout ran past the level.                             |
//+------------------------------------------------------------------+
double LotsFor(const double entry, const double sl)
  {
   double lots = InpLots;


   if(g_lotMode == LOT_RISK_PERCENT || g_lotMode == LOT_RISK_MONEY)
     {
      if(sl == 0)
        {
         Print("risk sizing needs a stop loss — no trade");
         return 0;
        }
      const double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
      const double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
      if(tickValue <= 0 || tickSize <= 0)
        {
         Print("symbol has no tick value — no trade");
         return 0;
        }
      // LOT_RISK_PERCENT compounds: as the balance grows so does the cash at
      // risk. LOT_RISK_MONEY does not, which is what every backtest in
      // research/ assumes -- 2% of the STARTING balance, flat. On a 5 000
      // account that is 100 a trade whether you are up or down.
      const double riskAmount = (g_lotMode == LOT_RISK_MONEY)
                                ? g_riskMoney
                                : AccountInfoDouble(ACCOUNT_BALANCE) * g_riskPercent / 100.0;
      const double lossPerLot = MathAbs(entry - sl) / tickSize * tickValue;
      if(lossPerLot <= 0)
         return 0;
      lots = riskAmount / lossPerLot;
     }

   const double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   const double min  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   const double max  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);

   // Round to the NEAREST step, not down. When a position is only a couple of
   // steps wide -- $100 of risk on gold with a wide stop is ~0.016 lots against
   // a 0.01 step -- flooring throws away a large slice of the intended risk.
   // One 2026 trade landed at 62% of target that way.
   //
   // The cap stops the opposite failure: an ideal size below one step would
   // round UP to a full step and risk far more than asked. In that case fall
   // back to flooring, which correctly declines the trade.
   double steps   = lots / step;
   double rounded = MathRound(steps);
   if(rounded < 1 || rounded / steps > 1.25)
      rounded = MathFloor(steps);
   lots = rounded * step;
   lots = MathMin(lots, max);

   if(lots < min)
     {
      PrintFormat("computed %.4f lots, below the %.4f minimum — no trade", lots, min);
      return 0;
     }
   // Fit to free margin. Risk sizing alone can ask for more gold than the
   // account can hold: with 2% risk and ~2% margin on XAUUSD, any day whose stop
   // is under 0.04% of price needs more than the whole balance in margin, at ANY
   // account size -- lots and free margin both scale with the balance. 20 Jan
   // 2026 sat exactly on that line: rejected in a fresh backtest, accepted in an
   // older one, decided by lot rounding alone. A smaller position is strictly
   // better than a rejected order followed by a retry on the next bar at a
   // different price. 0.95 leaves room for the spread and margin on the ask.
   double need = 0;
   const double free = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   if(OrderCalcMargin(entry >= sl ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, _Symbol, lots, entry, need)
      && need > 0 && need > free * 0.95)
     {
      const double fit = MathFloor(lots * (free * 0.95 / need) / step) * step;
      if(fit >= min)
        {
         PrintFormat("margin: %.2f lots needs %.0f but only %.0f is free - sized down to %.2f "
                     "(risk %.0f instead of %.0f)", lots, need, free, fit,
                     RiskOf(fit, entry, sl), RiskOf(lots, entry, sl));
         lots = fit;
        }
     }
   return lots;
  }

//+------------------------------------------------------------------+
bool SpreadIsAcceptable()
  {
   if(InpMaxSpreadPoints <= 0)
      return true;

   const double spread = (SymbolInfoDouble(_Symbol, SYMBOL_ASK) -
                          SymbolInfoDouble(_Symbol, SYMBOL_BID)) / g_point;
   if(spread > InpMaxSpreadPoints)
     {
      PrintFormat("spread %.0f pts over the %.0f limit — skipped", spread, InpMaxSpreadPoints);
      return false;
     }
   return true;
  }

//+------------------------------------------------------------------+
//| Once price has travelled InpStopMoveAtR multiples of the original |
//| risk, move the stop to InpStopMoveToR. The destination is signed:  |
//| 0 is entry, negative leaves part of the risk on the table.        |
//|                                                                   |
//|   AtR 0.5, ToR -0.5  ->  at +0.5R the stop halves the loss        |
//|   AtR 1.0, ToR  0.0  ->  classic breakeven at 1R                  |
//|                                                                   |
//| The stop is only ever tightened, never loosened.                  |
//+------------------------------------------------------------------+
void ManageOpenPosition()
  {
   if(!g_stopMoveOn || g_moveAtR <= 0)
      return;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      const ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic)
         continue;

      const double open = PositionGetDouble(POSITION_PRICE_OPEN);
      const double sl   = PositionGetDouble(POSITION_SL);
      const double tp   = PositionGetDouble(POSITION_TP);
      if(sl == 0)
         continue;

      const bool isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);

      // R must be measured against the ORIGINAL stop. Using the live stop
      // shrinks R after the first move, so the trigger re-fires and the
      // stop ratchets all the way to entry — which is what every run
      // before this fix was actually doing.
      //
      // The target encodes it: its distance is the original risk times RR,
      // so dividing recovers R without keeping per-ticket state that a
      // restart would lose.
      // A missing target is not cosmetic: R is recovered from it, so without
      // one this loop computes risk 0 and the stop never moves. Backfill it
      // here, which also makes AnchorTakeProfitToFill's timing irrelevant --
      // if the position was not visible when the order returned, the next
      // tick puts the target on.
      if(InpTPMode == TP_RR && tp <= 0 && g_rr > 0)
        {
         // The stop cannot have moved yet -- moving it needs a target to
         // measure against -- so the live stop is still the original.
         const double r0 = (ticket == g_openTicket && g_openSL > 0)
                           ? MathAbs(open - g_openSL) : MathAbs(open - sl);
         if(r0 > 0)
           {
            const double fixTP = NormalizeDouble(isBuy ? open + r0 * g_rr
                                                       : open - r0 * g_rr, g_digits);
            if(g_trade.PositionModify(ticket, sl, fixTP))
               PrintFormat("target was missing on #%I64u, set to %s", ticket,
                           DoubleToString(fixTP, g_digits));
            else
               PrintFormat("could not backfill target on #%I64u: %d %s", ticket,
                           g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription());
           }
         continue;                 // act on the stop next tick, with a target set
        }

      double risk = 0;
      if(InpTPMode == TP_RR && g_rr > 0 && tp > 0)
         risk = MathAbs(tp - open) / g_rr;
      else if(ticket == g_openTicket && g_openSL > 0)
         risk = MathAbs(open - g_openSL);
      if(risk <= 0)
        {
         PrintFormat("cannot recover R for #%I64u (target %s, tracked %s) - "
                     "stop will not move", ticket,
                     DoubleToString(tp, g_digits), ticket == g_openTicket ? "yes" : "no");
         continue;
        }
      const double price = isBuy ? SymbolInfoDouble(_Symbol, SYMBOL_BID)
                                 : SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      const double moved = isBuy ? price - open : open - price;

      if(moved < risk * g_moveAtR)
         continue;

      const double target = isBuy ? open + risk * g_moveToR
                                  : open - risk * g_moveToR;
      const double newSL  = NormalizeDouble(target, g_digits);

      if(isBuy ? newSL <= sl : newSL >= sl)
         continue;  // already at least this tight

      if(!g_trade.PositionModify(ticket, newSL, tp))
         PrintFormat("could not move stop on #%I64u: %d %s", ticket,
                     g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription());
     }
  }

//+------------------------------------------------------------------+
//| Hard cap on how long a single position may stay open, measured    |
//| from its own fill. ForceCloseMin cannot do this job: it counts     |
//| from the range close, and an entry may arrive up to               |
//| NoEntryAfterMin later, so the same deadline allows very different  |
//| holding times depending on when the break happened.               |
//+------------------------------------------------------------------+
void CloseExpiredPositions(const datetime now)
  {
   if(InpMaxHoldMinutes <= 0)
      return;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      const ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic)
         continue;

      const datetime opened = (datetime)PositionGetInteger(POSITION_TIME);
      if(now - opened < InpMaxHoldMinutes * 60)
         continue;

      PrintFormat("closing #%I64u: held %d minutes", ticket, (int)((now - opened) / 60));
      g_trade.PositionClose(ticket);
     }
  }

//+------------------------------------------------------------------+
//| Trades opened today, counted from history rather than a variable, |
//| so the limit survives a reload.                                  |
//+------------------------------------------------------------------+
int CountTradesToday()
  {
   int count = 0;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      const ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
         PositionGetInteger(POSITION_MAGIC) == InpMagic &&
         (datetime)PositionGetInteger(POSITION_TIME) >= g_sessionStart)
         count++;
     }

   if(!HistorySelect(g_sessionStart, TimeCurrent() + 1))
      return count;

   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
     {
      const ulong ticket = HistoryDealGetTicket(i);
      if(ticket == 0)
         continue;
      if(HistoryDealGetString(ticket, DEAL_SYMBOL) != _Symbol)
         continue;
      if(HistoryDealGetInteger(ticket, DEAL_MAGIC) != InpMagic)
         continue;
      if(HistoryDealGetInteger(ticket, DEAL_ENTRY) == DEAL_ENTRY_IN)
         count++;
     }
   return count;
  }

//+------------------------------------------------------------------+
void CancelPendingOrders()
  {
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      const ulong ticket = OrderGetTicket(i);
      if(ticket == 0)
         continue;
      if(OrderGetString(ORDER_SYMBOL) == _Symbol &&
         OrderGetInteger(ORDER_MAGIC) == InpMagic)
         g_trade.OrderDelete(ticket);
     }
  }

//+------------------------------------------------------------------+
void CloseEverything(const string reason)
  {
   CancelPendingOrders();

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      const ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
         PositionGetInteger(POSITION_MAGIC) == InpMagic)
        {
         PrintFormat("closing #%I64u: %s", ticket, reason);
         g_trade.PositionClose(ticket);
        }
     }
  }
//+------------------------------------------------------------------+
