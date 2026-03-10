#property copyright "ALGOX AI Smart Trader"
#property version   "1.00"
#property strict
#property description "ALGOX AI Smart Trader - MT5 EA for XAUUSD scalping (M5 optimized)"

#include <Trade/Trade.mqh>

CTrade trade;

input ulong            InpMagicNumber              = 550021;
input ENUM_TIMEFRAMES  InpWorkingTF                = PERIOD_M5;
input bool             InpUseHTFConfirmation       = false;
input ENUM_TIMEFRAMES  InpHigherTF                 = PERIOD_M15;

input int              InpAlmaLength               = 34;
input double           InpAlmaOffset               = 0.85;
input double           InpAlmaSigma                = 6.0;

input int              InpRsiPeriod                = 14;
input int              InpRsiEmaPeriod             = 20;
input int              InpEmaTrendPeriod           = 200;
input int              InpAdxPeriod                = 14;
input int              InpAtrPeriod                = 14;

input double           InpRiskPercent              = 1.0;
input double           InpSL_ATR_Mult              = 1.5;
input double           InpTP_ATR_Mult              = 3.0;
input double           InpTrailATRMult             = 1.0;
input double           InpBreakEvenATRMult         = 1.0;

input int              InpVolumeSMAPeriod          = 14;
input double           InpVolumeStrengthMult       = 1.2;
input double           InpAdxMin                   = 20.0;
input bool             InpRequireVolumeFilter      = true;
input bool             InpRequireAtrIncreasing     = true;
input bool             InpUseSupportResistance     = true;
input int              InpSRLookbackBars           = 50;
input double           InpSRBufferPoints           = 10.0;
input int              InpMaxTradesPerDay          = 5;
input int              InpMinMinutesBetweenTrades  = 10;

input double           InpMaxSpreadPoints          = 50.0;
input double           InpMinAtrPoints             = 20.0;
input double           InpMaxDrawdownPercent       = 20.0;
input bool             InpEnablePushNotifications  = true;
input bool             InpEnableDebugLogs          = true;

int      hRSI = INVALID_HANDLE;
int      hEMA200 = INVALID_HANDLE;
int      hADX = INVALID_HANDLE;
int      hATR = INVALID_HANDLE;

datetime g_lastBarTime = 0;
datetime g_lastTradeTime = 0;
double   g_peakEquity = 0.0;
int      g_dayOfYear = -1;
string   g_lastSkipReason = "";

void DebugLog(const string msg)
{
   if(InpEnableDebugLogs)
      Print("[ALGOX] ", msg);
}

void DebugSkip(const string reason)
{
   if(!InpEnableDebugLogs)
      return;
   if(g_lastSkipReason == reason)
      return;
   g_lastSkipReason = reason;
   Print("[ALGOX][SKIP] ", reason);
}

//+------------------------------------------------------------------+
//| Utility: normalize lots to broker constraints                    |
//+------------------------------------------------------------------+
double NormalizeLots(const double lots_raw)
{
   const double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   const double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   const double lotStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   double lots = MathMax(minLot, MathMin(maxLot, lots_raw));
   lots = MathFloor(lots / lotStep) * lotStep;
   if(lots < minLot)
      lots = minLot;
   return NormalizeDouble(lots, 2);
}

//+------------------------------------------------------------------+
//| ALMA calculation on series arrays                                |
//+------------------------------------------------------------------+
double CalcALMA(const MqlRates &rates[], const int total, const int shift, const bool useClose,
                const int len, const double offset, const double sigma)
{
   if(total < (shift + len))
      return EMPTY_VALUE;

   const double m = offset * (len - 1);
   const double s = len / sigma;

   double num = 0.0;
   double den = 0.0;

   for(int i = 0; i < len; i++)
   {
      const double w = MathExp(-((i - m) * (i - m)) / (2.0 * s * s));
      const double p = useClose ? rates[shift + i].close : rates[shift + i].open;
      num += p * w;
      den += w;
   }

   if(den == 0.0)
      return EMPTY_VALUE;

   return num / den;
}

//+------------------------------------------------------------------+
//| EMA on generic array (series: index 0 = latest)                 |
//+------------------------------------------------------------------+
double CalcEMAOnSeries(const double &src[], const int total, const int period, const int shift)
{
   if(total <= shift + period)
      return EMPTY_VALUE;

   const int start = total - 1;
   const double alpha = 2.0 / (period + 1.0);

   double ema = src[start];
   for(int i = start - 1; i >= shift; i--)
      ema = alpha * src[i] + (1.0 - alpha) * ema;

   return ema;
}

