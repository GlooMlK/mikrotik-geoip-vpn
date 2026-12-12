#!/bin/bash
# Локальный тест vless-ссылки на AI-доступность БЕЗ маршрутизации роутера.
# (Адаптация идеи Dainps/ai-vpn-checker: временный прокси-инстанс + батарея проб.)
#
# ⚠️ ВАЖНАЯ ГРАБЛЯ (выявлена 12.12 на живой сети): если путь до кандидата
# проходит через ПРОМЕЖУТОЧНЫЙ xray с sniffing destOverride (наш OVH), то
# внутренний REALITY-хэндшейк ПЕРЕХВАТЫВАЕТСЯ: транзит снифает SNI (у нас
# www.nvidia.com), подменяет адрес на домен и подключает вас к НАСТОЯЩЕМУ
# сайту → mihomo клиента получит чужой сертификат → «REALITY authentication
# failed», хотя ссылка рабочая. Сервер кандидата при этом не видит попытки.
# ЛЕЧЕНИЕ: тестируйте с нейтральной точки — флаг --remote SSH_ХОСТ.
#
# Использование:
#   ./test-vless-link.sh 'vless://...' [интерфейс]     # локально (путь до кандидата чист?)
#   ./test-vless-link.sh --remote ssh-хост 'vless://...'   # с нейтрального VPS
#   MIHOMO_BIN=/путь/к/mihomo — свой бинарь; на remote скачивается v1.19.30
set -euo pipefail

REMOTE=""
if [ "${1:-}" = "--remote" ]; then REMOTE="$2"; shift 2; fi
LINK="${1:?использование: $0 [--remote хост] 'vless://...' [интерфейс]}"
IFACE="${2:-en0}"
MIHOMO_BIN="${MIHOMO_BIN:-/tmp/mihomo-test/bin/mihomo}"
PORT=17890
UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/152 Safari/537.36"
AL="Accept-Language: en-US,en;q=0.9"

# ── vless:// → mihomo proxy-dict ─────────────────────────────────────
gen_cfg() { # $1=ссылка $2=iface('' = без бинда) $3=порт $4=файл
python3 - "$1" "$2" "$3" "$4" <<'PY'
import sys, json, urllib.parse
link, iface, port, out = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
u = urllib.parse.urlsplit(link)
q = dict(urllib.parse.parse_qsl(u.query))
proxy = {"name": "candidate", "type": "vless", "server": u.hostname,
         "port": u.port or 443, "uuid": u.username, "udp": True}
if iface: proxy["interface-name"] = iface
if q.get("flow"): proxy["flow"] = q["flow"]
if q.get("security") in ("tls", "reality"):
    proxy["tls"] = True
    proxy["servername"] = q.get("sni", u.hostname)
    proxy["client-fingerprint"] = q.get("fp", "chrome")
    if q.get("security") == "reality":
        proxy["reality-opts"] = {"public-key": q.get("pbk", ""), "short-id": q.get("sid", "")}
if q.get("type") == "ws":
    proxy["network"] = "ws"; proxy["ws-opts"] = {"path": q.get("path", "/")}
cfg = {"mixed-port": port, "log-level": "warning", "proxies": [proxy], "rules": ["MATCH,candidate"]}
json.dump(cfg, open(out, "w"), indent=1)
PY
}

