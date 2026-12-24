//+------------------------------------------------------------------+
//|                                                    MTMonitor.mq5 |
//|  EA de monitorizacion. NO OPERA. Uno por terminal, en un grafico |
//|  aparte. Tres funciones que se activan por separado:             |
//|                                                                  |
//|  DASHBOARD    Cada X seg envia el estado de la cuenta a Supabase |
//|               (conexion, Algo Trading, EAs cargados, balance,    |
//|               equity, flotante, posiciones y cerrado hoy).       |
//|  TELEGRAM     Mensaje por cada operacion abierta, modificada o   |
//|               cerrada, y por las ordenes pendientes.             |
//|  HEALTHCHECKS Ping cada X seg (OK o /fail con el motivo). Si la  |
//|               VPS o MT5 caen, Healthchecks te avisa.             |
//|                                                                  |
//|  URLs a permitir en Herramientas > Opciones > Asesores Expertos  |
//|  > "Permitir WebRequest para las URL listadas":                  |
//|     https://hc-ping.com          (si usas Healthchecks)          |
//|     https://api.telegram.org     (si usas Telegram)              |
//|     https://TU-PROYECTO.supabase.co   (si usas el Dashboard)     |
//+------------------------------------------------------------------+
#property copyright "MT Monitor"
#property version   "1.10"
#property description "Monitor: dashboard, avisos de operaciones por Telegram y alarmas Healthchecks. No opera."

#define MTM_VERSION "1.10"

//--- Parametros
input group "General"
input string InpNombre       = "";     // Nombre de esta cuenta (aparece en Telegram)
input string InpVPS          = "";     // VPS donde corre este terminal (ej. VPS1)
input int    InpMinEAs       = 1;      // EAs que deben estar cargados en este terminal (0 = no comprobar)
input int    InpIntervalo    = 30;     // Segundos entre envios de estado (dashboard y Healthchecks)

input group "Dashboard"
input bool   InpDashboard    = false;  // Enviar estado al dashboard
input string InpSupabaseURL  = "";     // Project URL de Supabase (https://xxxx.supabase.co)
input string InpSupabaseKey  = "";     // Clave publishable de Supabase (sb_publishable_...)
input string InpDashSecret   = "";     // Clave secreta de los EAs (la crea Claude con la base de datos)
input int    InpHoraDia      = 8;      // Hora de Madrid en que empieza el "dia" (informe de +500)
input bool   InpHistorial    = true;   // Enviar la curva historica y las ultimas 10 operaciones

input group "Telegram"
input bool   InpTelegram     = false;  // Enviar operaciones a Telegram
input string InpToken        = "";     // Token del bot (te lo da @BotFather)
input string InpChatId       = "";     // Tu Chat ID (vacio = mostrarlo en la pestana Expertos)
input long   InpFiltroMagic  = -1;     // Solo este magic number (-1 = todas, 0 = solo manuales)
input int    InpEsperaSeg    = 2;      // Segundos de espera tras abrir, para leer el SL/TP definitivo
input bool   InpAvisarModif  = true;   // Avisar de cambios de SL/TP
input int    InpModifCadaSeg = 60;     // Maximo un aviso de SL/TP por operacion cada X seg (trailing)
input bool   InpAvisarPend   = true;   // Avisar de ordenes pendientes colocadas y canceladas
input bool   InpAvisarInicio = true;   // Al arrancar, enviar resumen de posiciones abiertas
input bool   InpEmojis       = true;   // Usar emojis en los mensajes

input group "Healthchecks y movil"
input string InpPingURL      = "";     // URL de ping de Healthchecks (vacio = no usar)
input bool   InpPushMovil    = false;  // Push a la app MetaTrader del movil cuando cambie el estado

//--- Estado interno
bool     g_dash = false, g_tg = false, g_hc = false;
datetime g_lastStatus  = 0;
string   g_ultimoEstado = "";
int      g_lastDashCode = 0;
int      g_lastHcCode   = 0;

//--- Historial para el dashboard
string   g_hist[];            // lotes de puntos de balance por enviar
string   g_tradesJson  = "";  // ultimas 10 operaciones por enviar
int      g_histTry     = 0;
bool     g_histStarted = false;
bool     g_histDone    = false;
bool     g_histDirty   = false;
datetime g_lastHist    = 0;
datetime g_histWait    = 0;

struct Track
  {
   ulong    pos;        // ticket de la posicion (0 = hueco libre)
   bool     notified;   // ya se aviso de la apertura
   datetime queuedAt;
   string   sym;
   int      dir;        // 0 = compra, 1 = venta
   double   price;
   double   vol;
   double   sl;         // ultimo SL avisado (-1 = desconocido)
   double   tp;         // ultimo TP avisado (-1 = desconocido)
   bool     dirty;      // cambio de SL/TP pendiente de avisar
   datetime lastMod;
  };

Track  g_t[];
string g_out[];   // cola de mensajes de Telegram
int    g_try[];

//+------------------------------------------------------------------+
//| Utilidades                                                       |
//+------------------------------------------------------------------+
string Emo(const ushort a, const ushort b = 0)
  {
   if(!InpEmojis)
      return("");
   string s = ShortToString(a);
   if(b != 0)
      s += ShortToString(b);
   return(s + " ");
  }

string O_ACENTO() { return(ShortToString((ushort)0x00D3)); }
string FLECHA()   { return(" " + ShortToString((ushort)0x2192) + " "); }

string DirTxt(const int dir) { return(dir == 0 ? "COMPRA (BUY)" : "VENTA (SELL)"); }

string Activo(const string sym)
  {
   string up = sym;
   StringToUpper(up);
   if(StringFind(up, "XAU") == 0 || StringFind(up, "GOLD") >= 0)
      return(sym + " (Oro)");
   if(StringFind(up, "XAG") == 0 || StringFind(up, "SILVER") >= 0)
      return(sym + " (Plata)");
   return(sym);
  }

string Precio(const string sym, const double p)
  {
   return(DoubleToString(p, (int)SymbolInfoInteger(sym, SYMBOL_DIGITS)));
  }

