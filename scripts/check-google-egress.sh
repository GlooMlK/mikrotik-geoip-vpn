#!/bin/bash
# Батарея проверки egress-IP для AI-сервисов (двухточечная + скан утечек).
#
# Семантика проб (часть заимствована из Dainps/ai-vpn-checker, часть наша):
#   1) loc= в футере accounts.google.com — ГЛАВНАЯ проба для веб-Gemini (1060):
#      Google так метит IP; RU = подписанный веб-Гемини будет блокирован.
#      (!) API-проба ниже этого НЕ ловит: OVH с loc=RU даёт API 400 «allowed».
#   2) Gemini API dummy-key (из ai-vpn-checker): 400 = IP разрешён для API,
#      403 = геоблок API.
#   3) gemini.google.com: 2xx/3xx без редиректа на /sorry/ = ок;
#      редирект на /sorry/ = Google-капча/антибот на этом IP.
#   4) chatgpt.com: 2xx/3xx = ок; 403 = Cloudflare WAF режет IP.
#   5) claude.ai: 2xx/3xx = ок; 403 = датацентр-IP в чёрном списке.
#
# Двухточечная логика локализации поломки:
#   VPS=плохо + ПУТЬ=плохо  → IP переметнут (внешнее) → runbook «новый VPS»
#   VPS=хорошо + ПУТЬ=плохо → УТЕЧКА в правилах (mihomo/mangle) → скан флоу ниже
#   обе хорошо             → чисто
#
# Переменные (публичный репо — подставьте свои):
#   EGRESS_VPS   — ssh-алиас egress-VPS (напр. scw)
#   MIHOMO_API   — external-controller mihomo, доступный с хоста запуска
#   MIHOMO_SECRET — секрет external-controller
#   EXPECT_CHAIN — подстрока ожидаемой цепочки google-флоу в mihomo (напр. SCW)
set -u
EGRESS_VPS="${EGRESS_VPS:-ВЫШ_SSH_АЛИАС_VPS}"
MIHOMO_API="${MIHOMO_API:-http://12.0.0.5:9090}"
MIHOMO_SECRET="${MIHOMO_SECRET:-ЗАМЕНИТЕ_СЕКРЕТ}"
EXPECT_CHAIN="${EXPECT_CHAIN:-SCW}"
UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/152 Safari/537.36"
AL="Accept-Language: en-US,en;q=0.9"

battery() {  # $1 = префикс вывода, curl-аргументы для проксирования после --
  local P="$1"; shift
  local loc api gem gem_r cgpt cl
  loc=$(curl -sL --max-time 20 -A "$UA" -H "$AL" "$@" "https://accounts.google.com/ServiceLogin" | grep -o 'loc=[A-Z][A-Z]' | head -1 | cut -d= -f2)
  api=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' "$@" 'https://generativelanguage.googleapis.com/v1beta/models?key=AIzaSyA4Q9TestDummyKey123')
  gem=$(curl -s --max-time 12 -o /dev/null -w '%{http_code} %{redirect_url}' "$@" -A "$UA" https://gemini.google.com)
  gem_r=$(echo "$gem" | awk '{print $2}'); gem=$(echo "$gem" | awk '{print $1}')
  cgpt=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' "$@" -A "$UA" https://chatgpt.com)
  cl=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' "$@" -A "$UA" https://claude.ai)
  echo "$P:"
  if [ "$loc" = "RU" ]; then echo "  1) loc=RU                🔴 веб-Gemini (1060) будет блокирован"
  else echo "  1) loc=${loc:-?}            🟢 веб-Gemini должен работать"; fi
  if [ "$api" = "403" ]; then echo "  2) Gemini API: 403        🔴 геоблок API"
  else echo "  2) Gemini API: $api          🟢 API разрешён (400=ок)"; fi
  if echo "$gem_r" | grep -q '/sorry/'; then echo "  3) gemini web → /sorry/    🔴 капча/антибот IP"
  else echo "  3) gemini web: $gem            🟢 без капчи"; fi
  if [ "$cgpt" = "403" ]; then echo "  4) chatgpt.com: 403        🔴 Cloudflare WAF"
  else echo "  4) chatgpt.com: $cgpt          🟢"; fi
  if [ "$cl" = "403" ]; then echo "  5) claude.ai: 403          🔴 датацентр-бан"
  else echo "  5) claude.ai: $cl            🟢 (200=прямой доступ без челленджа)"; fi
}

echo "═══ Точка 1: egress-VPS ($EGRESS_VPS) напрямую ═══"
ssh -o ConnectTimeout=10 -o BatchMode=yes "$EGRESS_VPS" "bash -s" -- <<'REMOTE'
UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/152 Safari/537.36"
AL="Accept-Language: en-US,en;q=0.9"
loc=$(curl -sL --max-time 20 -A "$UA" -H "$AL" "https://accounts.google.com/ServiceLogin" | grep -o 'loc=[A-Z][A-Z]' | head -1 | cut -d= -f2)
api=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' 'https://generativelanguage.googleapis.com/v1beta/models?key=AIzaSyA4Q9TestDummyKey123')
g=$(curl -s --max-time 12 -o /dev/null -w '%{http_code} %{redirect_url}' -A "$UA" https://gemini.google.com)
cg=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' -A "$UA" https://chatgpt.com)
cl=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' -A "$UA" https://claude.ai)
echo "  loc=$loc api=$api gemini=$(echo $g|cut -d' ' -f1) sorry=$(echo $g|grep -c sorry) chatgpt=$cg claude=$cl"
REMOTE
[ $? -ne 0 ] && echo "  (SSH до VPS недоступен — точка пропущена)"

echo "═══ Точка 2: полный путь (роутер + mihomo + туннель) ═══"
battery "  с этого хоста"

echo "═══ Скан утечек google-флоу в mihomo (ожидаемая цепочка: $EXPECT_CHAIN) ═══"
curl -s --max-time 10 -H "Authorization: Bearer $MIHOMO_SECRET" "$MIHOMO_API/connections" \
| python3 -c '
import sys, json, ipaddress
G = ["8.8.4.0/24","8.8.8.0/24","64.233.160.0/19","66.102.0.0/20","66.249.64.0/19",
     "72.14.192.0/18","74.125.0.0/16","108.177.0.0/16","142.250.0.0/15","172.217.0.0/16",
     "172.253.0.0/16","173.194.0.0/16","192.178.0.0/15","193.186.4.0/24","209.85.128.0/17",
     "216.58.192.0/19","216.239.32.0/19"]
nets = [ipaddress.ip_network(n) for n in G]
EXPECT = sys.argv[1]
try: d = json.load(sys.stdin)
except Exception: print("  (mihomo API недоступен — скан пропущен)"); raise SystemExit
leaks = 0
for c in d.get("connections") or []:
    m = c.get("metadata", {}); dip = m.get("destinationIP") or ""; host = m.get("host") or ""
    chains = ">".join(c.get("chains") or [])
    try: a = ipaddress.ip_address(dip)
    except ValueError: continue
    if not any(a in n for n in nets): continue
    if "REJECT" in chains or "gstatic.com" in host: continue
    if EXPECT and EXPECT not in chains:
        leaks += 1
        dport = m.get("destinationPort")
        print("  УТЕЧКА: %s:%s rule=%s/%s chains=%s" % (dip, dport, c.get("rule"), c.get("rulePayload"), chains))
if not leaks: print("  утечек нет: все google-флоу через выделенную цепочку")
' "$EXPECT_CHAIN"
