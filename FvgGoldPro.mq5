//+------------------------------------------------------------------+
//| FvgGoldPro.mq5 - FvgGold v2.01 reworked                          |
//| Same idea (quality-scored FVG limit entries, OB confluence,       |
//| H1 EMA50/200 bias, London/NY killzones), with these fixes:        |
//|  - unfilled limit orders expire (v2 left them GTC forever, and     |
//|    with MaxTrades=1 one stale order blocked all trading)           |
//|  - killzones use real GMT (v2 used TimeGMT(), which in the tester  |
//|    is server time, so sessions were shifted 2-3h)                  |
//|  - stop beyond the gap scales with ATR instead of a fixed $3       |
//|  - risk-% sizing with no 0.10 lot cap; daily loss limit in %       |
//|  - gap size filter in ATR (25 points = $0.25 is noise on gold)     |
//|  - all scanning once per bar instead of every tick                 |
//|  - optional regime filters: daily trend (D1 EMA20) and H1 ADX      |
//| Defaults = latest walk-forward pick (see docs/OPTIMIZATION.md)    |
//| v3.1 funded-account guards (active when ChallengeBase > 0):       |
//|  - trailing drawdown from the equity peak, daily loss measured    |
//|    from max(balance, equity) at the day's start, both with a     |
//|    safety buffer; equity at the floor closes all for the day      |
//|  - lot sized to the room left above the floor, capped by leverage |
//|  - target stops trading only after MinProfitableDays              |
//|  - peak and day start survive restarts (terminal globals)         |
//+------------------------------------------------------------------+
#property version   "3.10"
#property strict
#include <Trade/Trade.mqh>

input group "FVG"
input double MinGapATR          = 0.2;   // Min gap size, x M15 ATR(14)
input int    MinAgeBars         = 2;     // Bars to wait after the gap forms
input int    MaxAgeBars         = 20;    // Drop gaps older than this
input double MinScoreFVG        = 40.0;  // Min quality score (same formula as v2)
input bool   UseOBFilter        = true;  // Add Order Block confluence bonus
input double OB_ImpulseATR      = 1.5;   // OB impulse body >= ATR x this
input int    OB_LookbackBars    = 50;
input double OB_ConfluenceBonus = 20.0;

input group "Bias"
input ENUM_TIMEFRAMES HTF_Period = PERIOD_H1;
input int    EMA_Fast           = 50;
input int    EMA_Slow           = 200;

input group "Regime filter"
input double ADX_Min            = 0;     // Only trade when H1 ADX(14) >= this (0=off)
input bool   UseD1Filter        = true; // Only trade with the daily trend (D1 close vs EMA20)

input group "Entry / exit"
input double EntryFrac          = 0.0;   // Entry inside gap: 0=near edge, 0.5=mid, 1=far edge
input double SL_ATR             = 2.5;   // SL beyond far edge, x ATR
input double RiskRewardRatio    = 1.5;   // TP = R x this
input double BE_R               = 0.0;   // Move SL to entry after this many R (0=off)
input int    PendingExpiryBars  = 4;     // Cancel unfilled limit after N bars
input int    MaxHoldBars        = 0;     // Close position after N bars (0=off)

input group "Risk"
input double RiskPercent        = 0.5;   // % of balance risked per trade
input int    MaxTrades          = 1;     // Max positions + pending orders
input double DailyLossPct       = 2.0;   // Daily loss cap in %, incl. the next trade's risk (0=off)
input double ChallengeBase      = 0;     // Prop challenge: starting balance (0=off)
input double ChallengeTargetPct = 0;     // Prop challenge: stop trading once balance >= base + this %
input double ChallengeMaxLossPct= 10;    // Prop challenge: stop trading once balance <= base - this %
input double ChallengeTrailDDPct= 7;     // Prop challenge: max drawdown from the equity peak, % of base (0=off)
input int    MinProfitableDays  = 3;     // Prop challenge: profitable days needed before stopping at the target
input double MinDayProfitPct    = 0.5;   // Prop challenge: a day counts as profitable from this net gain, % of base
input double MaxLeverage        = 10;    // Prop challenge: cap open notional at this x equity (0=off)
input double SafetyBufferPct    = 1.0;   // Prop challenge: stop this far (% of base) before the daily/trailing limits
input int    FridayCloseGMT     = -1;    // Close everything Fridays from this GMT hour, no weekend holds (-1=off)