string Lotes(const double v) { return(DoubleToString(v, 2)); }

string Dist(const string sym, const double from, const double to)
  {
   double pt = SymbolInfoDouble(sym, SYMBOL_POINT);
   if(pt <= 0.0)
      return("");
   return(" (" + IntegerToString((long)MathRound(MathAbs(from - to) / pt)) + " pts)");
  }

string TxtNivel(const string sym, const double entry, const double lvl, const string vacio)
  {
   if(lvl <= 0.0)
      return(vacio);
   return(Precio(sym, lvl) + Dist(sym, entry, lvl));
  }

string LineasSLTP(const string sym, const double entry, const double sl, const double tp)
  {
   return("SL: " + TxtNivel(sym, entry, sl, "sin SL") + "\n" +
          "TP: " + TxtNivel(sym, entry, tp, "sin TP") + "\n");
  }

string Pie()
  {
   string s = "";
   if(InpNombre != "")
      s += InpNombre + " | ";
   s += "Cuenta " + IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN)) +
        " | " + TimeToString(TimeCurrent(), TIME_SECONDS);
   return(s);
  }

string Motivo(const long r)
  {
   switch((int)r)
     {
      case DEAL_REASON_SL:     return("Stop Loss");
      case DEAL_REASON_TP:     return("Take Profit");
      case DEAL_REASON_SO:     return("Stop Out");
      case DEAL_REASON_EXPERT: return("cerrada por EA");
      case DEAL_REASON_CLIENT:
      case DEAL_REASON_MOBILE:
      case DEAL_REASON_WEB:    return("cierre manual");
     }
   return("cerrada");
  }

string TipoPend(const ENUM_ORDER_TYPE ty)
  {
   switch(ty)
     {
      case ORDER_TYPE_BUY_LIMIT:       return("COMPRA LIMIT (BUY LIMIT)");
      case ORDER_TYPE_SELL_LIMIT:      return("VENTA LIMIT (SELL LIMIT)");
      case ORDER_TYPE_BUY_STOP:        return("COMPRA STOP (BUY STOP)");
      case ORDER_TYPE_SELL_STOP:       return("VENTA STOP (SELL STOP)");
      case ORDER_TYPE_BUY_STOP_LIMIT:  return("BUY STOP LIMIT");
      case ORDER_TYPE_SELL_STOP_LIMIT: return("SELL STOP LIMIT");
      default:                         break;
     }
   return("");
  }

bool MagicOK(const long magic) { return(InpFiltroMagic < 0 || magic == InpFiltroMagic); }

string JsonEsc(string s)
  {
   StringReplace(s, "\\", "\\\\");
   StringReplace(s, "\"", "\\\"");
   StringReplace(s, "\r", "");
   StringReplace(s, "\n", "\\n");
   StringReplace(s, "\t", " ");
   return(s);
  }

string JStr(const string k, const string v)  { return("\"" + k + "\":\"" + JsonEsc(v) + "\""); }
string JNum(const string k, const double v)  { return("\"" + k + "\":" + DoubleToString(v, 2)); }
string JInt(const string k, const long v)    { return("\"" + k + "\":" + IntegerToString(v)); }
string JBool(const string k, const bool v)   { return("\"" + k + "\":" + (v ? "true" : "false")); }

// POST con cuerpo de texto. Devuelve el codigo HTTP (-1 = error de WebRequest)
int Post(const string url, const string headers, const string body, string &respuesta)
  {
   char   data[];
   char   res[];
   string rh;
   int n = StringToCharArray(body, data, 0, WHOLE_ARRAY, CP_UTF8);
   if(n > 0)
      ArrayResize(data, n - 1);   // quitar el 0 final
   ResetLastError();
   int code = WebRequest("POST", url, headers, 5000, data, res, rh);
   respuesta = (code == -1) ? "" : CharArrayToString(res, 0, WHOLE_ARRAY, CP_UTF8);
   return(code);
  }

void AvisoPermiso(const string url)
  {
   Print("MTMonitor: falta permitir la URL. Herramientas > Opciones > Asesores Expertos > ",
         "'Permitir WebRequest para las URL listadas' y anade ", url);
  }

//+------------------------------------------------------------------+
//| Fechas: inicio del dia para "cerrado hoy"                        |
//+------------------------------------------------------------------+
datetime UltimoDomingo(const int year, const int month)   // 00:00 del ultimo domingo del mes
  {
   MqlDateTime t;
   ZeroMemory(t);
   t.year = year;
   t.mon  = month + 1;
   t.day  = 1;
   if(t.mon == 13)
     {
      t.mon = 1;
      t.year++;
     }
   datetime ultimoDia = StructToTime(t) - 86400;
   MqlDateTime l;
   TimeToStruct(ultimoDia, l);
   return(ultimoDia - l.day_of_week * 86400);
  }

int OffsetMadrid(const datetime gmt)   // segundos respecto a GMT (horario de verano de la UE)
  {
   MqlDateTime t;
   TimeToStruct(gmt, t);
   datetime ini = UltimoDomingo(t.year, 3) + 3600;    // ultimo domingo de marzo, 01:00 UTC
   datetime fin = UltimoDomingo(t.year, 10) + 3600;   // ultimo domingo de octubre, 01:00 UTC
   return((gmt >= ini && gmt < fin) ? 7200 : 3600);
  }

// Inicio del "dia" actual (a las InpHoraDia de Madrid), en hora del servidor.
// fecha = dia natural (AAAA-MM-DD) en que empezo ese periodo.
datetime InicioDia(string &fecha)
  {
   int h = InpHoraDia;
   if(h < 0 || h > 23)
      h = 8;
   datetime srv    = TimeTradeServer();
   datetime gmt    = TimeGMT();
   int      off    = OffsetMadrid(gmt);
   datetime t      = gmt + off - h * 3600;
   datetime inicio = t - (t % 86400) + h * 3600;        // hora de Madrid
   fecha = TimeToString(inicio, TIME_DATE);
   StringReplace(fecha, ".", "-");
   return(inicio - off + (srv - gmt));                  // a hora del servidor
  }

