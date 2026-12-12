# Решение проблем

## Контейнер не стартует

```routeros
/container print
/log print where topics~"container"
```

Если `exited with status 1`:
- Проверьте что `geoip-config.yaml` на месте: `/file print where name~"geoip"`
- Проверьте что `my-srv.yaml` содержит валидную ссылку
- Попробуйте дефолт: `/container envs set [find key="CONFIG"] value=default_config.yaml`

## Туннель не подключается

1. Проверьте доступность VPN-сервера:
```routeros
/tool fetch url="https://ВАШ_СЕРВЕР:ПОРТ/" output=user
```

2. Проверьте на VPN-сервере:
```bash
tail -20 /var/log/x-ui/error.log
```

3. Частые причины:
   - SNI не совпадает (сервер и клиент должны использовать одинаковый SNI)
   - UUID не совпадает
   - Порт закрыт файрволом

## RU-сайты идут через VPN (медленно)

Проверьте что GeoIP базы загрузились:
```bash
curl http://12.0.0.5:9090/providers/rules -H "Authorization: Bearer ВАШ_СЕКРЕТ"
```

Если ruleCount = 0:
- Подождите 1-2 минуты (первая загрузка)
- Проверьте доступность GitHub из контейнера

## Иностранные ресурсы не работают

1. Убедитесь что туннель работает (см. выше)
2. Проверьте не попал ли сайт в RU-GeoIP:
```bash
dig +short иностранный-ресурс.com
# если IP начинается с известных RU-диапазонов — GeoIP ошибся
```

## Интернет совсем не работает

**Откатитесь:**
```routeros
/ip firewall mangle enable 0,1,2
/ip firewall mangle disable [find comment="ALL LAN via mihomo"]
/container envs set [find key="CONFIG"] value=default_config.yaml
/container stop 0; delay 15s; /container start 0
```

## Гео-базы не обновляются

Проверьте что контейнер может достучаться до GitHub:
```routeros
/tool fetch url="https://raw.githubusercontent.com/" output=user
```

Если GitHub недоступен — гео-базы будут использовать кэш.

## Высокое потребление RAM

Контейнер mihomo + GeoIP базы ~50-80 МБ. На роутерах с 256 МБ может не хватить.
Решение: используйте `configs/geoip-lite.yaml` — он написан для 256 МБ роутеров
(без GeoIP-базы, GeoSite и DNS; RU-трафик уходит в kernel-bypass списком RU_GEO).
Файл `.dat` (geodata-формат) в `rule-providers` с `format: mrs` подставлять НЕЛЬЗЯ —
провайдер упадёт.

## Контейнер падает / зависает (OOM), интернет пропадает

Симптом: контейнер `exited with signal 9` в логах, LAN без DNS/VPN,
помогает ручной перезапуск. Причина: на роутерах с 256 МБ RAM контейнер
mihomo растёт (GeoIP-базы + соединения) до предела и убивается ядром,
а с `restart-policy=no` сам не поднимается.

```routeros
/container set 0 restart-policy=on-failure restart-max-count=10 \
    restart-interval=10s memory-max=150MiB
/container envs add list=MIHOMO key=GOGC value=40        # агрессивный GC Go → меньше RSS
/container envs add list=MIHOMO key=GOMEMLIMIT value=120MiB  # мягкий стоп у лимита вместо OOM
/container stop 0; delay 5s; /container start 0
```

`memory-max` защищает роутер (контейнер умрёт раньше, чем RouterOS),
`on-failure` поднимет его через 10 секунд автоматически.
Для 512 МБ роутеров ставьте `memory-max=200MiB`.

Лог рестартов: `/log print where topics~"container"`.

## Контейнер не ходит в интернет (TCP виснет на хендшейке)

Две грабли, найденные на hAP ax³ (RouterOS 7.25beta3):

