# ping-world.rsc — сводный пинг-скан мира с роутера (БЕЗ VPN).
#
# Почему с роутера честно: mangle-метка to-vless вешается только на
# prerouting + in-interface=bridge (трафик LAN). Собственный трафик
# роутера идёт через ISP напрямую — это и есть «ваша точка без VPN».
#
# Установка: scp на роутер → /import file=ping-world.rsc
# Запуск:    /system script run ping-world
:local targets {
  "77.88.8.8=Яндекс RU";"1.1.1.1=Cloudflare-anycast";
  "8.8.8.8=Google-anycast";"9.9.9.9=Quad9-FRA";"4.2.2.2=Level3";
  "149.154.167.51=Telegram-DC2";"213.133.116.44=Hetzner-DE";
  "192.41.192.145=Tokyo-JPNIC"
}
:log info "ping-world: старт"
:foreach t in=$targets do={
  :local ip [:pick $t 0 [:find $t "="]]
  :local name [:pick $t ([:find $t "="] + 1) [:len $t]]
  :do {
    :local r [/ping address=$ip count=4 as-value]
    :local loss 0
    :local sum 0
    :local cnt 0
    :foreach p in=$r do={
      :if ([:find ($p->"status") "timeout"] >= 0) do={ :set loss ($loss + 1) } else={
        :set sum ($sum + ($p->"time"))
        :set cnt ($cnt + 1)
      }
    }
    :local avg 0
    :if ($cnt > 0) do={ :set avg ($sum / $cnt) }
    :log info ("ping-world: " . $name . " (" . $ip . ") loss=" . $loss . "/4 avg=" . $avg . "ms")
  } on-error={ :log info ("ping-world: " . $name . " (" . $ip . ") ошибка пинга") }
}
:log info "ping-world: готово (см. /log print where message~\"ping-world\")"