string FechaMenosUnDia(const string fecha)
  {
   string f = fecha;
   StringReplace(f, "-", ".");
   string r = TimeToString(StringToTime(f) - 86400, TIME_DATE);
   StringReplace(r, ".", "-");
   return(r);
  }

// Resultado cerrado (beneficio + swap + comisiones) entre dos momentos, en hora del servidor
double CerradoEntre(const datetime desde, const datetime hasta)
  {
   if(!HistorySelect(desde, hasta))
      return(0.0);
   double s = 0.0;
   int    n = HistoryDealsTotal();
   for(int i = 0; i < n; i++)
     {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0)
         continue;
      long ty = HistoryDealGetInteger(tk, DEAL_TYPE);
      if(ty != DEAL_TYPE_BUY && ty != DEAL_TYPE_SELL)
         continue;   // depositos y retiradas no cuentan
      s += HistoryDealGetDouble(tk, DEAL_PROFIT) + HistoryDealGetDouble(tk, DEAL_SWAP) +
           HistoryDealGetDouble(tk, DEAL_COMMISSION) + HistoryDealGetDouble(tk, DEAL_FEE);
     }
   return(s);
  }

//+------------------------------------------------------------------+
//| Estado de la cuenta: dashboard + Healthchecks + push             |
//+------------------------------------------------------------------+
int ContarOtrosEAs()
  {
   int  n     = 0;
   long yo    = ChartID();
   long chart = ChartFirst();
   while(chart >= 0)
     {
      if(chart != yo && ChartGetString(chart, CHART_EXPERT_NAME) != "")
         n++;
      chart = ChartNext(chart);
     }
   return(n);
  }

void Estado()
  {
   bool conectado = (TerminalInfoInteger(TERMINAL_CONNECTED) != 0);
   bool algo      = (TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) != 0);
   bool cuentaOK  = (AccountInfoInteger(ACCOUNT_TRADE_ALLOWED) != 0 && AccountInfoInteger(ACCOUNT_TRADE_EXPERT) != 0);
   int  eas       = ContarOtrosEAs();

   string problemas = "";
   if(!conectado)
      problemas += "Sin conexion con el broker. ";
   if(!algo)
      problemas += "Boton Algo Trading DESACTIVADO. ";
   if(!cuentaOK)
      problemas += "La cuenta no permite trading algoritmico. ";
   if(InpMinEAs > 0 && eas < InpMinEAs)
      problemas += "Solo " + IntegerToString(eas) + " de " + IntegerToString(InpMinEAs) + " EAs cargados. ";

   bool   ok     = (problemas == "");
   string cuenta = "Cuenta " + IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN)) + " @ " + AccountInfoString(ACCOUNT_SERVER);
   string msg    = ok ? (cuenta + ": OK (" + IntegerToString(eas) + " EAs cargados)") : (cuenta + ": PROBLEMA - " + problemas);

   //--- Healthchecks
   if(g_hc)
     {
      string r;
      int code = Post(ok ? InpPingURL : InpPingURL + "/fail", "Content-Type: text/plain; charset=utf-8\r\n", msg, r);
      if(code != g_lastHcCode)
        {
         if(code == -1 && GetLastError() == 4014)
            AvisoPermiso("https://hc-ping.com");
         else if(code != 200)
            Print("MTMonitor: Healthchecks respondio ", code);
         g_lastHcCode = code;
        }
     }

   //--- Dashboard
   if(g_dash)
     {
      string   fecha;
      datetime desde  = InicioDia(fecha);
      double   hoy    = CerradoEntre(desde, TimeTradeServer() + 3600);
      double   ayer   = CerradoEntre(desde - 86400, desde - 1);
      string body = "{" +
                    JStr("p_secret", InpDashSecret) + "," +
                    JInt("p_login", AccountInfoInteger(ACCOUNT_LOGIN)) + "," +
                    JStr("p_server", AccountInfoString(ACCOUNT_SERVER)) + "," +
                    JStr("p_company", AccountInfoString(ACCOUNT_COMPANY)) + "," +
                    JStr("p_currency", AccountInfoString(ACCOUNT_CURRENCY)) + "," +
                    JStr("p_vps", InpVPS) + "," +
                    JStr("p_label", InpNombre) + "," +
                    JBool("p_connected", conectado) + "," +
                    JBool("p_algo", algo && cuentaOK) + "," +
                    JInt("p_eas_loaded", eas) + "," +
                    JInt("p_eas_expected", InpMinEAs) + "," +
                    JNum("p_balance", AccountInfoDouble(ACCOUNT_BALANCE)) + "," +
                    JNum("p_equity", AccountInfoDouble(ACCOUNT_EQUITY)) + "," +
                    JNum("p_floating", AccountInfoDouble(ACCOUNT_PROFIT)) + "," +
                    JInt("p_positions", PositionsTotal()) + "," +
                    JNum("p_closed_today", hoy) + "," +
                    JStr("p_day", fecha) + "," +
                    JNum("p_prev_closed", ayer) + "," +
                    JStr("p_prev_day", FechaMenosUnDia(fecha)) + "," +
                    JStr("p_ea_version", MTM_VERSION) +
                    "}";
      string url = InpSupabaseURL;
      if(StringLen(url) > 0 && StringGetCharacter(url, StringLen(url) - 1) == '/')
         url = StringSubstr(url, 0, StringLen(url) - 1);
      string headers = "Content-Type: application/json\r\n"
                       "apikey: " + InpSupabaseKey + "\r\n";
      string r;
      int code = Post(url + "/rest/v1/rpc/mt_report", headers, body, r);
      bool okDash = (code >= 200 && code < 300);
      if(code != g_lastDashCode)
        {
         if(code == -1 && GetLastError() == 4014)
            AvisoPermiso(url);
         else if(okDash)
            Print("MTMonitor: dashboard conectado.");
         else
            Print("MTMonitor: el dashboard respondio ", code, " ", r);
         g_lastDashCode = code;
        }
     }

   //--- Registro y push cuando cambia el estado
   string estado = ok ? "OK" : problemas;
   if(estado != g_ultimoEstado)
     {
      Print("MTMonitor: ", msg);
      if(InpPushMovil && (g_ultimoEstado != "" || !ok))
         SendNotification(msg);
      g_ultimoEstado = estado;
     }
  }


