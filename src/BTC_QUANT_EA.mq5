#property strict
#property version   "1.10"
#property description "BTC QUANT EA - development build; demo testing only"

#include <Trade/Trade.mqh>
CTrade trade;

//-------------------- Inputs --------------------
input ulong  MagicNumber              = 26061201;
input double RiskPerTradePercent       = 0.50; // 0.5% of current equity
input double DailyLossLimitPercent     = 1.00; // includes floating P/L
input double WeeklyLossLimitPercent    = 3.00; // includes floating P/L
input double MaxDrawdownPercent        = 5.00; // equity peak-to-current
input int    MaxTradesPerDay           = 2;
input int    MaxSpreadPoints           = 5000; // must be calibrated for XM BTCUSD
input int    SlippagePoints            = 100;
input double CommissionPerLotRoundTurn = 0.0;  // set from actual XM account conditions
input int    EMA_Fast                  = 50;
input int    EMA_Slow                  = 200;
input int    ATR_Period                = 14;
input int    RangeBars                 = 20;
input double ATR_Buffer                = 0.30;
input double RewardRisk                = 2.0;
input double MaxStopATR                = 4.0;

int emaFastHandle = INVALID_HANDLE;
int emaSlowHandle = INVALID_HANDLE;
int atrHandle     = INVALID_HANDLE;
int bandsHandle   = INVALID_HANDLE;
datetime lastM5Bar = 0;
string gvPrefix, dayKey, weekKey, peakKey;

//-------------------- Period keys --------------------
string DateKey(datetime t)
{
   MqlDateTime d; TimeToStruct(t,d);
   return StringFormat("%04d%02d%02d",d.year,d.mon,d.day);
}

string WeekDateKey(datetime t)
{
   MqlDateTime d; TimeToStruct(t,d);
   int back=(d.day_of_week+6)%7; // Monday start
   datetime monday=t-(back*86400);
   MqlDateTime m; TimeToStruct(monday,m);
   return StringFormat("%04d%02d%02d",m.year,m.mon,m.day);
}

void RefreshPeriodBaselines()
{
   datetime now=TimeCurrent();
   string dk=DateKey(now), wk=WeekDateKey(now);
   if(!GlobalVariableCheck(dayKey) || GlobalVariableGet(gvPrefix+"DAY_ID")!=StringToDouble(dk))
   {
      GlobalVariableSet(dayKey,AccountInfoDouble(ACCOUNT_EQUITY));
      GlobalVariableSet(gvPrefix+"DAY_ID",StringToDouble(dk));
   }
   if(!GlobalVariableCheck(weekKey) || GlobalVariableGet(gvPrefix+"WEEK_ID")!=StringToDouble(wk))
   {
      GlobalVariableSet(weekKey,AccountInfoDouble(ACCOUNT_EQUITY));
      GlobalVariableSet(gvPrefix+"WEEK_ID",StringToDouble(wk));
   }
}

//-------------------- Indicators --------------------
double Buf(int handle,int buffer,int shift)
{
   double a[]; ArraySetAsSeries(a,true);
   if(handle==INVALID_HANDLE || CopyBuffer(handle,buffer,shift,1,a)!=1) return EMPTY_VALUE;
   return a[0];
}

double BandWidth(int shift)
{
   double up=Buf(bandsHandle,1,shift), lo=Buf(bandsHandle,2,shift);
   if(up==EMPTY_VALUE || lo==EMPTY_VALUE || up<=lo) return -1;
   return up-lo;
}

bool IsCompression()
{
   double now=BandWidth(1); if(now<=0) return false;
   int below=0;
   for(int i=2;i<=101;i++)
   {
      double w=BandWidth(i); if(w<=0) return false;
      if(w<now) below++;
   }
   return below<=20; // current width is in the lowest ~20% of the sample
}

bool TrendAllows(bool buy)
{
   double fast=Buf(emaFastHandle,0,1), slow=Buf(emaSlowHandle,0,1);
   if(fast==EMPTY_VALUE || slow==EMPTY_VALUE) return false;
   return buy ? fast>slow : fast<slow;
}

//-------------------- Signal logic --------------------
bool CompressionBreakout(bool buy)
{
   if(!IsCompression() || !TrendAllows(buy)) return false;
   double hi=-DBL_MAX, lo=DBL_MAX;
   for(int i=3;i<=RangeBars+2;i++)
   {
      hi=MathMax(hi,iHigh(_Symbol,PERIOD_M5,i));
      lo=MathMin(lo,iLow(_Symbol,PERIOD_M5,i));
   }
   double o2=iOpen(_Symbol,PERIOD_M5,2), c2=iClose(_Symbol,PERIOD_M5,2);
   double o1=iOpen(_Symbol,PERIOD_M5,1), c1=iClose(_Symbol,PERIOD_M5,1);
   double h1=iHigh(_Symbol,PERIOD_M5,1), l1=iLow(_Symbol,PERIOD_M5,1);
   double atr=Buf(atrHandle,0,1); if(atr==EMPTY_VALUE || atr<=0) return false;
   double tol=atr*0.20;
   if(buy) return c2>hi && l1<=hi+tol && c1>hi && c1>o1;
   return c2<lo && h1>=lo-tol && c1<lo && c1<o1;
}

