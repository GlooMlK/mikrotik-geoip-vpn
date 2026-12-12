#!/bin/bash
# Регенерация списка Google-диапазонов (google-cidr.yaml) из официальных источников Google:
#   goog.json  = ВСЕ диапазоны Google (включая Google Cloud/GCP)
#   cloud.json = только GCP
#   Google-собственные (фронтенды gemini/aistudio/apis) = goog.json MINUS cloud.json
#
# Зачем: правило «весь Google → отдельный egress» работает по ЯВНОМУ списку CIDR.
# Google изредка добавляет новые фронтенд-диапазоны — прогонять раз в 1-3 месяца
# и сверять с задеплоенным файлом (второй аргумент).
#
# Использование:
#   ./gen-google-cidr.sh [выходной-файл] [задеплоенный-yaml-для-diff]
set -euo pipefail
OUT="${1:-google-cidr.yaml}"
DEPLOYED="${2:-}"

curl -s --max-time 30 https://www.gstatic.com/ipranges/goog.json  -o /tmp/goog.json
curl -s --max-time 30 https://www.gstatic.com/ipranges/cloud.json -o /tmp/cloud.json

python3 - "$OUT" "$DEPLOYED" <<'PY'
import json, sys
out, deployed = sys.argv[1], sys.argv[2]

goog  = {p["ipv4Prefix"] for p in json.load(open("/tmp/goog.json")).get("prefixes", []) if "ipv4Prefix" in p}
cloud = {p["ipv4Prefix"] for p in json.load(open("/tmp/cloud.json")).get("prefixes", []) if "ipv4Prefix" in p}
ours = sorted(goog - cloud, key=lambda c: tuple(int(x) for x in c.split("/")[0].split(".")))

with open(out, "w") as f:
    f.write("payload:\n")
    for c in ours:
        f.write(f"  - {c}\n")
print(f"{out}: {len(ours)} Google-диапазонов (goog.json \\ cloud.json; GCP исключён)")

if deployed:
    have = set()
    for line in open(deployed):
        t = line.strip().lstrip("- ").strip()
        if t and not t.startswith("#"):
            have.add(t)
    new = [c for c in ours if c not in have]
    gone = [c for c in sorted(have) if c not in ours]
    print(f"\nНОВЫЕ у Google, нет в задеплоенном ({len(new)}):")
    for c in new: print("  +", c)
    print(f"Есть в задеплоенном, но Google их больше не публикует ({len(gone)}):")
    for c in gone: print("  -", c)
    if not new and not gone:
        print("Список актуален, изменений нет.")
PY

echo
echo "Деплой (полные пути! краткие имена переносят файлы в корень — грабля RouterOS):"
echo "  scp $OUT 'mk-home:usb1-part1/containers/etc/mihomo/google-cidr.yaml'"
echo "  затем /container stop 0; /container start 0   (и локальная валидация mihomo -t ДО)"