//+------------------------------------------------------------------+
//| Historial: curva de balance desde el inicio y ultimas 10          |
//+------------------------------------------------------------------+
bool AfectaBalance(const ulong tk)
  {
   long ty = HistoryDealGetInteger(tk, DEAL_TYPE);
   return(ty != DEAL_TYPE_CREDIT && ty != DEAL_TYPE_BUY_CANCELED && ty != DEAL_TYPE_SELL_CANCELED);
  }

double ImporteDeal(const ulong tk)
  {
   return(HistoryDealGetDouble(tk, DEAL_PROFIT) + HistoryDealGetDouble(tk, DEAL_SWAP) +
          HistoryDealGetDouble(tk, DEAL_COMMISSION) + HistoryDealGetDouble(tk, DEAL_FEE));
  }

string DashURL()
  {
   string url = InpSupabaseURL;
   if(StringLen(url) > 0 && StringGetCharacter(url, StringLen(url) - 1) == '/')
      url = StringSubstr(url, 0, StringLen(url) - 1);
   return(url);
  }

string DashHeaders() { return("Content-Type: application/json\r\napikey: " + InpSupabaseKey + "\r\n"); }

string DashCuenta()
  {
   return(JStr("p_secret", InpDashSecret) + "," +
          JInt("p_login", AccountInfoInteger(ACCOUNT_LOGIN)) + "," +
          JStr("p_server", AccountInfoString(ACCOUNT_SERVER)));
  }

void PushLote(const string lote)
  {
   int n = ArraySize(g_hist);
   ArrayResize(g_hist, n + 1);
   g_hist[n] = lote;
  }

// completo = true: desde la primera operacion; false: solo los ultimos 3 dias
void PrepararHistorial(const bool completo)
  {
   ArrayResize(g_hist, 0);
   g_tradesJson = "";
   if(!HistorySelect(0, TimeTradeServer() + 3600))
      return;
   int  n   = HistoryDealsTotal();
   long off = (long)MathRound((double)(TimeTradeServer() - TimeGMT()) / 900.0) * 900;   // servidor -> UTC

   //--- 1) total de todo el historial, para cuadrar con el balance actual
   double total = 0.0;
   for(int i = 0; i < n; i++)
     {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0 || !AfectaBalance(tk))
         continue;
      total += ImporteDeal(tk);
     }
   double   run   = AccountInfoDouble(ACCOUNT_BALANCE) - total;   // 0 si el broker da el historial completo
   datetime desde = completo ? 0 : TimeTradeServer() - 3 * 86400;

   //--- 2) puntos de balance y datos para las ultimas operaciones
   ulong  pid[];   double ppr[];  double pvol[];  long pty[];  double pcom[];   // entradas por posicion
   ulong  oTk[];   double oEnt[]; int    oDir[];  double oCom[];                // salidas
   string lote = "";
   int    cnt  = 0;

   for(int i = 0; i < n; i++)
     {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0)
         continue;
      long ty = HistoryDealGetInteger(tk, DEAL_TYPE);
      if(ty == DEAL_TYPE_BUY || ty == DEAL_TYPE_SELL)
        {
         long   en  = HistoryDealGetInteger(tk, DEAL_ENTRY);
         ulong  pos = (ulong)HistoryDealGetInteger(tk, DEAL_POSITION_ID);
         double vol = HistoryDealGetDouble(tk, DEAL_VOLUME);
         double pr  = HistoryDealGetDouble(tk, DEAL_PRICE);
         int    k   = -1;
         for(int q = ArraySize(pid) - 1; q >= 0; q--)
            if(pid[q] == pos)
              {
               k = q;
               break;
              }
         double prevVol = (k >= 0) ? pvol[k] : 0.0;
         if(en == DEAL_ENTRY_OUT || en == DEAL_ENTRY_OUT_BY || en == DEAL_ENTRY_INOUT)
           {
            int m = ArraySize(oTk);
            ArrayResize(oTk, m + 1); ArrayResize(oEnt, m + 1); ArrayResize(oDir, m + 1); ArrayResize(oCom, m + 1);
            oTk[m]  = tk;
            oEnt[m] = (k >= 0) ? ppr[k] : 0.0;
            oDir[m] = (k >= 0) ? (pty[k] == DEAL_TYPE_BUY ? 0 : 1) : (ty == DEAL_TYPE_BUY ? 1 : 0);
            oCom[m] = (k >= 0) ? pcom[k] : 0.0;
            if(k >= 0)
              {
               pcom[k] = 0.0;
               pvol[k] = MathMax(0.0, pvol[k] - vol);
              }
           }
         if(en == DEAL_ENTRY_IN || en == DEAL_ENTRY_INOUT)
           {
            double v = (en == DEAL_ENTRY_INOUT) ? MathMax(0.0, vol - prevVol) : vol;   // en una inversion, solo la parte nueva
            if(k < 0 || pvol[k] <= 0.0)
              {
               if(k < 0)
                 {
                  k = ArraySize(pid);
                  ArrayResize(pid, k + 1); ArrayResize(ppr, k + 1); ArrayResize(pvol, k + 1); ArrayResize(pty, k + 1); ArrayResize(pcom, k + 1);
                  pid[k] = pos;
                 }
               ppr[k]  = pr;
               pvol[k] = v;
               pty[k]  = ty;
               pcom[k] = HistoryDealGetDouble(tk, DEAL_COMMISSION);
              }
            else
              {
               ppr[k]   = (ppr[k] * pvol[k] + pr * v) / (pvol[k] + v);   // precio medio (netting)
               pvol[k] += v;
               pcom[k] += HistoryDealGetDouble(tk, DEAL_COMMISSION);
              }
           }
        }

      if(!AfectaBalance(tk))
         continue;
      double amt = ImporteDeal(tk);
      if(amt == 0.0)
         continue;
      run += amt;
      datetime t = (datetime)HistoryDealGetInteger(tk, DEAL_TIME);
      if(t < desde)
         continue;
      string kind = (ty == DEAL_TYPE_BUY || ty == DEAL_TYPE_SELL) ? "t" : (ty == DEAL_TYPE_BALANCE ? "c" : "o");
      if(cnt > 0)
         lote += ",";
      lote += "[" + IntegerToString((long)tk) + "," + IntegerToString((long)t - off) + "," +
              DoubleToString(run, 2) + ",\"" + kind + "\"]";
      cnt++;
      if(cnt >= 400)
        {
         PushLote(lote);
         lote = "";
         cnt  = 0;
        }
     }
   if(cnt > 0)
      PushLote(lote);

   //--- 3) ultimas 10 operaciones cerradas (la mas reciente primero)
   string js = "";
   int    no = ArraySize(oTk);
   for(int j = no - 1, c = 0; j >= 0 && c < 10; j--, c++)
     {
      ulong  tk  = oTk[j];
      string sym = HistoryDealGetString(tk, DEAL_SYMBOL);
      int    dg  = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
      if(dg <= 0)
         dg = 5;
      double res = ImporteDeal(tk) + oCom[j];
      datetime t = (datetime)HistoryDealGetInteger(tk, DEAL_TIME);
      if(c > 0)
         js += ",";
      js += "[" + IntegerToString((long)tk) + "," + IntegerToString((long)t - off) + ",\"" + JsonEsc(sym) + "\"," +
            IntegerToString(oDir[j]) + "," + DoubleToString(HistoryDealGetDouble(tk, DEAL_VOLUME), 2) + "," +
            DoubleToString(oEnt[j], dg) + "," + DoubleToString(HistoryDealGetDouble(tk, DEAL_PRICE), dg) + "," +
            IntegerToString(dg) + ",\"" + JsonEsc(Motivo(HistoryDealGetInteger(tk, DEAL_REASON))) + "\"," +
            DoubleToString(res, 2) + "]";
     }
   g_tradesJson = "[" + js + "]";
  }