1. **defconf fasttrack ломает TCP контейнера.** Правило `fasttrack-connection`
   уводит поток в kernel fastpath, который не умеет veth: SYN уходит, SYN-ACK
   возвращается (conntrack показывает флаг `F`), но соединение виснет навсегда.
   UDP (DNS) при этом работает — маскирует проблему. Фикс — accept для контейнера
   ДО fasttrack и **ОБА направления** (обратные пакеты идут с in=pppoe!):
```routeros
/ip firewall filter add chain=forward action=accept in-interface=MIHOMO comment="container egress (no fasttrack)"
/ip firewall filter add chain=forward action=accept out-interface=MIHOMO comment="container return (no fasttrack)"
# оба — ПЕРЕД правилом defconf: fasttrack
```
2. **PPPoE без MSS-clamping:** большой TLS ClientHello (Reality+uTLS ~1500B)
   не влезает в MTU 1492. Симптом: мелкие пакеты ходят, TLS виснет; с DHCP-WAN
   (MTU 1500) проблемы нет. Фикс:
```routeros
/ip firewall mangle add chain=forward protocol=tcp tcp-flags=syn action=change-mss new-mss=clamp-to-pmtu
/ip firewall mangle add chain=output  protocol=tcp tcp-flags=syn action=change-mss new-mss=clamp-to-pmtu
```

Также на 7.25beta3: параметр контейнера называется `mountlist=` (не `mounts=`),
а номер правила в print — это ID: порядок ЧТЕНИЯ вывода = порядок обработки.

## Грабля: dst-address-list="!list1,list2" ломает фильтр

`!` перед списком в сочетании с перечислением через запятую НЕ означает
"в list2 И НЕ в list1". На практике (ROS 7.x) такое правило в mark-connection
помечало ВСЕ соединения, включая публичные адреса — иностранный трафик уходил
мимо VPN с локальным IP (Telegram/YouTube умирают, RU работает).

**Правильно:** явный список целевых сетей (REMOTE_NETS) без отрицаний:
```routeros
/ip firewall address-list add list=REMOTE_NETS address=192.168.0.0/24
/ip firewall address-list add list=REMOTE_NETS address=192.168.150.0/24
# ...
/ip firewall mangle add chain=prerouting action=mark-connection \
    new-connection-mark=to-remote-lan passthrough=yes \
    connection-state=new dst-address-list=REMOTE_NETS in-interface=bridge
/ip firewall mangle add chain=prerouting action=accept \
    connection-mark=to-remote-lan
# оба — ПЕРЕД правилом ALL LAN via mihomo
```

**Обязательный тест для любых routing-правил (две стороны):**
1. Целевой dst ПОЛУЧАЕТ метку: `nc -z 192.168.0.98 445` → connection-mark в conntrack
2. Публичный dst НЕ получает: `nc -z 8.8.8.8 443` → connection-mark ПУСТОЙ

Также: accept connection-mark помечается флагом `I` (invalid) пока ни одного
помеченного соединения не существует — пропадает сам после первого матча.

## Известные грабли

1. **TUN stack: mips** — контейнер крашится. Используйте `mixed`
2. **Mount dst не /etc/mihomo** — mihomo не найдёт конфиг
3. **Нет искл. локалки в mangle** — потеряете SSH к роутеру
4. **Контейнер :latest** — автообновление может сломать. Пиньте тег
5. **Xray-core обновлён** — Reality-auth ломается. Пиньте версию
6. **`smux=true` в VLESS-ссылке** — НЕ используйте с `flow=xtls-rprx-vision`:
   head-of-line blocking («все сайты медленно»), ломает UDP (звонки Telegram
   висят на «установка защищенного соединения»), портит TLS-профиль Vision.
7. **QUIC REJECT выше GEOIP,RU** — заблокирует и российский HTTP/3:
   браузер ждёт таймаута и откатывается на TCP → «всё медленно».
   Правильный порядок: REJECT — ПОСЛЕ `GEOSITE,category-ru`/`GEOIP,RU,DIRECT`,
   непосредственно перед `MATCH` (так в конфигах репозитория). Тогда до REJECT
   долетает только иностранный QUIC.

## Медленный интернет / CPU 100%