input group "Sessions (GMT)"
input int    ServerGMTOffset    = 2;     // Broker server offset in winter
input bool   ServerUsesDST      = true;  // Server adds 1h in summer (MetaQuotes and most brokers)
input bool   UseKillzone        = true;
input int    KZ_LondonStart     = 7;
input int    KZ_LondonEnd       = 10;
input int    KZ_NYStart         = 12;
input int    KZ_NYEnd           = 20;

input group "Misc"
input ulong  MagicNumber        = 7778;
input string Tag                = "";    // Backtest label: writes stats CSV to Common\Files\FVG

struct FVGZone { int type; double top, bottom; int formed; datetime time; bool done; double score; };

CTrade   trade;
int      hFast, hSlow, hATR, hADX, hD1;
FVGZone  zones[];
datetime lastBar = 0, dayStart = 0, haltDay = 0;
double   dayStartBal = 0, dayMinEq = 0;
double   dayRef = 0;      // max(balance, equity) at the day's start: the daily loss is measured from here
double   hwm = 0;         // equity peak: the trailing drawdown is measured from here
bool     passed = false;  // target and profitable days reached: no more trading

string Key(string name) { return StringFormat("FvgGoldPro_%I64d_%I64u_%s", AccountInfoInteger(ACCOUNT_LOGIN), MagicNumber, name); }
double Load(string name, double def) { return GlobalVariableCheck(Key(name)) ? GlobalVariableGet(Key(name)) : def; }
void   Save(string name, double v) { if(!MQLInfoInteger(MQL_TESTER)) GlobalVariableSet(Key(name), v); }

// Highest balance the account has closed at (deposits included): the peak before this EA was (re)started
double PeakBalance()
{
   double bal = 0, peak = 0;
   if(!HistorySelect(0, TimeCurrent() + 60)) return 0;
   for(int i = 0; i < HistoryDealsTotal(); i++)
   {
      ulong d = HistoryDealGetTicket(i);
      bal += HistoryDealGetDouble(d, DEAL_PROFIT) + HistoryDealGetDouble(d, DEAL_SWAP) + HistoryDealGetDouble(d, DEAL_COMMISSION);
      peak = MathMax(peak, bal);
   }
   return peak;
}

// Equity must stay above this: the tightest of the daily-loss, trailing-drawdown and max-loss floors, plus the buffer
double Floor()
{
   double base = ChallengeBase > 0 ? ChallengeBase : dayRef, f = 0;
   if(DailyLossPct > 0) f = MathMax(f, dayRef - base * DailyLossPct / 100);
   if(ChallengeBase > 0)
   {
      f = MathMax(f, ChallengeBase * (1 - ChallengeMaxLossPct / 100));
      if(ChallengeTrailDDPct > 0) f = MathMax(f, hwm - ChallengeBase * ChallengeTrailDDPct / 100);
      f += ChallengeBase * SafetyBufferPct / 100;
   }
   return f;
}

// Equity if every open position and pending order of the account is stopped out
double WorstCaseEquity()
{
   double eq = AccountInfoDouble(ACCOUNT_EQUITY), pl;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      double sl = PositionGetDouble(POSITION_SL);
      if(!t || sl <= 0) continue;
      ENUM_ORDER_TYPE type = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
      if(OrderCalcProfit(type, PositionGetString(POSITION_SYMBOL), PositionGetDouble(POSITION_VOLUME), PositionGetDouble(POSITION_PRICE_OPEN), sl, pl))
         eq += pl - PositionGetDouble(POSITION_PROFIT);
   }
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      double sl = OrderGetDouble(ORDER_SL);
      if(!t || sl <= 0) continue;
      long ot = OrderGetInteger(ORDER_TYPE);
      ENUM_ORDER_TYPE type = (ot == ORDER_TYPE_BUY_LIMIT || ot == ORDER_TYPE_BUY_STOP || ot == ORDER_TYPE_BUY) ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
      if(OrderCalcProfit(type, OrderGetString(ORDER_SYMBOL), OrderGetDouble(ORDER_VOLUME_CURRENT), OrderGetDouble(ORDER_PRICE_OPEN), sl, pl))
         eq += pl;
   }
   return eq;
}