// Un paso por segundo: envia un lote, o las operaciones, o prepara el siguiente envio
void PasoHistorial(const datetime now)
  {
   if(!g_dash || !InpHistorial || g_lastDashCode < 200 || g_lastDashCode >= 300 || now < g_histWait)
      return;

   string r;
   if(ArraySize(g_hist) > 0)
     {
      int code = Post(DashURL() + "/rest/v1/rpc/mt_history", DashHeaders(),
                      "{" + DashCuenta() + ",\"p_points\":[" + g_hist[0] + "]}", r);
      if(code >= 200 && code < 300)
        {
         int n = ArraySize(g_hist);
         for(int i = 1; i < n; i++)
            g_hist[i - 1] = g_hist[i];
         ArrayResize(g_hist, n - 1);
         g_histTry = 0;
        }
      else if(++g_histTry >= 5)
        {
         Print("MTMonitor: no se pudo enviar el historial (", code, " ", r, "). Se reintenta en 5 minutos.");
         ArrayResize(g_hist, 0);
         g_tradesJson  = "";
         g_histTry     = 0;
         g_histStarted = g_histDone;
         g_histWait    = now + 300;
        }
      return;
     }

   if(g_tradesJson != "")
     {
      int code = Post(DashURL() + "/rest/v1/rpc/mt_trades", DashHeaders(),
                      "{" + DashCuenta() + ",\"p_trades\":" + g_tradesJson + "}", r);
      if(code >= 200 && code < 300)
        {
         g_tradesJson = "";
         g_histTry    = 0;
         if(!g_histDone)
           {
            g_histDone = true;
            Print("MTMonitor: historial enviado al dashboard.");
           }
        }
      else if(++g_histTry >= 5)
        {
         Print("MTMonitor: no se pudieron enviar las ultimas operaciones (", code, " ", r, ").");
         g_tradesJson  = "";
         g_histTry     = 0;
         g_histStarted = g_histDone;
         g_histWait    = now + 300;
        }
      return;
     }

   if(!g_histStarted)
     {
      g_histStarted = true;
      g_lastHist    = now;
      PrepararHistorial(true);
      Print("MTMonitor: enviando el historial completo al dashboard (", ArraySize(g_hist), " lotes)...");
      return;
     }

   if(g_histDone && (g_histDirty || now - g_lastHist >= 900))
     {
      g_histDirty = false;
      g_lastHist  = now;
      PrepararHistorial(false);
     }
  }

//+------------------------------------------------------------------+
//| Telegram: seguimiento de posiciones                              |
//+------------------------------------------------------------------+
int FindT(const ulong pos)
  {
   if(pos == 0)
      return(-1);
   for(int i = 0; i < ArraySize(g_t); i++)
      if(g_t[i].pos == pos)
         return(i);
   return(-1);
  }

int AddT(const ulong pos)
  {
   int n = ArraySize(g_t);
   int k = -1;
   for(int i = 0; i < n; i++)
      if(g_t[i].pos == 0)
        {
         k = i;
         break;
        }
   if(k < 0)
     {
      ArrayResize(g_t, n + 1);
      k = n;
     }
   g_t[k].pos      = pos;
   g_t[k].notified = false;
   g_t[k].queuedAt = TimeLocal();
   g_t[k].sym      = "";
   g_t[k].dir      = 0;
   g_t[k].price    = 0.0;
   g_t[k].vol      = 0.0;
   g_t[k].sl       = -1.0;
   g_t[k].tp       = -1.0;
   g_t[k].dirty    = false;
   g_t[k].lastMod  = 0;
   return(k);
  }

bool CargarDesdePos(const int k)
  {
   if(!PositionSelectByTicket(g_t[k].pos))
      return(false);
   g_t[k].sym   = PositionGetString(POSITION_SYMBOL);
   g_t[k].dir   = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 0 : 1;
   g_t[k].price = PositionGetDouble(POSITION_PRICE_OPEN);
   g_t[k].vol   = PositionGetDouble(POSITION_VOLUME);
   return(true);
  }