//+------------------------------------------------------------------+
//| Count today's executed entries (by symbol+magic)                 |
//+------------------------------------------------------------------+
int CountTodayEntries()
{
   MqlDateTime now;
   TimeToStruct(TimeCurrent(), now);
   now.hour = 0;
   now.min = 0;
   now.sec = 0;
   const datetime dayStart = StructToTime(now);

   if(!HistorySelect(dayStart, TimeCurrent()))
      return 0;

   const int total = (int)HistoryDealsTotal();
   int count = 0;

   for(int i = 0; i < total; i++)
   {
      const ulong deal = HistoryDealGetTicket(i);
      if(deal == 0)
         continue;

      const string sym = HistoryDealGetString(deal, DEAL_SYMBOL);
      const ulong magic = (ulong)HistoryDealGetInteger(deal, DEAL_MAGIC);
      const long entry = HistoryDealGetInteger(deal, DEAL_ENTRY);

      if(sym == _Symbol && magic == InpMagicNumber && entry == DEAL_ENTRY_IN)
         count++;
   }
   return count;
}

//+------------------------------------------------------------------+
//| Do we already have position in direction?                        |
//+------------------------------------------------------------------+
bool HasPositionType(const ENUM_POSITION_TYPE type)
{
   const int total = (int)PositionsTotal();
   for(int i = 0; i < total; i++)
   {
      const ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
         continue;

      if(!PositionSelectByTicket(ticket))
         continue;

      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber)
         continue;
      if((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE) == type)
         return true;
   }
   return false;
}

//+------------------------------------------------------------------+
//| Support/Resistance from recent highs/lows                        |
//+------------------------------------------------------------------+
bool CalcSupportResistance(const MqlRates &rates[], const int total, double &support, double &resistance)
{
   if(!InpUseSupportResistance)
   {
      support = 0.0;
      resistance = 0.0;
      return true;
   }

   if(InpSRLookbackBars < 5)
      return false;

   const int need = InpSRLookbackBars + 2;
   if(total < need)
      return false;

   support = DBL_MAX;
   resistance = -DBL_MAX;

   for(int i = 1; i <= InpSRLookbackBars; i++)
   {
      if(rates[i].low < support)
         support = rates[i].low;
      if(rates[i].high > resistance)
         resistance = rates[i].high;
   }

   return (support < resistance);
}


//+------------------------------------------------------------------+
//| Draw signal arrow on chart                                       |
//+------------------------------------------------------------------+
void DrawSignalArrow(const bool isBuy, const datetime t, const double price)
{
   const string name = (isBuy ? "ALGOX_BUY_" : "ALGOX_SELL_") + IntegerToString((long)t);
   if(ObjectFind(0, name) != -1)
      return;

   ObjectCreate(0, name, OBJ_ARROW, 0, t, price);
   ObjectSetInteger(0, name, OBJPROP_ARROWCODE, isBuy ? 241 : 242);
   ObjectSetInteger(0, name, OBJPROP_COLOR, isBuy ? clrLime : clrTomato);
   ObjectSetInteger(0, name, OBJPROP_WIDTH, 2);
}

//+------------------------------------------------------------------+
//| HTF confirmation based on ALMA relation                          |
//+------------------------------------------------------------------+
bool HTFConfirms(const bool isBuy)
{
   if(!InpUseHTFConfirmation)
      return true;

   MqlRates htfRates[];
   ArraySetAsSeries(htfRates, true);
   const int need = InpAlmaLength + 3;
   const int copied = CopyRates(_Symbol, InpHigherTF, 0, need, htfRates);
   if(copied < need)
      return false;

   const double c0 = CalcALMA(htfRates, copied, 0, true,  InpAlmaLength, InpAlmaOffset, InpAlmaSigma);
   const double o0 = CalcALMA(htfRates, copied, 0, false, InpAlmaLength, InpAlmaOffset, InpAlmaSigma);
   if(c0 == EMPTY_VALUE || o0 == EMPTY_VALUE)
      return false;

   return isBuy ? (c0 > o0) : (c0 < o0);
}