// ponytail: notional = lots x contract x price, right for USD-quoted symbols on a USD account (XAUUSD)
double OpenNotional()
{
   double n = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(PositionGetTicket(i))
         n += PositionGetDouble(POSITION_VOLUME) * SymbolInfoDouble(PositionGetString(POSITION_SYMBOL), SYMBOL_TRADE_CONTRACT_SIZE) * PositionGetDouble(POSITION_PRICE_CURRENT);
   for(int i = OrdersTotal() - 1; i >= 0; i--)
      if(OrderGetTicket(i))
         n += OrderGetDouble(ORDER_VOLUME_CURRENT) * SymbolInfoDouble(OrderGetString(ORDER_SYMBOL), SYMBOL_TRADE_CONTRACT_SIZE) * OrderGetDouble(ORDER_PRICE_OPEN);
   return n;
}

// Server days whose net closed P/L reached MinDayProfitPct of the base
int ProfitableDays()
{
   if(!HistorySelect(0, TimeCurrent() + 60)) return 0;
   double need = MathMax(ChallengeBase * MinDayProfitPct / 100, 0.01), pl = 0;
   long cur = -1; int n = 0;
   for(int i = 0; i < HistoryDealsTotal(); i++)
   {
      ulong d = HistoryDealGetTicket(i);
      long type = HistoryDealGetInteger(d, DEAL_TYPE);
      if(type != DEAL_TYPE_BUY && type != DEAL_TYPE_SELL) continue;
      long day = (long)HistoryDealGetInteger(d, DEAL_TIME) / 86400;
      if(day != cur) { if(cur >= 0 && pl >= need) n++; cur = day; pl = 0; }
      pl += HistoryDealGetDouble(d, DEAL_PROFIT) + HistoryDealGetDouble(d, DEAL_SWAP) + HistoryDealGetDouble(d, DEAL_COMMISSION);
   }
   if(cur >= 0 && pl >= need) n++;
   return n;
}

int OnInit()
{
   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(20);
   trade.SetTypeFillingBySymbol(_Symbol);
   hFast   = iMA(_Symbol, HTF_Period, EMA_Fast, 0, MODE_EMA, PRICE_CLOSE);
   hSlow   = iMA(_Symbol, HTF_Period, EMA_Slow, 0, MODE_EMA, PRICE_CLOSE);
   hATR    = iATR(_Symbol, PERIOD_M15, 14);
   hADX    = iADX(_Symbol, HTF_Period, 14);
   hD1     = iMA(_Symbol, PERIOD_D1, 20, 0, MODE_EMA, PRICE_CLOSE);
   if(hFast == INVALID_HANDLE || hSlow == INVALID_HANDLE || hATR == INVALID_HANDLE) return INIT_FAILED;
   passed = Load("passed", 0) > 0;
   hwm = MathMax(MathMax(Load("hwm", 0), ChallengeBase), MathMax(PeakBalance(), AccountInfoDouble(ACCOUNT_EQUITY)));
   Save("hwm", hwm);
   if(!MQLInfoInteger(MQL_TESTER))
   {
      int real = (int)MathRound((TimeTradeServer() - TimeGMT()) / 3600.0), cfg = ConfiguredOffset(TimeTradeServer());
      PrintFormat("FvgGoldPro live: account %I64d %s, balance %.2f %s, risk %.2f%%, server GMT%+d (configured %+d)",
                  AccountInfoInteger(ACCOUNT_LOGIN), AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_DEMO ? "DEMO" : "REAL",
                  AccountInfoDouble(ACCOUNT_BALANCE), AccountInfoString(ACCOUNT_CURRENCY), RiskPercent, real, cfg);
      Journal(StringFormat("START,%s,,,,,,%.2f,login=%I64d risk=%.2f", TimeToString(TimeCurrent(), TIME_DATE | TIME_SECONDS),
                           AccountInfoDouble(ACCOUNT_BALANCE), AccountInfoInteger(ACCOUNT_LOGIN), RiskPercent));
      if(real != cfg) Print("WARNING: ServerGMTOffset/ServerUsesDST don't match this broker - killzones are shifted");
      PrintFormat("FvgGoldPro live: algo trading terminal=%s expert=%s account=%s",
                  TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) ? "ON" : "OFF", MQLInfoInteger(MQL_TRADE_ALLOWED) ? "ON" : "OFF",
                  AccountInfoInteger(ACCOUNT_TRADE_EXPERT) ? "ON" : "OFF");
   }
   return INIT_SUCCEEDED;
}