//+------------------------------------------------------------------+
//| Telegram: cola y envio                                           |
//+------------------------------------------------------------------+
void Encolar(const string txt)
  {
   if(!g_tg)
      return;
   int n = ArraySize(g_out);
   ArrayResize(g_out, n + 1);
   ArrayResize(g_try, n + 1);
   g_out[n] = txt;
   g_try[n] = 0;
   Print("MTMonitor Telegram: ", txt);
  }

void QuitarPrimero()
  {
   int n = ArraySize(g_out);
   for(int i = 1; i < n; i++)
     {
      g_out[i - 1] = g_out[i];
      g_try[i - 1] = g_try[i];
     }
   if(n > 0)
     {
      ArrayResize(g_out, n - 1);
      ArrayResize(g_try, n - 1);
     }
  }

// 1 = enviado, 0 = reintentar, -1 = descartar
int EnviarTelegram(const string txt)
  {
   string body = "{" + JStr("chat_id", InpChatId) + "," + JStr("text", txt) + ",\"disable_web_page_preview\":true}";
   string r;
   int code = Post("https://api.telegram.org/bot" + InpToken + "/sendMessage", "Content-Type: application/json\r\n", body, r);
   if(code == 200)
      return(1);
   if(code == -1)
     {
      if(GetLastError() == 4014)
         AvisoPermiso("https://api.telegram.org");
      else
         Print("MTMonitor: error de red al enviar a Telegram.");
      return(0);
     }
   Print("MTMonitor: Telegram respondio ", code, ": ", r);
   if(code == 429 || code >= 500)
      return(0);
   return(-1);   // token o chat id incorrectos
  }

void BuscarChatId()
  {
   char   data[];
   char   res[];
   string rh;
   ResetLastError();
   int code = WebRequest("GET", "https://api.telegram.org/bot" + InpToken + "/getUpdates", "", 5000, data, res, rh);
   if(code == -1)
     {
      if(GetLastError() == 4014)
         AvisoPermiso("https://api.telegram.org");
      else
         Print("MTMonitor: error de red al buscar el Chat ID.");
      return;
     }
   if(code != 200)
     {
      Print("MTMonitor: Telegram respondio ", code, ". Revisa el token del bot.");
      return;
     }
   string r   = CharArrayToString(res, 0, WHOLE_ARRAY, CP_UTF8);
   string key = "\"chat\":{\"id\":";
   int    p   = StringFind(r, key);
   if(p < 0)
     {
      Print("MTMonitor: no hay mensajes. Escribe /start a tu bot en Telegram y vuelve a cargar el EA.");
      return;
     }
   p += StringLen(key);
   int e = p;
   while(e < StringLen(r))
     {
      ushort c = StringGetCharacter(r, e);
      if(c == ',' || c == '}')
         break;
      e++;
     }
   Print("MTMonitor: TU CHAT ID ES ", StringSubstr(r, p, e - p),
         "  -> copialo en InpChatId y vuelve a cargar el EA.");
  }

//+------------------------------------------------------------------+
//| Telegram: mensajes                                               |
//+------------------------------------------------------------------+
void AvisarApertura(const int k)
  {
   double sl = 0.0, tp = 0.0;
   if(CargarDesdePos(k))
     {
      sl = PositionGetDouble(POSITION_SL);
      tp = PositionGetDouble(POSITION_TP);
     }
   string sym = g_t[k].sym;
   Encolar((g_t[k].dir == 0 ? Emo(0xD83D, 0xDFE2) : Emo(0xD83D, 0xDD34)) +
           "NUEVA OPERACI" + O_ACENTO() + "N | " + DirTxt(g_t[k].dir) + "\n" +
           Activo(sym) + "\n" +
           "Entrada: " + Precio(sym, g_t[k].price) + "\n" +
           LineasSLTP(sym, g_t[k].price, sl, tp) +
           "Lotes: " + Lotes(g_t[k].vol) + "\n" +
           Pie());
   g_t[k].notified = true;
   g_t[k].sl       = sl;
   g_t[k].tp       = tp;
   g_t[k].dirty    = false;
   g_t[k].lastMod  = 0;
  }

void AvisarModificacion(const int k)
  {
   if(!CargarDesdePos(k))
      return;
   double sl = PositionGetDouble(POSITION_SL);
   double tp = PositionGetDouble(POSITION_TP);
   if(sl == g_t[k].sl && tp == g_t[k].tp)
      return;

   string sym = g_t[k].sym;
   double en  = g_t[k].price;
   string lsl = "SL: " + TxtNivel(sym, en, sl, "sin SL");
   string ltp = "TP: " + TxtNivel(sym, en, tp, "sin TP");
   if(g_t[k].sl >= 0.0 && sl != g_t[k].sl)
      lsl = "SL: " + TxtNivel(sym, en, g_t[k].sl, "sin SL") + FLECHA() + TxtNivel(sym, en, sl, "sin SL");
   if(g_t[k].tp >= 0.0 && tp != g_t[k].tp)
      ltp = "TP: " + TxtNivel(sym, en, g_t[k].tp, "sin TP") + FLECHA() + TxtNivel(sym, en, tp, "sin TP");

   Encolar(Emo(0x270F, 0xFE0F) + "SL/TP MODIFICADO | " + DirTxt(g_t[k].dir) + "\n" +
           Activo(sym) + "\n" +
           "Entrada: " + Precio(sym, en) + "\n" +
           lsl + "\n" + ltp + "\n" +
           Pie());
   g_t[k].sl      = sl;
   g_t[k].tp      = tp;
   g_t[k].lastMod = TimeLocal();
  }