//+------------------------------------------------------------------+
//| Calculate lot size from risk and SL distance                     |
//+------------------------------------------------------------------+
double CalcRiskLot(const double stopDistancePrice)
{
   if(stopDistancePrice <= 0)
      return 0.0;

   const double bal = AccountInfoDouble(ACCOUNT_BALANCE);
   const double riskMoney = bal * (InpRiskPercent / 100.0);

   const double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   const double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0.0 || tickValue <= 0.0)
      return 0.0;

   const double lossPerLot = (stopDistancePrice / tickSize) * tickValue;
   if(lossPerLot <= 0.0)
      return 0.0;

   return NormalizeLots(riskMoney / lossPerLot);
}

//+------------------------------------------------------------------+
//| Drawdown guard                                                    |
//+------------------------------------------------------------------+
bool IsDrawdownExceeded()
{
   const double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(eq > g_peakEquity)
      g_peakEquity = eq;

   if(g_peakEquity <= 0.0)
      return false;

   const double dd = 100.0 * (g_peakEquity - eq) / g_peakEquity;
   return dd >= InpMaxDrawdownPercent;
}

//+------------------------------------------------------------------+
//| Trailing management                                               |
//+------------------------------------------------------------------+
void ManageTrailing(const double atr)
{
   if(atr <= 0)
      return;

   const int total = (int)PositionsTotal();
   for(int i = total - 1; i >= 0; i--)
   {
      const ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber)
         continue;

      const ENUM_POSITION_TYPE type = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
      const double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      const double sl = PositionGetDouble(POSITION_SL);
      const double tp = PositionGetDouble(POSITION_TP);
      const double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      const double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

      if(type == POSITION_TYPE_BUY)
      {
         const double profitDist = bid - openPrice;
         if(profitDist < InpBreakEvenATRMult * atr)
            continue;

         double newSL = MathMax(sl, openPrice);
         const double trailSL = bid - InpTrailATRMult * atr;
         newSL = MathMax(newSL, trailSL);

         if(newSL > sl + (_Point * 2.0))
            trade.PositionModify(ticket, NormalizeDouble(newSL, _Digits), tp);
      }
      else if(type == POSITION_TYPE_SELL)
      {
         const double profitDist = openPrice - ask;
         if(profitDist < InpBreakEvenATRMult * atr)
            continue;

         double newSL = (sl == 0.0 ? openPrice : MathMin(sl, openPrice));
         const double trailSL = ask + InpTrailATRMult * atr;
         newSL = MathMin(newSL, trailSL);

         if(sl == 0.0 || newSL < sl - (_Point * 2.0))
            trade.PositionModify(ticket, NormalizeDouble(newSL, _Digits), tp);
      }
   }
}

//+------------------------------------------------------------------+
//| Expert initialization                                             |
//+------------------------------------------------------------------+
int OnInit()
{
   if(InpAlmaLength < 2 || InpRsiEmaPeriod < 2 || InpAtrPeriod < 2)
      return INIT_PARAMETERS_INCORRECT;

   trade.SetExpertMagicNumber((int)InpMagicNumber);
   trade.SetTypeFillingBySymbol(_Symbol);

   hRSI = iRSI(_Symbol, InpWorkingTF, InpRsiPeriod, PRICE_CLOSE);
   hEMA200 = iMA(_Symbol, InpWorkingTF, InpEmaTrendPeriod, 0, MODE_EMA, PRICE_CLOSE);
   hADX = iADX(_Symbol, InpWorkingTF, InpAdxPeriod);
   hATR = iATR(_Symbol, InpWorkingTF, InpAtrPeriod);

   if(hRSI == INVALID_HANDLE || hEMA200 == INVALID_HANDLE || hADX == INVALID_HANDLE || hATR == INVALID_HANDLE)
      return INIT_FAILED;

   g_peakEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   g_dayOfYear = dt.day_of_year;

   DebugLog("Init OK. Symbol=" + _Symbol + ", TF=" + EnumToString(InpWorkingTF) +
            ", AdxMin=" + DoubleToString(InpAdxMin,1) +
            ", VolFilter=" + (InpRequireVolumeFilter ? "ON" : "OFF") +
            ", AtrIncreasing=" + (InpRequireAtrIncreasing ? "ON" : "OFF") +
            ", SR=" + (InpUseSupportResistance ? "ON" : "OFF") +
            ", SRLookback=" + IntegerToString(InpSRLookbackBars));

   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| Expert deinitialization                                           |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   if(hRSI != INVALID_HANDLE) IndicatorRelease(hRSI);
   if(hEMA200 != INVALID_HANDLE) IndicatorRelease(hEMA200);
   if(hADX != INVALID_HANDLE) IndicatorRelease(hADX);
   if(hATR != INVALID_HANDLE) IndicatorRelease(hATR);
}

