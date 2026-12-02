#!/usr/bin/env bash
# Fokus-Wächter: prüft von außen, ob die Fokus-Instanzen erreichbar sind, und meldet per Telegram.
# Aufruf: pruefen.sh                      (normaler Lauf)
#         pruefen.sh --test <ausfall|wieder-da|zertifikat|alle>   (nur Testmeldungen, Zustand bleibt)
# Dieses Skript enthält keine Geheimnisse. Token und Chat-ID kommen aus der Umgebung.
set -euo pipefail

HOSTS=(fokus-astrid.astridbruggemann.com fokus-robin.astridbruggemann.com)
GEGENPROBE_URL="https://api.github.com"
SCHWELLEN=(14 7 3 1)

ZUSTAND="${ZUSTAND:-zustand/zustand.txt}"
CURL="${CURL:-curl}"
OPENSSL="${OPENSSL:-openssl}"
PAUSE_S="${WAECHTER_PAUSE_S:-15}"
JETZT="${WAECHTER_JETZT:-$(date +%s)}"

# ---------- Hilfsfunktionen ----------

# Uhrzeit in Berlin, z. B. "03.12. 14:03"
zeit_berlin() { TZ=Europe/Berlin date -d "@$1" '+%d.%m. %H:%M'; }
datum_berlin() { TZ=Europe/Berlin date -d "@$1" '+%d.%m.%Y'; }

# Meldungstexte (ohne Präfix), gemeinsam für echte Läufe und Testmodus
text_ausfall() { printf '🔴 %s ist nicht erreichbar (seit %s, Grund: %s)' "$1" "$2" "$3"; }
text_wieder() { printf '🟢 %s ist wieder erreichbar (ausgefallen seit %s, Dauer ca. %s Minuten)' "$1" "$2" "$3"; }
text_zert() {
  printf '🟠 Zertifikat von %s läuft in %s Tagen ab (%s). Caddy erneuert normalerweise automatisch ab 30 Tagen vor Ablauf; wenn diese Meldung kommt, hat das nicht geklappt.' "$1" "$2" "$3"
}

# Telegram senden. Der Token geht nur über stdin an curl (nie als Argument, nie ins Log).
# Rückgabe 0 nur bei {"ok":true}.
telegram() {
  local text="Fokus-Wächter: $1" antwort
  if [ -z "${TELEGRAM_BOT_TOKEN:-}" ] || [ -z "${TELEGRAM_CHAT_ID:-}" ]; then
    echo "::warning::Telegram-Zugangsdaten fehlen, Meldung nicht zugestellt" >&2
    return 1
  fi
  antwort=$(printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TELEGRAM_BOT_TOKEN" \
    | "$CURL" -sS --max-time 20 -K - \
        --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" \
        --data-urlencode "text=$text" 2>/dev/null) || return 1
  [[ "$antwort" =~ \"ok\"[[:space:]]*:[[:space:]]*true ]]
}

# ---------- Testmodus ----------

if [ "${1:-}" = "--test" ]; then
  art="${2:-}"
  fehler=0
  sende() {
    if telegram "TEST: $1"; then echo "Testmeldung zugestellt"; else
      echo "::warning::Testmeldung nicht zugestellt" >&2; fehler=1; fi
  }
  beispiel="${HOSTS[0]}"
  case "$art" in
    ausfall|wieder-da|zertifikat|alle) ;;
    *) echo "Aufruf: $0 --test <ausfall|wieder-da|zertifikat|alle>" >&2; exit 2 ;;
  esac
  if [ "$art" = ausfall ] || [ "$art" = alle ]; then
    sende "$(text_ausfall "$beispiel" "$(zeit_berlin "$((JETZT - 1800))")" "HTTP 502")"
  fi
  if [ "$art" = wieder-da ] || [ "$art" = alle ]; then
    sende "$(text_wieder "$beispiel" "$(zeit_berlin "$((JETZT - 1800))")" 30)"
  fi
  if [ "$art" = zertifikat ] || [ "$art" = alle ]; then
    sende "$(text_zert "$beispiel" 7 "$(datum_berlin "$((JETZT + 7 * 86400))")")"
  fi
  exit "$fehler"
fi

# ---------- Zustand ----------

declare -A FEHL ALARM SEIT ZERT
for h in "${HOSTS[@]}"; do FEHL[$h]=0; ALARM[$h]=0; SEIT[$h]=0; ZERT[$h]=-; done

if [ -f "$ZUSTAND" ]; then
  while read -r h f a s z _; do
    [ -n "${h:-}" ] || continue
    FEHL[$h]="${f#fehl=}"; ALARM[$h]="${a#alarm=}"; SEIT[$h]="${s#seit=}"; ZERT[$h]="${z#zert=}"
  done < "$ZUSTAND"
fi

schreibe_zustand() {
  mkdir -p "$(dirname "$ZUSTAND")"
  local tmp="$ZUSTAND.neu" h
  : > "$tmp"
  for h in "${HOSTS[@]}"; do
    echo "$h fehl=${FEHL[$h]} alarm=${ALARM[$h]} seit=${SEIT[$h]} zert=${ZERT[$h]}" >> "$tmp"
  done
  mv "$tmp" "$ZUSTAND"
}

# ---------- Prüfungen ----------