//+------------------------------------------------------------------+
//| Eventos                                                          |
//+------------------------------------------------------------------+
int OnInit()
  {
   ArrayResize(g_t, 0);
   ArrayResize(g_out, 0);
   ArrayResize(g_try, 0);
   g_ultimoEstado = "";
   g_lastDashCode = 0;
   g_lastHcCode   = 0;
   g_lastStatus   = 0;
   ArrayResize(g_hist, 0);
   g_tradesJson  = "";
   g_histTry     = 0;
   g_histStarted = false;
   g_histDone    = false;
   g_histDirty   = false;
   g_histWait    = 0;

   //--- Dashboard
   g_dash = InpDashboard;
   if(g_dash && (StringFind(InpSupabaseURL, "https://") != 0 || InpSupabaseKey == "" || InpDashSecret == ""))
     {
      Print("MTMonitor: Dashboard desactivado. Rellena InpSupabaseURL, InpSupabaseKey e InpDashSecret.");
      g_dash = false;
     }

   //--- Healthchecks
   g_hc = (InpPingURL != "");
   if(g_hc && StringFind(InpPingURL, "https://") != 0)
     {
      Print("MTMonitor: Healthchecks desactivado. La URL de ping debe empezar por https://");
      g_hc = false;
     }

   //--- Telegram
   g_tg = InpTelegram;
   if(g_tg && InpToken == "")
     {
      Print("MTMonitor: Telegram desactivado. Rellena InpToken con el token de tu bot (@BotFather).");
      g_tg = false;
     }
   if(g_tg && InpChatId == "")
     {
      BuscarChatId();
      g_tg = false;
     }

   if(!g_dash && !g_tg && !g_hc && !InpPushMovil)
     {
      Print("MTMonitor: no hay ninguna funcion activa. Activa Dashboard, Telegram o Healthchecks.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   //--- Posiciones ya abiertas (para Telegram)
   if(g_tg)
     {
      string lista  = "";
      int    cuenta = 0;
      int    total  = PositionsTotal();
      for(int i = 0; i < total; i++)
        {
         ulong tk = PositionGetTicket(i);
         if(tk == 0)
            continue;
         if(!MagicOK(PositionGetInteger(POSITION_MAGIC)))
            continue;
         int k = AddT(tk);
         if(!CargarDesdePos(k))
           {
            g_t[k].pos = 0;
            continue;
           }
         g_t[k].notified = true;
         g_t[k].sl       = PositionGetDouble(POSITION_SL);
         g_t[k].tp       = PositionGetDouble(POSITION_TP);
         cuenta++;
         if(cuenta <= 20)
            lista += "- " + DirTxt(g_t[k].dir) + " " + g_t[k].sym + " " + Lotes(g_t[k].vol) +
                     " lotes @ " + Precio(g_t[k].sym, g_t[k].price) +
                     " | SL " + TxtNivel(g_t[k].sym, g_t[k].price, g_t[k].sl, "-") +
                     " | TP " + TxtNivel(g_t[k].sym, g_t[k].price, g_t[k].tp, "-") + "\n";
        }
      if(cuenta > 20)
         lista += "... y " + IntegerToString(cuenta - 20) + " mas\n";
      if(InpAvisarInicio)
         Encolar(Emo(0x2705) + "MT Monitor conectado\n" +
                 IntegerToString(cuenta) + " posiciones abiertas" +
                 (cuenta > 0 ? ":\n" + lista : "\n") +
                 Pie());
     }

   if(!EventSetTimer(1))
     {
      Print("MTMonitor: no se pudo crear el temporizador.");
      return(INIT_FAILED);
     }

   Print("MTMonitor ", MTM_VERSION, ": Dashboard ", (g_dash ? "SI" : "NO"),
         " | Telegram ", (g_tg ? "SI" : "NO"),
         " | Healthchecks ", (g_hc ? "SI" : "NO"));
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   EventKillTimer();
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   // No hace nada: trabaja con el temporizador y los eventos de trading.
  }

//+------------------------------------------------------------------+
void OnTimer()
  {
   datetime now = TimeLocal();

   //--- Estado (dashboard, Healthchecks, push)
   int intervalo = (InpIntervalo < 10) ? 10 : InpIntervalo;
   if(now - g_lastStatus >= intervalo)
     {
      g_lastStatus = now;
      Estado();
     }

   //--- Historial para el dashboard
   PasoHistorial(now);

   if(!g_tg)
      return;

   //--- Telegram: aperturas pendientes de avisar y cambios de SL/TP
   for(int i = 0; i < ArraySize(g_t); i++)
     {
      if(g_t[i].pos == 0)
         continue;
      if(!g_t[i].notified)
        {
         if(now - g_t[i].queuedAt >= InpEsperaSeg)
            AvisarApertura(i);
         continue;
        }
      if(g_t[i].dirty && now - g_t[i].lastMod >= InpModifCadaSeg)
        {
         g_t[i].dirty = false;
         AvisarModificacion(i);
        }
     }

   //--- Telegram: un mensaje por segundo como maximo
   if(ArraySize(g_out) > 0)
     {
      int r = EnviarTelegram(g_out[0]);
      g_try[0]++;
      if(r != 0 || g_try[0] >= 5)
         QuitarPrimero();
     }
  }

//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
  {
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD)
      g_histDirty = true;   // refrescar curva y ultimas operaciones
   if(!g_tg)
      return;
   switch(trans.type)
     {
      case TRADE_TRANSACTION_DEAL_ADD:     TratarDeal(trans);             break;
      case TRADE_TRANSACTION_POSITION:     TratarPosicion(trans);         break;
      case TRADE_TRANSACTION_ORDER_ADD:    TratarPendienteNueva(trans);   break;
      case TRADE_TRANSACTION_ORDER_DELETE: TratarPendienteBorrada(trans); break;
      default:                             break;
     }
  }

//+------------------------------------------------------------------+
void TratarDeal(const MqlTradeTransaction &t)
  {
   if(!HistoryDealSelect(t.deal))
     {
      HistorySelect(TimeCurrent() - 7 * 86400, TimeCurrent() + 86400);
      if(!HistoryDealSelect(t.deal))
         return;
     }
   long dtype = HistoryDealGetInteger(t.deal, DEAL_TYPE);
   if(dtype != DEAL_TYPE_BUY && dtype != DEAL_TYPE_SELL)
      return;
   if(!MagicOK(HistoryDealGetInteger(t.deal, DEAL_MAGIC)))
      return;

   long   entry = HistoryDealGetInteger(t.deal, DEAL_ENTRY);
   ulong  pos   = (ulong)HistoryDealGetInteger(t.deal, DEAL_POSITION_ID);
   string sym   = HistoryDealGetString(t.deal, DEAL_SYMBOL);
   double price = HistoryDealGetDouble(t.deal, DEAL_PRICE);
   double vol   = HistoryDealGetDouble(t.deal, DEAL_VOLUME);
   int    dDir  = (dtype == DEAL_TYPE_BUY) ? 0 : 1;

   //--- Apertura
   if(entry == DEAL_ENTRY_IN || entry == DEAL_ENTRY_INOUT)
     {
      int k = FindT(pos);
      if(k >= 0 && g_t[k].notified && entry == DEAL_ENTRY_IN)
        {
         double sl = 0.0, tp = 0.0, tot = vol;
         if(PositionSelectByTicket(pos))
           {
            sl  = PositionGetDouble(POSITION_SL);
            tp  = PositionGetDouble(POSITION_TP);
            tot = PositionGetDouble(POSITION_VOLUME);
           }
         Encolar((dDir == 0 ? Emo(0xD83D, 0xDFE2) : Emo(0xD83D, 0xDD34)) +
                 "AUMENTO DE POSICI" + O_ACENTO() + "N | " + DirTxt(dDir) + "\n" +
                 Activo(sym) + "\n" +
                 "Entrada: " + Precio(sym, price) + "\n" +
                 LineasSLTP(sym, price, sl, tp) +
                 "Lotes: +" + Lotes(vol) + " (total " + Lotes(tot) + ")\n" +
                 Pie());
         g_t[k].vol = tot;
         return;
        }
      if(k < 0)
         k = AddT(pos);
      g_t[k].notified = false;
      g_t[k].queuedAt = TimeLocal();
      g_t[k].sym      = sym;
      g_t[k].dir      = dDir;
      g_t[k].price    = price;
      g_t[k].vol      = vol;
      return;   // se avisa desde OnTimer tras InpEsperaSeg, con el SL/TP ya puesto
     }

   //--- Cierre
   if(entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_OUT_BY)
     {
      int k = FindT(pos);
      if(k >= 0 && !g_t[k].notified)
         AvisarApertura(k);

      int    posDir  = (k >= 0) ? g_t[k].dir : 1 - dDir;
      double res     = HistoryDealGetDouble(t.deal, DEAL_PROFIT) +
                       HistoryDealGetDouble(t.deal, DEAL_SWAP) +
                       HistoryDealGetDouble(t.deal, DEAL_COMMISSION);
      long   reason  = HistoryDealGetInteger(t.deal, DEAL_REASON);
      bool   parcial = PositionSelectByTicket(pos);
      double resto   = parcial ? PositionGetDouble(POSITION_VOLUME) : 0.0;

      Encolar(Emo(0xD83C, 0xDFC1) + (parcial ? "CIERRE PARCIAL" : "CERRADA") + " | " + DirTxt(posDir) + "\n" +
              Activo(sym) + "\n" +
              "Cierre: " + Precio(sym, price) + " (" + Motivo(reason) + ")\n" +
              "Lotes: " + Lotes(vol) + (parcial ? " (quedan " + Lotes(resto) + ")" : "") + "\n" +
              "Resultado: " + (res >= 0.0 ? "+" : "") + DoubleToString(res, 2) + " " +
              AccountInfoString(ACCOUNT_CURRENCY) + "\n" +
              Pie());

      if(k >= 0)
        {
         if(parcial)
            g_t[k].vol = resto;
         else
            g_t[k].pos = 0;
        }
     }
  }

//+------------------------------------------------------------------+
void TratarPosicion(const MqlTradeTransaction &t)
  {
   if(!InpAvisarModif)
      return;
   int k = FindT(t.position);
   if(k < 0)
     {
      if(!PositionSelectByTicket(t.position))
         return;
      if(!MagicOK(PositionGetInteger(POSITION_MAGIC)))
         return;
      k = AddT(t.position);
      if(!CargarDesdePos(k))
        {
         g_t[k].pos = 0;
         return;
        }
      g_t[k].notified = true;
     }
   if(!g_t[k].notified)
      return;   // el aviso de apertura aun pendiente ya llevara el SL/TP nuevo
   g_t[k].dirty = true;
  }

//+------------------------------------------------------------------+
void TratarPendienteNueva(const MqlTradeTransaction &t)
  {
   if(!InpAvisarPend)
      return;
   string tipo = TipoPend(t.order_type);
   if(tipo == "")
      return;
   long magic = 0;
   if(OrderSelect(t.order))
      magic = OrderGetInteger(ORDER_MAGIC);
   if(!MagicOK(magic))
      return;

   Encolar(Emo(0x23F3) + "ORDEN PENDIENTE | " + tipo + "\n" +
           Activo(t.symbol) + "\n" +
           "Precio: " + Precio(t.symbol, t.price) + "\n" +
           LineasSLTP(t.symbol, t.price, t.price_sl, t.price_tp) +
           "Lotes: " + Lotes(t.volume) + "\n" +
           Pie());
  }

//+------------------------------------------------------------------+
void TratarPendienteBorrada(const MqlTradeTransaction &t)
  {
   if(!InpAvisarPend)
      return;
   string tipo = TipoPend(t.order_type);
   if(tipo == "")
      return;
   if(t.order_state != ORDER_STATE_CANCELED && t.order_state != ORDER_STATE_EXPIRED)
      return;   // si se ejecuto, llega el aviso de NUEVA OPERACION
   long magic = 0;
   if(HistoryOrderSelect(t.order))
      magic = HistoryOrderGetInteger(t.order, ORDER_MAGIC);
   if(!MagicOK(magic))
      return;

   Encolar(Emo(0x274C) + "PENDIENTE " + (t.order_state == ORDER_STATE_EXPIRED ? "CADUCADA" : "CANCELADA") +
           " | " + tipo + "\n" +
           Activo(t.symbol) + "\n" +
           "Precio: " + Precio(t.symbol, t.price) + "\n" +
           Pie());
  }
//+------------------------------------------------------------------+