double Buf(int h, int shift = 0) { double b[1]; return CopyBuffer(h, 0, shift, 1, b) == 1 ? b[0] : 0; }

int Bias()
{
   double f = Buf(hFast), s = Buf(hSlow);
   return f > s ? 1 : f < s ? -1 : 0;
}

// last Sunday of a month, as day-of-month
int LastSunday(int y, int m)
{
   MqlDateTime d; TimeToStruct(StringToTime(StringFormat("%d.%02d.31", y, m)), d);
   return 31 - d.day_of_week;
}

// server-minus-GMT hours implied by ServerGMTOffset / ServerUsesDST at time t
int ConfiguredOffset(datetime t)
{
   MqlDateTime d; TimeToStruct(t, d);
   bool summer = (d.mon > 3 && d.mon < 10) ||
                 (d.mon == 3 && d.day >= LastSunday(d.year, 3)) ||
                 (d.mon == 10 && d.day < LastSunday(d.year, 10));
   return ServerGMTOffset + (ServerUsesDST && summer ? 1 : 0);
}

datetime GMTNow() { return TimeCurrent() - ConfiguredOffset(TimeCurrent()) * 3600; }

int GMTHour() { MqlDateTime d; TimeToStruct(GMTNow(), d); return d.hour; }

bool FridayClose()
{
   if(FridayCloseGMT < 0) return false;
   MqlDateTime d; TimeToStruct(GMTNow(), d);
   return d.day_of_week == 5 && d.hour >= FridayCloseGMT;
}

void CloseAll()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(t && PositionGetInteger(POSITION_MAGIC) == (long)MagicNumber && PositionGetString(POSITION_SYMBOL) == _Symbol) trade.PositionClose(t);
   }
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t && OrderGetInteger(ORDER_MAGIC) == (long)MagicNumber && OrderGetString(ORDER_SYMBOL) == _Symbol) trade.OrderDelete(t);
   }
}

bool InKillzone()
{
   if(!UseKillzone) return true;
   int h = GMTHour();
   return (h >= KZ_LondonStart && h < KZ_LondonEnd) || (h >= KZ_NYStart && h < KZ_NYEnd);
}

int CountMine()
{
   int n = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(PositionGetTicket(i) && PositionGetInteger(POSITION_MAGIC) == (long)MagicNumber && PositionGetString(POSITION_SYMBOL) == _Symbol) n++;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
      if(OrderGetTicket(i) && OrderGetInteger(ORDER_MAGIC) == (long)MagicNumber && OrderGetString(ORDER_SYMBOL) == _Symbol) n++;
   return n;
}