Симптом: speedtest даёт 50-100 Мбит из гигабита, на роутере CPU 99%.

Причина: весь трафик идёт через контейнер (userspace: TUN + шифрование).
Потолок 2-ядерных ARM ≈ 100-150 Мбит. Плюс QUIC-в-TCP вызывает шторм
ретрансмиссий: один iPhone с iCloud-синхронизацией сжигал оба ядра (98%/85%)
на 5 Мбит трафика.

**Решение: российский трафик мимо контейнера (RU-байпас).**
RU-запросы форвардятся ядром роутера на линейной скорости, контейнер
остаётся только для иностранного:

```routeros
# 1. Сгенерируйте список RU CIDR из RIPE delegated (см. scripts/ru-geo.py)
#    → ru_geo.rsc с 11460 записями list=RU_GEO
# 2. Импортируйте: /import file=ru_geo.rsc
# 3. Правило ПЕРЕД "ALL LAN via mihomo":
/ip firewall mangle add chain=prerouting action=accept \
    dst-address-list=RU_GEO in-interface=bridge \
    comment="RU GeoIP bypass container"
# и поднять ПЕРЕД "ALL LAN":
/ip firewall mangle move [find comment="RU GeoIP bypass container"] [find comment="ALL LAN via mihomo"]
```

Результат на MikroTik E50UG: RU-трафик 378+ Мбит/с (было 60),
CPU 13%/9% (было 98%/85%), иностранное по-прежнему через VPN
(проверка анти-утечки: `curl ifconfig.me` должен показать IP VPN-сервера).

⚠️ После RU-байпаса правило QUIC REJECT в конфиге mihomo становится
безопасным (см. граблю 7) — и обязательным: иначе фоновый QUIC (iCloud,
Google Drive) в туннеле снова сожжёт CPU.

⚠️ Небольшой процент RU-хостов из блок-листов (заблокированные ресурсы
с RU-хостингом) после байпаса пойдут напрямую. Если заблокированный
RU-сайт перестал открываться — проверьте, не его ли это.

## Диагностика «всё медленно»

```bash
# 1. Физический RTT до VPN-сервера (с роутера, минуя туннель) — норма 50-100ms для EU
/ping IP_ВАШЕГО_VPS count=6

# 2. Задержка по мнению mihomo (весь прокси-трейл)
curl http://12.0.0.5:9090/group/SELECTOR/delay?url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=5000 -H "Authorization: Bearer СЕКРЕТ"
# норма: физический RTT + 10-30ms

# 3. Путь до контейнера (должно быть < 5ms)
curl http://12.0.0.5:9090/version -H "Authorization: Bearer СЕКРЕТ" -w "%{time_total}\n" -o /dev/null
```

Если (1) и (2) в норме, а сайты медленно — проверьте пункты 6 и 7 выше.

## Google-сервисы: «не поддерживается в вашем регионе» (Gemini 1060)

Google ведёт СОБСТВЕННУЮ гео-базу по наблюдаемому использованию подсетей.
Хостинговые IP массово используемые русскоязычным VPN-трафиком (OVH,
Cloudflare WARP) помечаются как RU — и подписанный Gemini отвечает
«isn't available in your region (1060)» даже из «французского» IP.
Реестровые базы (ipinfo, MaxMind) при этом честно показывают FR —
не путайте: для Google решает ТОЛЬКО его собственная метка.

**Как проверить метку IP (главный зонд):**
```bash
# loc= в футере страницы входа Google (без куки, curl прямо с VPS):
curl -sL -A "Mozilla/5.0" -H "Accept-Language: en-US,en;q=0.9" \
  https://accounts.google.com/ServiceLogin | grep -o "loc=[A-Z][A-Z]"
# loc=RU → подписанный веб-Gemini будет блокирован; всё остальное — ок
```

⚠️ Внешние «AI-VPN-checker» утилиты этого НЕ ловят: наш замер на
помеченном OVH давал Gemini API 400 (=allowed) и gemini web 200 без
капчи — экспресс-сканер дал бы «зелёный» IP, который на самом деле
глушит подписанный Gemini. Полная батарея проб (loc=, API, /sorry/,
chatgpt, claude + скан утечек) — `scripts/check-google-egress.sh`.