bool LiquiditySweep(bool buy)
{
   if(!TrendAllows(buy)) return false;
   double hi=-DBL_MAX, lo=DBL_MAX;
   for(int i=3;i<=RangeBars+2;i++)
   {
      hi=MathMax(hi,iHigh(_Symbol,PERIOD_M5,i));
      lo=MathMin(lo,iLow(_Symbol,PERIOD_M5,i));
   }
   double h2=iHigh(_Symbol,PERIOD_M5,2), l2=iLow(_Symbol,PERIOD_M5,2);
   double c2=iClose(_Symbol,PERIOD_M5,2), c1=iClose(_Symbol,PERIOD_M5,1);
   double o1=iOpen(_Symbol,PERIOD_M5,1);
   if(buy) return l2<lo && c2>lo && c1>h2 && c1>o1;
   return h2>hi && c2<hi && c1<l2 && c1<o1;
}

//-------------------- Risk controls --------------------
bool HasOurPosition()
{
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket==0) continue;
      if(PositionGetString(POSITION_SYMBOL)==_Symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC)==MagicNumber) return true;
   }
   return false;
}

bool AnyPositionOnSymbol()
{
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket==0) continue;
      if(PositionGetString(POSITION_SYMBOL)==_Symbol) return true;
   }
   return false;
}

int EntriesToday()
{
   MqlDateTime d; TimeToStruct(TimeCurrent(),d); d.hour=0; d.min=0; d.sec=0;
   if(!HistorySelect(StructToTime(d),TimeCurrent())) return 0;
   int n=0;
   for(int i=0;i<HistoryDealsTotal();i++)
   {
      ulong t=HistoryDealGetTicket(i); if(t==0) continue;
      if(HistoryDealGetString(t,DEAL_SYMBOL)!=_Symbol) continue;
      if((ulong)HistoryDealGetInteger(t,DEAL_MAGIC)!=MagicNumber) continue;
      ENUM_DEAL_ENTRY e=(ENUM_DEAL_ENTRY)HistoryDealGetInteger(t,DEAL_ENTRY);
      if(e==DEAL_ENTRY_IN || e==DEAL_ENTRY_INOUT) n++;
   }
   return n;
}

bool RiskProtectionOK()
{
   RefreshPeriodBaselines();
   double eq=AccountInfoDouble(ACCOUNT_EQUITY);
   double dayBase=GlobalVariableGet(dayKey), weekBase=GlobalVariableGet(weekKey);
   double peak=GlobalVariableGet(peakKey);
   if(eq>peak){ peak=eq; GlobalVariableSet(peakKey,peak); }
   if(dayBase>0 && (dayBase-eq)/dayBase*100.0>=DailyLossLimitPercent)
   { Print("BTC QUANT: daily equity loss limit reached; no new entries."); return false; }
   if(weekBase>0 && (weekBase-eq)/weekBase*100.0>=WeeklyLossLimitPercent)
   { Print("BTC QUANT: weekly equity loss limit reached; no new entries."); return false; }
   if(peak>0 && (peak-eq)/peak*100.0>=MaxDrawdownPercent)
   { Print("BTC QUANT: maximum drawdown reached; no new entries."); return false; }
   return true;
}

double CalcVolume(ENUM_ORDER_TYPE type,double entry,double sl)
{
   double equity=AccountInfoDouble(ACCOUNT_EQUITY);
   double riskCash=equity*RiskPerTradePercent/100.0;
   double minVol=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);
   double maxVol=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX);
   double step=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
   if(step<=0 || minVol<=0) return 0;
   double pnl=0;
   if(!OrderCalcProfit(type,_Symbol,1.0,entry,sl,pnl)) return 0;
   double lossPerLot=MathAbs(pnl)+CommissionPerLotRoundTurn;
   if(lossPerLot<=0) return 0;
   double vol=MathFloor((riskCash/lossPerLot)/step)*step;
   vol=MathMin(vol,maxVol);
   if(vol<minVol) return 0; // never force the broker's minimum lot
   double check=0;
   if(!OrderCalcProfit(type,_Symbol,vol,entry,sl,check)) return 0;
   double estimatedLoss=MathAbs(check)+CommissionPerLotRoundTurn*vol;
   if(estimatedLoss>riskCash+0.0000001) return 0;
   return NormalizeDouble(vol,8);
}

