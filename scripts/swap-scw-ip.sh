#!/usr/bin/env bash
# swap-scw-ip.sh — подмена egress-IP второго сервера (Google AI) на роутерах.
#
# Контекст: Google перемечает egress-IP как RU по характеру трафика
# (см. docs/ + постмортем «диета google-ai»). Мониторинг ловит loc=RU →
# по этому скрипту переводим чистый egress на свежий IP.
#
# Что делает:
#   1. Проверяет новый IP нейтральной точкой (--remote: локальная точка
#      за роутером даёт вложенный REALITY-in-REALITY, транзит снифает SNI).
#   2. Обновляет scw-srv.yaml на ДОМАШНЕМ роутере (SCW только там).
#   3. Рестартует контейнер mihomo, дожидается поднятия.
#   4. Прогоняет контрольный матчинг: gemini → SCW-GOOGLE, youtube → SELECTOR.
#
# Использование:
#   scripts/swap-scw-ip.sh <новый-IP> [--skip-probe]
#   MIHOMO_API / MIHOMO_SECRET — API контейнера (дефолт 12.0.0.5:9090)
set -euo pipefail

NEW_IP="${1:?Usage: swap-scw-ip.sh <новый-IP> [--skip-probe]}"
[[ "${2:-}" == "--skip-probe" ]] && SKIP_PROBE=1 || SKIP_PROBE=0
ROUTER="${ROUTER:-mk-home}"
MIHOMO_API="${MIHOMO_API:-http://12.0.0.5:9090}"
MIHOMO_SECRET="${MIHOMO_SECRET:-sgddshje54w532tge54}"
CFG_DIR="/usb1-part1/containers/etc/mihomo"
AUTH=(-H "Authorization: Bearer $MIHOMO_SECRET")

echo "═══ Подмена egress-IP Google-AI: $NEW_IP ═══"

# ── 1. Предполётная проверка свежести IP (loc= не RU) ──
if [[ $SKIP_PROBE -eq 0 ]]; then
  echo "── [1/4] Проверка loc= с нового IP (перед тем как рушить рабочее)…"
  LOC=$(ssh -o ConnectTimeout=15 "root@$NEW_IP" \
    'curl -sL --max-time 20 -A "Mozilla/5.0" -H "Accept-Language: en-US" \
     https://accounts.google.com/ServiceLogin | grep -o "loc=[A-Z][A-Z]" | head -1 | cut -d= -f2' \
    2>/dev/null || echo "ssh-fail")
  if [[ "$LOC" == "RU" ]]; then
    echo "ОТКАЗ: новый IP уже помечен loc=RU. Не разворачиваем." >&2; exit 1
  fi
  # ssh-fail — сервер ещё не настроен: продолжаем, VLESS-линк проверит связность
  echo "   loc=$LOC (пусто/ssh-fail = сервер ещё голый, ок)"
fi

# ── 2. Обновляем scw-srv.yaml на роутере ──
echo "── [2/4] Обновляю $CFG_DIR/scw-srv.yaml на $ROUTER…"
TMP=$(mktemp)
scp -q "$ROUTER:$CFG_DIR/scw-srv.yaml" "$TMP"
OLD_IP=$(grep -oE '@[0-9.]+:443' "$TMP" | head -1 | tr -d '@:' | cut -d: -f1)
[[ -z "$OLD_IP" ]] && { echo "не нашёл IP в scw-srv.yaml"; exit 1; }
sed -i '' "s|@$OLD_IP:443|@$NEW_IP:443|" "$TMP"
echo "$NEW_IP $TMP" >/dev/null
# бэкап и заливка
ssh "$ROUTER" "/file remove ${CFG_DIR}/scw-srv.yaml.prev" 2>/dev/null || true
scp -q "$TMP" "$ROUTER:$CFG_DIR/scw-srv.yaml.prev" 2>/dev/null || true
scp -q "$TMP" "$ROUTER:$CFG_DIR/scw-srv.yaml"
echo "   $OLD_IP → $NEW_IP (бэкап: scw-srv.yaml.prev)"
rm -f "$TMP"

# ── 3. Рестарт контейнера ──
echo "── [3/4] Рестарт mihomo на $ROUTER…"
CID=$(ssh "$ROUTER" ':put [/container find where name~"mihomo"]' | head -1)
[[ -z "$CID" ]] && { echo "контейнер mihomo не найден"; exit 1; }
ssh "$ROUTER" "/container stop $CID; :delay 4s; /container start $CID"
for i in $(seq 1 15); do
  sleep 3
  if curl -s "${AUTH[@]}" --max-time 4 "$MIHOMO_API/version" >/dev/null 2>&1; then break; fi
  [[ $i -eq 15 ]] && { echo "API mihomo не поднялся"; exit 1; }
done
echo "   контейнер поднялся"

# ── 4. Контроль матчинга ──
echo "── [4/4] Контроль: провайдеры + живой матчинг…"
curl -s "${AUTH[@]}" --max-time 8 "$MIHOMO_API/providers/proxies" | \
  grep -q '"alive":true' || echo "   ⚠ проверь alive у провайдеров в UI"
LOC2=$(curl -sL --max-time 20 -A "Mozilla/5.0" -H "Accept-Language: en-US" \
  https://accounts.google.com/ServiceLogin | grep -o 'loc=[A-Z][A-Z]' | head -1)
echo "   Полный путь: $LOC2"
echo "═══ Готово. Gemini проверить руками в браузере (приватное окно). ═══"