// Unmitigated OB of the same direction overlapping or within 1 ATR of the gap
bool HasOB(int type, double top, double bot, double atr)
{
   for(int i = 2; i < OB_LookbackBars; i++)
   {
      double o2 = iOpen(_Symbol, PERIOD_M15, i), c2 = iClose(_Symbol, PERIOD_M15, i);
      double o1 = iOpen(_Symbol, PERIOD_M15, i + 1), c1 = iClose(_Symbol, PERIOD_M15, i + 1);
      if(MathAbs(c2 - o2) < atr * OB_ImpulseATR) continue;
      if(type == 1 && !(c2 > o2 && c1 < o1)) continue;
      if(type == -1 && !(c2 < o2 && c1 > o1)) continue;
      double obTop = MathMax(o1, c1), obBot = MathMin(o1, c1);
      // mitigated if price later traded through the OB's far side
      if(type == 1 && iLow(_Symbol, PERIOD_M15, iLowest(_Symbol, PERIOD_M15, MODE_LOW, i, 1)) < obBot) continue;
      if(type == -1 && iHigh(_Symbol, PERIOD_M15, iHighest(_Symbol, PERIOD_M15, MODE_HIGH, i, 1)) > obTop) continue;
      if(top >= obBot - atr && bot <= obTop + atr) return true;
   }
   return false;
}

// v2's 0-100 score with its default weights: gap 30, displacement 30, HTF 20, freshness 10, premium/discount 10
double Score(int type, double top, double bot, int midShift, double atr)
{
   double s = MathMin((top - bot) / atr, 1.0) * 30;
   double rng = iHigh(_Symbol, PERIOD_M15, midShift) - iLow(_Symbol, PERIOD_M15, midShift);
   if(rng > 0) s += MathAbs(iClose(_Symbol, PERIOD_M15, midShift) - iOpen(_Symbol, PERIOD_M15, midShift)) / rng * 30;
   if(type == Bias()) s += 20;
   s += (1.0 - (double)midShift / MaxAgeBars) * 10;
   double dist = SymbolInfoDouble(_Symbol, SYMBOL_BID) - Buf(hFast);
   if((type == 1 && dist < 0) || (type == -1 && dist > 0)) s += 10;
   if(UseOBFilter && HasOB(type, top, bot, atr)) s += OB_ConfluenceBonus;
   return s;
}

// New gap formed by the bar that just closed (candles at shift 3,2,1)
void DetectFVG(double atr)
{
   double h1 = iHigh(_Symbol, PERIOD_M15, 3), l1 = iLow(_Symbol, PERIOD_M15, 3);
   double h3 = iHigh(_Symbol, PERIOD_M15, 1), l3 = iLow(_Symbol, PERIOD_M15, 1);
   int type = l3 > h1 ? 1 : h3 < l1 ? -1 : 0;
   if(type == 0) return;
   double top = type == 1 ? l3 : l1, bot = type == 1 ? h1 : h3;
   if(top - bot < MinGapATR * atr) return;
   int n = ArraySize(zones); ArrayResize(zones, n + 1);
   zones[n].type = type; zones[n].top = top; zones[n].bottom = bot;
   zones[n].time = iTime(_Symbol, PERIOD_M15, 2); zones[n].done = false; zones[n].score = -1;
}