bool OpenTrade(bool buy)
{
   double atr=Buf(atrHandle,0,1); if(atr==EMPTY_VALUE || atr<=0) return false;
   double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK), bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   double entry=buy?ask:bid;
   double structural=buy?DBL_MAX:-DBL_MAX;
   for(int i=1;i<=10;i++)
   {
      if(buy) structural=MathMin(structural,iLow(_Symbol,PERIOD_M5,i));
      else structural=MathMax(structural,iHigh(_Symbol,PERIOD_M5,i));
   }
   double sl=buy?structural-atr*ATR_Buffer:structural+atr*ATR_Buffer;
   double distance=MathAbs(entry-sl);
   if(distance<=0 || distance>atr*MaxStopATR) return false;
   double tp=buy?entry+distance*RewardRisk:entry-distance*RewardRisk;
   int digits=(int)SymbolInfoInteger(_Symbol,SYMBOL_DIGITS);
   sl=NormalizeDouble(sl,digits); tp=NormalizeDouble(tp,digits);
   long stopLevel=SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL);
   if(distance<stopLevel*_Point) return false;
   ENUM_ORDER_TYPE type=buy?ORDER_TYPE_BUY:ORDER_TYPE_SELL;
   double volume=CalcVolume(type,entry,sl);
   if(volume<=0){ Print("BTC QUANT: no trade; minimum volume exceeds configured risk."); return false; }
   bool ok=buy?trade.Buy(volume,_Symbol,0,sl,tp,"BTC QUANT BUY"):
               trade.Sell(volume,_Symbol,0,sl,tp,"BTC QUANT SELL");
   if(!ok) Print("Order rejected. Retcode: ",trade.ResultRetcode()," ",trade.ResultRetcodeDescription());
   return ok;
}

//-------------------- Lifecycle --------------------
int OnInit()
{
   if(RiskPerTradePercent<=0 || DailyLossLimitPercent<=0 ||
      WeeklyLossLimitPercent<=0 || MaxDrawdownPercent<=0 ||
      MaxTradesPerDay<1 || RewardRisk<=0) return INIT_PARAMETERS_INCORRECT;

   emaFastHandle=iMA(_Symbol,PERIOD_H1,EMA_Fast,0,MODE_EMA,PRICE_CLOSE);
   emaSlowHandle=iMA(_Symbol,PERIOD_H1,EMA_Slow,0,MODE_EMA,PRICE_CLOSE);
   atrHandle=iATR(_Symbol,PERIOD_M5,ATR_Period);
   bandsHandle=iBands(_Symbol,PERIOD_M15,20,0,2.0,PRICE_CLOSE);
   if(emaFastHandle==INVALID_HANDLE || emaSlowHandle==INVALID_HANDLE ||
      atrHandle==INVALID_HANDLE || bandsHandle==INVALID_HANDLE) return INIT_FAILED;

   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(SlippagePoints);
   trade.SetTypeFillingBySymbol(_Symbol);

   gvPrefix=StringFormat("BQ_%I64d_%s_%I64u_",AccountInfoInteger(ACCOUNT_LOGIN),_Symbol,MagicNumber);
   dayKey=gvPrefix+"DAY_BASE"; weekKey=gvPrefix+"WEEK_BASE"; peakKey=gvPrefix+"PEAK";
   if(!GlobalVariableCheck(peakKey)) GlobalVariableSet(peakKey,AccountInfoDouble(ACCOUNT_EQUITY));
   RefreshPeriodBaselines();
   Print("BTC QUANT EA development build initialized. Demo testing only.");
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   if(emaFastHandle!=INVALID_HANDLE) IndicatorRelease(emaFastHandle);
   if(emaSlowHandle!=INVALID_HANDLE) IndicatorRelease(emaSlowHandle);
   if(atrHandle!=INVALID_HANDLE) IndicatorRelease(atrHandle);
   if(bandsHandle!=INVALID_HANDLE) IndicatorRelease(bandsHandle);
}

void OnTick()
{
   if(!RiskProtectionOK()) return;
   if(EntriesToday()>=MaxTradesPerDay) return;
   if(AnyPositionOnSymbol()) return; // one position per BTCUSD symbol

   double ask=SymbolInfoDouble(_Symbol,SYMBOL_ASK), bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   if(ask<=0 || bid<=0 || _Point<=0) return;
   if((ask-bid)/_Point>MaxSpreadPoints) return;

   datetime bar=iTime(_Symbol,PERIOD_M5,0);
   if(bar==0 || bar==lastM5Bar) return;
   lastM5Bar=bar;
   if(Bars(_Symbol,PERIOD_M5)<110 || Bars(_Symbol,PERIOD_M15)<110 ||
      Bars(_Symbol,PERIOD_H1)<EMA_Slow+5) return;

   bool buy=CompressionBreakout(true) || LiquiditySweep(true);
   bool sell=CompressionBreakout(false) || LiquiditySweep(false);
   if(buy && !sell) OpenTrade(true);
   else if(sell && !buy) OpenTrade(false);}