//+------------------------------------------------------------------+
//| Main loop                                                         |
//+------------------------------------------------------------------+
void OnTick()
{
   const datetime barTime = iTime(_Symbol, InpWorkingTF, 0);
   if(barTime == 0)
      return;

   double atrBuf[3];
   ArraySetAsSeries(atrBuf, true);
   if(CopyBuffer(hATR, 0, 0, 3, atrBuf) < 3)
      return;

   ManageTrailing(atrBuf[0]);

   if(barTime == g_lastBarTime)
      return;
   g_lastBarTime = barTime;
   g_lastSkipReason = "";

   if(IsDrawdownExceeded())
   {
      DebugSkip("Drawdown protection triggered");
      return;
   }

   const double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   const double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   const double spreadPoints = (ask - bid) / _Point;
   if(spreadPoints > InpMaxSpreadPoints)
   {
      DebugSkip("Spread too high: " + DoubleToString(spreadPoints, 1));
      return;
   }

   if((atrBuf[0] / _Point) < InpMinAtrPoints)
   {
      DebugSkip("Low volatility (ATR points): " + DoubleToString(atrBuf[0] / _Point, 1));
      return;
   }

   MqlDateTime now;
   TimeToStruct(TimeCurrent(), now);
   if(now.day_of_year != g_dayOfYear)
      g_dayOfYear = now.day_of_year;

   if(CountTodayEntries() >= InpMaxTradesPerDay)
   {
      DebugSkip("Max trades/day reached");
      return;
   }

   if((TimeCurrent() - g_lastTradeTime) < (InpMinMinutesBetweenTrades * 60))
   {
      DebugSkip("Trade cooldown active");
      return;
   }

   const int barsNeed = MathMax(MathMax(MathMax(InpAlmaLength + 5, InpVolumeSMAPeriod + 5), InpSRLookbackBars + 5), 300);
   MqlRates rates[];
   ArraySetAsSeries(rates, true);
   const int copied = CopyRates(_Symbol, InpWorkingTF, 0, barsNeed, rates);
   if(copied < barsNeed)
      return;

   double rsiBuf[300];
   ArraySetAsSeries(rsiBuf, true);
   const int copiedRsi = CopyBuffer(hRSI, 0, 0, 300, rsiBuf);
   if(copiedRsi < (InpRsiEmaPeriod + 5))
      return;

   double ema200[3], adx[3];
   ArraySetAsSeries(ema200, true);
   ArraySetAsSeries(adx, true);
   if(CopyBuffer(hEMA200, 0, 0, 3, ema200) < 3) return;
   if(CopyBuffer(hADX, 0, 0, 3, adx) < 3) return;

   const double close0 = CalcALMA(rates, copied, 0, true,  InpAlmaLength, InpAlmaOffset, InpAlmaSigma);
   const double open0  = CalcALMA(rates, copied, 0, false, InpAlmaLength, InpAlmaOffset, InpAlmaSigma);
   const double close1 = CalcALMA(rates, copied, 1, true,  InpAlmaLength, InpAlmaOffset, InpAlmaSigma);
   const double open1  = CalcALMA(rates, copied, 1, false, InpAlmaLength, InpAlmaOffset, InpAlmaSigma);

   if(close0 == EMPTY_VALUE || open0 == EMPTY_VALUE || close1 == EMPTY_VALUE || open1 == EMPTY_VALUE)
      return;

   const bool crossUp = (close1 <= open1 && close0 > open0);
   const bool crossDn = (close1 >= open1 && close0 < open0);

   const double rsiNow = rsiBuf[0];
   const double rsiEMA = CalcEMAOnSeries(rsiBuf, copiedRsi, InpRsiEmaPeriod, 0);
   if(rsiEMA == EMPTY_VALUE)
      return;
   const double priceClose = rates[0].close;

   double support = 0.0, resistance = 0.0;
   if(!CalcSupportResistance(rates, copied, support, resistance))
   {
      DebugSkip("Support/Resistance calculation failed");
      return;
   }

   const double srBuf = InpSRBufferPoints * _Point;
   const bool srBuyPass = (!InpUseSupportResistance ? true : priceClose > (resistance + srBuf));
   const bool srSellPass = (!InpUseSupportResistance ? true : priceClose < (support - srBuf));

   const bool adxStrong = adx[0] > InpAdxMin;
   const bool adxRising = adx[0] > adx[1];
   const bool atrIncreasing = atrBuf[0] > atrBuf[1];

   double volSum = 0.0;
   for(int i = 1; i <= InpVolumeSMAPeriod; i++)
      volSum += (double)rates[i].tick_volume;
   const double volSma = volSum / InpVolumeSMAPeriod;
   const bool strongVol = (double)rates[0].tick_volume > (volSma * InpVolumeStrengthMult);

   const bool volumePass = (InpRequireVolumeFilter ? strongVol : true);
   const bool atrPass = (InpRequireAtrIncreasing ? atrIncreasing : true);

   const bool buySignal = crossUp && (rsiNow > 50.0) && (rsiNow > rsiEMA) && (priceClose > ema200[0])
                          && adxStrong && adxRising && atrPass && volumePass && srBuyPass && HTFConfirms(true);

   const bool sellSignal = crossDn && (rsiNow < 50.0) && (rsiNow < rsiEMA) && (priceClose < ema200[0])
                           && adxStrong && atrPass && volumePass && srSellPass && HTFConfirms(false);

   const double slDist = atrBuf[0] * InpSL_ATR_Mult;
   const double tpDist = atrBuf[0] * InpTP_ATR_Mult;
   const double lots = CalcRiskLot(slDist);
   if(lots <= 0.0)
   {
      DebugSkip("Lot calculation returned <= 0");
      return;
   }

   if(!buySignal && !sellSignal)
   {
      DebugSkip("No valid signal. crossUp=" + (crossUp ? "true" : "false") + ", crossDn=" + (crossDn ? "true" : "false") +
                ", RSI=" + DoubleToString(rsiNow, 2) + ", RSI_EMA=" + DoubleToString(rsiEMA, 2) +
                ", ADX=" + DoubleToString(adx[0], 2) +
                ", ATRup=" + (atrIncreasing ? "true" : "false") +
                ", VolStrong=" + (strongVol ? "true" : "false") +
                ", VolNow=" + DoubleToString((double)rates[0].tick_volume, 0) +
                ", VolSMA=" + DoubleToString(volSma, 0) +
                ", SRbuy=" + (srBuyPass ? "true" : "false") +
                ", SRsell=" + (srSellPass ? "true" : "false"));
   }

   if(buySignal && !HasPositionType(POSITION_TYPE_BUY))
   {
      const double sl = NormalizeDouble(ask - slDist, _Digits);
      const double tp = NormalizeDouble(ask + tpDist, _Digits);
      if(trade.Buy(lots, _Symbol, 0.0, sl, tp, "ALGOX Buy"))
      {
         g_lastTradeTime = TimeCurrent();
         DrawSignalArrow(true, rates[0].time, rates[0].low - (10 * _Point));
         if(InpEnablePushNotifications)
            SendNotification("ALGOX AI Smart Trader BUY " + _Symbol + " lots=" + DoubleToString(lots, 2));
      }
      else
      {
         DebugLog("Buy failed. Retcode=" + IntegerToString((int)trade.ResultRetcode()) +
                  " Comment=" + trade.ResultComment());
      }
   }

   if(sellSignal && !HasPositionType(POSITION_TYPE_SELL))
   {
      const double sl = NormalizeDouble(bid + slDist, _Digits);
      const double tp = NormalizeDouble(bid - tpDist, _Digits);
      if(trade.Sell(lots, _Symbol, 0.0, sl, tp, "ALGOX Sell"))
      {
         g_lastTradeTime = TimeCurrent();
         DrawSignalArrow(false, rates[0].time, rates[0].high + (10 * _Point));
         if(InpEnablePushNotifications)
            SendNotification("ALGOX AI Smart Trader SELL " + _Symbol + " lots=" + DoubleToString(lots, 2));
      }
      else
      {
         DebugLog("Sell failed. Retcode=" + IntegerToString((int)trade.ResultRetcode()) +
                  " Comment=" + trade.ResultComment());
      }
   }
}