void PlaceOrder(FVGZone &z, double atr)
{
   double width = z.top - z.bottom;
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK), bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double minDist = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point;
   double entry, sl, tp;
   if(z.type == 1)
   {
      entry = z.top - width * EntryFrac;  sl = z.bottom - atr * SL_ATR;
      tp = entry + (entry - sl) * RiskRewardRatio;
      if(ask - entry <= minDist) return;
   }
   else
   {
      entry = z.bottom + width * EntryFrac;  sl = z.top + atr * SL_ATR;
      tp = entry - (sl - entry) * RiskRewardRatio;
      if(entry - bid <= minDist) return;
   }
   double risk = MathAbs(entry - sl);
   double tickVal = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE), tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   // risk money: RiskPercent of balance, but never more than the room left above the guard floor
   double money = MathMin(AccountInfoDouble(ACCOUNT_BALANCE) * RiskPercent / 100, WorstCaseEquity() - Floor());
   if(money <= 0) return;
   double lot = money / (risk / tickSize * tickVal);
   if(MaxLeverage > 0)
      lot = MathMin(lot, (MaxLeverage * AccountInfoDouble(ACCOUNT_EQUITY) - OpenNotional()) / (entry * SymbolInfoDouble(_Symbol, SYMBOL_TRADE_CONTRACT_SIZE)));
   lot = MathFloor(lot / step + 1e-9) * step;
   lot = MathMin(lot, SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX));
   if(lot < SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN)) return;   // never round risk up
   entry = NormalizeDouble(entry, _Digits); sl = NormalizeDouble(sl, _Digits); tp = NormalizeDouble(tp, _Digits);
   string c = StringFormat("FVG S%d", (int)z.score);
   bool ok = z.type == 1 ? trade.BuyLimit(lot, entry, _Symbol, sl, tp, ORDER_TIME_GTC, 0, c)
                         : trade.SellLimit(lot, entry, _Symbol, sl, tp, ORDER_TIME_GTC, 0, c);
   z.done = true;
   if(!ok) Print("limit failed ", trade.ResultRetcode());
}

void OnBar()
{
   double atr = Buf(hATR, 1);
   if(atr <= 0) return;
   int barSec = PeriodSeconds(PERIOD_M15);

   // expire unfilled limits, close positions held too long
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t && OrderGetInteger(ORDER_MAGIC) == (long)MagicNumber && OrderGetString(ORDER_SYMBOL) == _Symbol &&
         TimeCurrent() - (datetime)OrderGetInteger(ORDER_TIME_SETUP) >= PendingExpiryBars * barSec)
         trade.OrderDelete(t);
   }
   if(MaxHoldBars > 0)
      for(int i = PositionsTotal() - 1; i >= 0; i--)
      {
         ulong t = PositionGetTicket(i);
         if(t && PositionGetInteger(POSITION_MAGIC) == (long)MagicNumber && PositionGetString(POSITION_SYMBOL) == _Symbol &&
            TimeCurrent() - (datetime)PositionGetInteger(POSITION_TIME) >= MaxHoldBars * barSec)
            trade.PositionClose(t);
      }

   DetectFVG(atr);

   double bal = AccountInfoDouble(ACCOUNT_BALANCE);
   // daily loss, trailing drawdown and max loss are enforced by the lot size (room above Floor()) and the equity guard in OnTick
   bool canTrade = InKillzone() && !passed && haltDay != dayStart;
   if(ChallengeBase > 0 && ChallengeTargetPct > 0 && bal >= ChallengeBase * (1 + ChallengeTargetPct / 100))
   {
      int days = ProfitableDays();
      if(days >= MinProfitableDays)
      {
         CloseAll();
         passed = true; Save("passed", 1);
         PrintFormat("Challenge target reached with %d profitable days: trading stopped", days);
         canTrade = false;
      }
   }
   if(FridayClose()) { CloseAll(); canTrade = false; }
   int bias = Bias();
   if(ADX_Min > 0 && Buf(hADX, 1) < ADX_Min) canTrade = false;
   if(UseD1Filter && (iClose(_Symbol, PERIOD_D1, 1) > Buf(hD1, 1) ? 1 : -1) != bias) canTrade = false;
   for(int i = ArraySize(zones) - 1; i >= 0; i--)
   {
      int age = iBarShift(_Symbol, PERIOD_M15, zones[i].time);
      if(age > MaxAgeBars || zones[i].done) { ArrayRemove(zones, i, 1); continue; }
      // gap already traded into before we armed it -> skip (v2: mitigated)
      double lo = iLow(_Symbol, PERIOD_M15, iLowest(_Symbol, PERIOD_M15, MODE_LOW, age - 1, 1));
      double hi = iHigh(_Symbol, PERIOD_M15, iHighest(_Symbol, PERIOD_M15, MODE_HIGH, age - 1, 1));
      double mid = (zones[i].top + zones[i].bottom) / 2;
      if(age > 2 && (zones[i].type == 1 ? lo < mid : hi > mid)) { ArrayRemove(zones, i, 1); continue; }
      if(age < MinAgeBars || !canTrade || zones[i].type != bias || CountMine() >= MaxTrades) continue;
      if(zones[i].score < 0) zones[i].score = Score(zones[i].type, zones[i].top, zones[i].bottom, age, atr);
      if(zones[i].score < MinScoreFVG) { ArrayRemove(zones, i, 1); continue; }
      PlaceOrder(zones[i], atr);
   }
}