**Лечение:** второй egress-сервер с чистой меткой только для Google-диапазонов
(схема — docs/architecture.md, шаблон — configs/geoip-config.yaml, проверка
кандидата — `scripts/test-vless-link.sh --remote НЕЙТРАЛЬНЫЙ_ХОСТ 'vless://...'`).
Перед включением ВСЕГДА проверяйте метку — свежий IP не гарантия.

## Грабля: правила mihomo не видят прокси из proxy-providers

Правило `- GEOIP,google,SCW-Vless` (прокси из провайдера напрямую) даёт
`proxy [SCW-Vless] not found` при старте. Прокси из `proxy-providers`
становится видимым для правил ТОЛЬКО если провайдер упомянут в какой-то
`proxy-groups`. Правильно: завести группу (`SCW-GOOGLE: use: [SCW]`) и
ссылаться в правилах на группу.

## Грабля: блок-листы РКН перехватывают гугл-IP

`RULE-SET ru-blocked` (анти-цензурные списки) содержит отдельные IP Google
(Google частично заблокирован в РФ). Правило «заблокированное в РФ → VPN»
стоит ВЫШЕ сервисных правил → гугл-потоки из списка уходят на общий egress,
а не на выделенный Google-egress. Одного «дырявого» потока хватает, чтобы
Google увидел сессию с RU-меткой. Лечение: явный список всех диапазонов
Google (`configs/rules/google-cidr.yaml`, генератор `scripts/gen-google-cidr.sh`)
правилами СРАЗУ после Telegram-CIDR и ДО госсайтов/ru-blocked.

## Грабля: транзитный xray с sniffing подменяет вложенный REALITY

Тест VLESS-Reality-ссылки «напрямую с клиента» может падать с
`REALITY authentication failed`, хотя ссылка рабочая, а сервер-кандидат
вообще не видит попыток подключения. Причина: если путь до кандидата
идёт через ПРОМЕЖУТОЧНЫЙ xray с `sniffing.destOverride` (наш основной
туннель!), транзит снифает SNI (например www.nvidia.com) внутри
ClientHello, подменяет адрес на домен и подключает вас к НАСТОЯЩЕМУ
сайту с этим SNI → клиент получает чужой сертификат.

Лечение: тестировать кандидатов с нейтральной точки
(`test-vless-link.sh --remote хост`) или по пути без снифающего транзита.
Прод не затронут: роутерный mihomo ходит на второй сервер напрямую.

## Грабля: /file set name= без полного пути переносит файл в корень

RouterOS: `/file set geoip-config.yaml name="geoip-config.yaml.bak"`
НЕ переименовывает в той же папке — переносит файл в КОРЕНЬ диска.
Контейнер теряет конфиг → exit 1 → fail-closed (иностранное умирает).
Правильно: всегда указывайте полные пути в обоих аргументах:
```
/file set "usb1-part1/containers/etc/mihomo/geoip-config.yaml" \
          name="usb1-part1/containers/etc/mihomo/geoip-config.yaml.bak"
```

## Грабля: scp не перезаписывает существующий .rsc на RouterOS

`scp file.rsc router:file.rsc` при существующем файле молча не обновляет
его (import скачает СТАРУЮ версию). Лечится новым именем файла
(`ru_geo_dec12.rsc`) или предварительным `/file remove`.

## Изменения конфига контейнера: валидируйте ДО деплоя

Каждое редактирование geoip-config.yaml рискует уронить контейнер =
погасить иностранное на всей LAN. Проверяйте локально тем же бинарём
и гео-базами до загрузки на роутер:
```bash
# скачайте mihomo той же версии, что в контейнере, скопируйте geoip.metadb
# с роутера, подставьте локальные пути в копию конфига:
mihomo -t -d ./data -f ./config-test.yaml   # «test is successful» = можно деплоить
```