# ── батарея из 5 проб через $P (аргументы curl) ──────────────────────
battery() { # $1 = префикс, остальное = curl-аргументы
  local P="$1"; shift
  local loc api g gr gred cg cl
  loc=$(curl -sL --max-time 20 -A "$UA" -H "$AL" "$@" "https://accounts.google.com/ServiceLogin" | grep -o 'loc=[A-Z][A-Z]' | head -1 | cut -d= -f2)
  api=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' "$@" 'https://generativelanguage.googleapis.com/v1beta/models?key=AIzaSyA4Q9TestDummyKey123')
  g=$(curl -s --max-time 12 -o /dev/null -w '%{http_code} %{redirect_url}' "$@" -A "$UA" https://gemini.google.com)
  gr=$(echo "$g" | awk '{print $1}'); gred=$(echo "$g" | awk '{print $2}')
  cg=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' "$@" -A "$UA" https://chatgpt.com)
  cl=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' "$@" -A "$UA" https://claude.ai)
  echo "$P  egress-IP: $(curl -s --max-time 12 "$@" https://ifconfig.me || echo НЕТ)"
  echo "  1) loc=${loc:-?}        $([ "${loc:-}" = RU ] && echo '🔴 веб-Gemini (1060) будет блокирован' || echo '🟢')"
  echo "  2) Gemini API=$api    $([ "$api" = 403 ] && echo '🔴 геоблок API' || echo '🟢 (400=ок)')"
  echo "  3) gemini web=$gr       $(echo "$gred" | grep -q sorry && echo '🔴 капча /sorry/' || echo '🟢')"
  echo "  4) chatgpt=$cg        $([ "$cg" = 403 ] && echo '🔴 CF WAF' || echo '🟢')"
  echo "  5) claude=$cl         $([ "$cl" = 403 ] && echo '🟡 CF-челлендж (норма датацентра)' || echo '🟢')"
}

# ── режим --remote: всё на нейтральном VPS ──────────────────────────
if [ -n "$REMOTE" ]; then
  D=$(mktemp -d /tmp/vless-link.XXXXXX)
  gen_cfg "$LINK" "" "$PORT" "$D/cfg.json"
  scp -q -o ConnectTimeout=10 "$D/cfg.json" "$REMOTE:/tmp/vless-cfg.json"
  ssh -o ConnectTimeout=15 "$REMOTE" "PORT=$PORT bash -s" <<'REMOTE_SH'
set -u
UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/152 Safari/537.36"
[ -x /tmp/mihomo ] || { cd /tmp && curl -sL --max-time 90 -o m.gz https://github.com/MetaCubeX/mihomo/releases/download/v1.19.30/mihomo-linux-amd64-v1.19.30.gz && gunzip -f m.gz && mv m mihomo && chmod +x mihomo; }
/tmp/mihomo -d /tmp -f /tmp/vless-cfg.json > /tmp/vless-mlog 2>&1 &
MP=$!
trap 'kill $MP 2>/dev/null; pkill -f "mihomo -d /tmp" 2>/dev/null; rm -f /tmp/vless-cfg.json /tmp/vless-mlog' EXIT
sleep 3
kill -0 $MP 2>/dev/null || { echo "🔴 mihomo упал:"; cat /tmp/vless-mlog; exit 1; }
P="-x http://127.0.0.1:$PORT"
AL="Accept-Language: en-US,en;q=0.9"
loc=$(curl -sL --max-time 20 -A "$UA" -H "$AL" $P "https://accounts.google.com/ServiceLogin" | grep -o 'loc=[A-Z][A-Z]' | head -1 | cut -d= -f2)
api=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' $P 'https://generativelanguage.googleapis.com/v1beta/models?key=AIzaSyA4Q9TestDummyKey123')
g=$(curl -s --max-time 12 -o /dev/null -w '%{http_code} %{redirect_url}' $P -A "$UA" https://gemini.google.com)
gr=$(echo "$g" | awk '{print $1}'); gred=$(echo "$g" | awk '{print $2}')
cg=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' $P -A "$UA" https://chatgpt.com)
cl=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' $P -A "$UA" https://claude.ai)
echo "  egress-IP: $(curl -s --max-time 12 $P https://ifconfig.me || echo НЕТ)"
echo "  1) loc=${loc:-?}        $([ "${loc:-}" = RU ] && echo '🔴 веб-Gemini (1060) будет блокирован' || echo '🟢')"
echo "  2) Gemini API=$api    $([ "$api" = 403 ] && echo '🔴 геоблок API' || echo '🟢 (400=ок)')"
echo "  3) gemini web=$gr       $(echo "$gred" | grep -q sorry && echo '🔴 капча /sorry/' || echo '🟢')"
echo "  4) chatgpt=$cg        $([ "$cg" = 403 ] && echo '🔴 CF WAF' || echo '🟢')"
echo "  5) claude=$cl         $([ "$cl" = 403 ] && echo '🟡 CF-челлендж (норма датацентра)' || echo '🟢')"
REMOTE_SH
  RC=$?
  rm -rf "$D"
  exit $RC
fi

# ── локальный режим ─────────────────────────────────────────────────
[ -x "$MIHOMO_BIN" ] || { echo "mihomo не найден: $MIHOMO_BIN"; exit 1; }
D=$(mktemp -d /tmp/vless-link.XXXXXX)
trap 'kill $MP 2>/dev/null; rm -rf "$D"' EXIT
gen_cfg "$LINK" "$IFACE" "$PORT" "$D/cfg.json"
"$MIHOMO_BIN" -d "$D" -f "$D/cfg.json" > "$D/log" 2>&1 &
MP=$!
sleep 3
kill -0 $MP 2>/dev/null || { echo "🔴 mihomo упал:"; cat "$D/log"; exit 1; }
battery "[local:$IFACE]" -x http://127.0.0.1:$PORT