void BreakEven()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(!t || PositionGetInteger(POSITION_MAGIC) != (long)MagicNumber || PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      double open = PositionGetDouble(POSITION_PRICE_OPEN), sl = PositionGetDouble(POSITION_SL), tp = PositionGetDouble(POSITION_TP);
      double r = MathAbs(tp - open) / RiskRewardRatio;   // initial risk, recovered from TP
      if(PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY)
      {
         if(sl < open && SymbolInfoDouble(_Symbol, SYMBOL_BID) - open >= r * BE_R) trade.PositionModify(t, open + 2 * _Point, tp);
      }
      else if(sl > open && open - SymbolInfoDouble(_Symbol, SYMBOL_ASK) >= r * BE_R) trade.PositionModify(t, open - 2 * _Point, tp);
   }
}

// Live only: append a line to Common\Files\FVG\live_journal.csv
void Journal(string line)
{
   if(MQLInfoInteger(MQL_TESTER)) return;
   int f = FileOpen("FVG\\live_journal.csv", FILE_READ | FILE_WRITE | FILE_TXT | FILE_ANSI | FILE_COMMON);
   if(f == INVALID_HANDLE) return;
   if(FileSize(f) == 0) FileWriteString(f, "kind,time,ticket,dir,volume,price,profit,balance,extra\n");
   FileSeek(f, 0, SEEK_END);
   FileWriteString(f, line + "\n");
   FileClose(f);
}

// every closed or opened deal of this EA -> journal
void OnTradeTransaction(const MqlTradeTransaction &tx, const MqlTradeRequest &rq, const MqlTradeResult &rs)
{
   if(tx.type != TRADE_TRANSACTION_DEAL_ADD || !HistoryDealSelect(tx.deal)) return;
   if(HistoryDealGetInteger(tx.deal, DEAL_MAGIC) != (long)MagicNumber) return;
   long entry = HistoryDealGetInteger(tx.deal, DEAL_ENTRY);
   Journal(StringFormat("%s,%s,%I64u,%s,%.2f,%.2f,%.2f,%.2f,%s", entry == DEAL_ENTRY_IN ? "OPEN" : "CLOSE",
      TimeToString((datetime)HistoryDealGetInteger(tx.deal, DEAL_TIME), TIME_DATE | TIME_SECONDS), HistoryDealGetInteger(tx.deal, DEAL_POSITION_ID),
      HistoryDealGetInteger(tx.deal, DEAL_TYPE) == DEAL_TYPE_BUY ? "BUY" : "SELL", HistoryDealGetDouble(tx.deal, DEAL_VOLUME),
      HistoryDealGetDouble(tx.deal, DEAL_PRICE), HistoryDealGetDouble(tx.deal, DEAL_PROFIT) + HistoryDealGetDouble(tx.deal, DEAL_SWAP) + HistoryDealGetDouble(tx.deal, DEAL_COMMISSION),
      AccountInfoDouble(ACCOUNT_BALANCE), HistoryDealGetString(tx.deal, DEAL_COMMENT)));
}