GRUND=""
# Gesund = HTTP 200 und Body mit "ok":true; Zertifikat wird von curl geprüft (kein -k).
# Ein Wiederholversuch nach PAUSE_S, bevor der Lauf als Fehlschlag zählt.
pruefe_host() {
  local versuch rc out code body
  for versuch in 1 2; do
    rc=0
    out=$("$CURL" -sS --max-time 30 -w '\n%{http_code}' "https://$1/api/health" 2>/dev/null) || rc=$?
    if [ "$rc" -eq 0 ]; then
      code="${out##*$'\n'}"
      body="${out%$'\n'*}"
      if [ "$code" != 200 ]; then
        GRUND="HTTP $code"
      elif [[ "$body" =~ \"ok\"[[:space:]]*:[[:space:]]*true ]]; then
        return 0
      else
        GRUND="unerwartete Antwort"
      fi
    else
      case "$rc" in
        28) GRUND="Zeitüberschreitung" ;;
        35|51|58|59|60|77|82|83|90|91) GRUND="Zertifikat ungültig" ;;
        6) GRUND="Name nicht auflösbar" ;;
        7) GRUND="Verbindung abgelehnt" ;;
        *) GRUND="Verbindungsfehler (curl $rc)" ;;
      esac
    fi
    if [ "$versuch" = 1 ]; then sleep "$PAUSE_S"; fi
  done
  return 1
}

# Restlaufzeit des Zertifikats: setzt ENDE (epoch) und RESTTAGE (volle Tage), beide leer wenn nicht lesbar.
ENDE=""
RESTTAGE=""
zert_tage() {
  local enddatum
  ENDE=""; RESTTAGE=""
  enddatum=$({ timeout 20 "$OPENSSL" s_client -servername "$1" -connect "$1:443" </dev/null 2>/dev/null \
    | "$OPENSSL" x509 -noout -enddate 2>/dev/null; } || true)
  enddatum="${enddatum#notAfter=}"
  [ -n "$enddatum" ] || return 0
  ENDE=$(date -d "$enddatum" +%s 2>/dev/null) || { ENDE=""; return 0; }
  RESTTAGE=$(( (ENDE - JETZT) / 86400 ))
}

# Meldung zustellen; bei Misserfolg Warnung, Zustand bleibt dann unverändert (Aufrufer prüft Rückgabe)
melde() {
  if telegram "$1"; then return 0; fi
  echo "::warning::Telegram-Meldung nicht zugestellt, nächster Lauf versucht es erneut" >&2
  return 1
}

declare -A OK GR TAGE ENDEEPOCH
ok_anzahl=0
for h in "${HOSTS[@]}"; do
  GRUND=""
  if pruefe_host "$h"; then OK[$h]=1; ok_anzahl=$((ok_anzahl + 1)); else OK[$h]=0; fi
  GR[$h]="$GRUND"
  zert_tage "$h"
  TAGE[$h]="$RESTTAGE"; ENDEEPOCH[$h]="$ENDE"
done

# Gegenprobe gegen Fehlalarm: scheitern alle Hosts, muss ein Fremdziel erreichbar sein
if [ "$ok_anzahl" -eq 0 ]; then
  if ! "$CURL" -sS --max-time 30 -o /dev/null "$GEGENPROBE_URL" 2>/dev/null; then
    echo "Gegenprobe $GEGENPROBE_URL scheitert ebenfalls: liegt am Runner, Lauf zählt nicht, Zustand unverändert"
    exit 0
  fi
fi

# ---------- Auswertung ----------

for h in "${HOSTS[@]}"; do
  if [ "${OK[$h]}" = 1 ]; then
    if [ "${ALARM[$h]}" = 1 ]; then
      dauer=$(( (JETZT - SEIT[$h]) / 60 ))
      if melde "$(text_wieder "$h" "$(zeit_berlin "${SEIT[$h]}")" "$dauer")"; then
        FEHL[$h]=0; ALARM[$h]=0; SEIT[$h]=0
      fi
    else
      FEHL[$h]=0; SEIT[$h]=0
    fi
    zeile="$h: ok, Zertifikat noch ${TAGE[$h]:-unbekannt} Tage"
    [ -n "${TAGE[$h]}" ] || zeile="$h: ok, Zertifikat unbekannt"
    echo "$zeile"
  else
    FEHL[$h]=$(( FEHL[$h] + 1 ))
    [ "${FEHL[$h]}" -ne 1 ] || SEIT[$h]="$JETZT"
    if [ "${FEHL[$h]}" -ge 2 ] && [ "${ALARM[$h]}" = 0 ]; then
      if melde "$(text_ausfall "$h" "$(zeit_berlin "${SEIT[$h]}")" "${GR[$h]}")"; then ALARM[$h]=1; fi
    fi
    echo "$h: FEHLER ${GR[$h]} (fehl=${FEHL[$h]})"
  fi

  # Zertifikat: je Schwelle genau eine Meldung, Rücksetzen nach Erneuerung
  tage="${TAGE[$h]}"
  if [ -n "$tage" ]; then
    if [ "$tage" -gt "${SCHWELLEN[0]}" ]; then
      ZERT[$h]=-
    else
      aktuell=""
      for s in "${SCHWELLEN[@]}"; do [ "$tage" -le "$s" ] && aktuell="$s"; done
      bisher="${ZERT[$h]}"
      if [ "$bisher" = - ] || [ "$aktuell" -lt "$bisher" ]; then
        if melde "$(text_zert "$h" "$tage" "$(datum_berlin "${ENDEEPOCH[$h]}")")"; then ZERT[$h]="$aktuell"; fi
      fi
    fi
  fi
done

schreibe_zustand
exit 0