void OnTick()
{
   datetime day = iTime(_Symbol, PERIOD_D1, 0);
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(day != dayStart)
   {
      // DAY line: previous day's start balance, close balance and lowest equity seen
      if(dayStart > 0) Journal(StringFormat("DAY,%s,,,,,,%.2f,start=%.2f minEquity=%.2f", TimeToString(dayStart, TIME_DATE),
                                            AccountInfoDouble(ACCOUNT_BALANCE), dayStartBal, dayMinEq));
      bool restarted = dayStart == 0 && (datetime)(long)Load("day", 0) == day;
      dayStart = day; dayStartBal = AccountInfoDouble(ACCOUNT_BALANCE); dayMinEq = eq;
      dayRef = restarted ? Load("dayref", MathMax(dayStartBal, eq)) : MathMax(dayStartBal, eq);
      Save("day", (double)day); Save("dayref", dayRef);
   }
   dayMinEq = MathMin(dayMinEq, eq);
   if(eq > hwm) { hwm = eq; Save("hwm", hwm); }
   // equity guard: at the floor, close everything and stop for the rest of the day
   if(haltDay != dayStart && eq <= Floor())
   {
      CloseAll();
      haltDay = dayStart;
      PrintFormat("Equity %.2f reached the guard floor %.2f: closed all, no more trades today", eq, Floor());
   }
   if(BE_R > 0) BreakEven();
   datetime bar = iTime(_Symbol, PERIOD_M15, 0);
   if(bar != lastBar) { lastBar = bar; OnBar(); }
}

double OnTester()
{
   double trades = TesterStatistics(STAT_TRADES), profit = TesterStatistics(STAT_PROFIT);
   if(Tag != "")
   {
      // per-trade export: close time, net $, result in R (risk units) -> challenge simulations
      int g = FileOpen("FVG\\deals_" + Tag + ".csv", FILE_WRITE | FILE_TXT | FILE_ANSI | FILE_COMMON);
      if(g != INVALID_HANDLE && HistorySelect(0, TimeCurrent()))
      {
         double bal = TesterStatistics(STAT_INITIAL_DEPOSIT);
         for(int i = 0; i < HistoryDealsTotal(); i++)
         {
            ulong d = HistoryDealGetTicket(i);
            if(HistoryDealGetInteger(d, DEAL_ENTRY) != DEAL_ENTRY_OUT) continue;
            double net = HistoryDealGetDouble(d, DEAL_PROFIT) + HistoryDealGetDouble(d, DEAL_SWAP) + HistoryDealGetDouble(d, DEAL_COMMISSION);
            FileWriteString(g, StringFormat("%s,%.2f,%.4f\n", TimeToString((datetime)HistoryDealGetInteger(d, DEAL_TIME), TIME_DATE | TIME_MINUTES),
                                            net, net / (bal * RiskPercent / 100)));
            bal += net;
         }
         FileClose(g);
      }
      string p = StringFormat("%.2f,%.1f,%.2f,%.2f,%.1f,%.1f,%d,%d,%d,%d,%.0f,%d", MinGapATR, MinScoreFVG, EntryFrac, SL_ATR,
                              RiskRewardRatio, BE_R, PendingExpiryBars, MaxHoldBars, UseOBFilter, KZ_NYEnd, ADX_Min, UseD1Filter);
      string name = Tag + "_" + p; StringReplace(name, ",", "_");
      int f = FileOpen("FVG\\" + name + ".csv", FILE_WRITE | FILE_TXT | FILE_ANSI | FILE_COMMON);
      if(f != INVALID_HANDLE)
      {
         FileWriteString(f, StringFormat("%s,%s,%d,%.2f,%.2f,%.1f,%.2f,%.2f,%.2f\n", Tag, p, (int)trades, profit,
            TesterStatistics(STAT_PROFIT_FACTOR), trades > 0 ? TesterStatistics(STAT_PROFIT_TRADES) / trades * 100 : 0,
            TesterStatistics(STAT_EQUITY_DDREL_PERCENT), TesterStatistics(STAT_RECOVERY_FACTOR), TesterStatistics(STAT_SHARPE_RATIO)));
         FileClose(f);
      }
   }
   return trades >= 30 && profit > 0 ? TesterStatistics(STAT_RECOVERY_FACTOR) : 0;   // optimizer: recovery factor, min 30 trades
}
