#!/bin/bash
#
# Проверка сервера АнтиЗапрета: насколько он совпадает с форком и с оригиналом автора.
# Только читает, ничего не меняет и не перезапускает.
#
# Запуск на сервере от root:
#   curl -fsSL https://raw.githubusercontent.com/iskin-hybe/AntiZapret-VPN-iskin/main/tools/check-server.sh | bash
# Другая ветка форка для сравнения: ... | bash -s <ветка>
#
# В выводе скрыты IP сервера и ключи из /root/antizapret/setup, но перед публикацией
# всё равно просмотрите его глазами.
#
export LC_ALL=C.UTF-8
shopt -s nullglob

FORK_BRANCH="${1:-main}"
FORK=https://raw.githubusercontent.com/iskin-hybe/AntiZapret-VPN-iskin/$FORK_BRANCH
UPSTREAM=https://raw.githubusercontent.com/GubernievS/AntiZapret-VPN/main   # только для сравнения

[[ "$EUID" -eq 0 ]] || { echo 'Запустите от root'; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

SERVER_IP="$(ip route get 1.2.3.4 2>/dev/null | grep -oP 'src \K\S+')"
SERVER_IP6="$(ip -6 addr show scope global 2>/dev/null | grep -oP 'inet6 \K[^/]+' | head -n 1)"

# Скрываем адреса сервера в выводе
mask() {
	if [[ -n "$SERVER_IP" ]]; then
		sed -e "s/${SERVER_IP//./\\.}/<IP_СЕРВЕРА>/g"
	else
		cat
	fi | if [[ -n "$SERVER_IP6" ]]; then sed -e "s/$SERVER_IP6/<IPv6_СЕРВЕРА>/g"; else cat; fi
}

section() { echo; echo "=== $* ==="; }

{
section 'Система'
echo "Дата:      $(date --iso-8601=seconds)"
echo "ОС:        $(lsb_release -ds 2>/dev/null)"
echo "Ядро:      $(uname -r)"
echo "Аптайм:    $(uptime -p) (загрузка: $(cut -d' ' -f1-3 /proc/loadavg))"
free -m | awk 'NR==2{printf "Память:    %s МБ из %s МБ занято, доступно %s МБ\n", $3, $2, $7} NR==3{printf "Swap:      %s МБ из %s МБ\n", $3, $2}'
df -h / | awk 'NR==2{printf "Диск /:    %s из %s занято (%s), свободно %s\n", $3, $2, $5, $4}'
[[ -f /var/run/reboot-required ]] && echo 'Нужна перезагрузка: ДА ('"$(tr '\n' ' ' < /var/run/reboot-required.pkgs 2>/dev/null)"')' || echo 'Нужна перезагрузка: нет'
echo "Обновлений пакетов: $(apt list --upgradable 2>/dev/null | grep -c upgradable)"

section 'Версии'
echo "kresd:     $(kresd --version 2>/dev/null | head -n 1)"
for bin in /usr/local/sbin/openvpn /usr/sbin/openvpn; do
	[[ -x "$bin" ]] && echo "openvpn:   $bin — $($bin --version 2>/dev/null | head -n 1 | cut -d' ' -f1-2)"
done
[[ -d /usr/local/src/openvpn ]] && echo 'Патч OpenVPN: установлен (/usr/local/src/openvpn)' || echo 'Патч OpenVPN: не установлен'
grep -q '^ovpn ' /proc/modules && echo 'Модуль ovpn (DCO): загружен' || echo 'Модуль ovpn (DCO): не загружен'
echo "wg:        $(wg --version 2>/dev/null)"
command -v awg >/dev/null && echo "awg:       $(awg --version 2>/dev/null)"
echo "python3:   $(python3 --version 2>&1)"
echo "Работает OpenVPN из: $(for p in $(pgrep -x openvpn); do readlink -f /proc/$p/exe; done | sort -u | tr '\n' ' ')"

section 'Службы'
for unit in antizapret antizapret-update.timer kresd@1 kresd@2 kresd@3 \
	openvpn-server@antizapret-udp openvpn-server@antizapret-tcp openvpn-server@vpn-udp openvpn-server@vpn-tcp \
	wg-quick@antizapret wg-quick@vpn wg-quick@warp-antizapret wg-quick@warp-vpn adminpanelaz; do
	systemctl cat "$unit" &>/dev/null || continue
	printf '%-32s %-9s %s\n' "$unit" "$(systemctl is-active "$unit" 2>/dev/null)" "$(systemctl is-enabled "$unit" 2>/dev/null)"
done
echo "Интерфейсы WireGuard/AmneziaWG: $( (wg show interfaces; awg show interfaces) 2>/dev/null | tr '\n' ' ')"
echo "Упавшие службы: $(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')"

section 'Ночное обновление'
systemctl list-timers antizapret-update.timer --no-pager 2>/dev/null | head -n 2
systemctl show antizapret-update -p Result -p ExecMainStatus -p ExecMainExitTimestamp 2>/dev/null
echo "ExecStart: $(grep -h '^ExecStart' /etc/systemd/system/antizapret-update.service)"
echo '--- последний запуск (хвост журнала):'
journalctl -u antizapret-update --no-pager -o cat -n 400 2>/dev/null | grep -E 'Error|error|Execution time|Update AntiZapret|Parse AntiZapret|Restarting|cache cleared|^[0-9]+ - ' | tail -n 25

section 'Настройки (/root/antizapret/setup, ключи скрыты)'
if [[ -f /root/antizapret/setup ]]; then
	sed -E 's/^([A-Z_]*(KEY|ADDRESS|ENDPOINT|TOKEN|PASSWORD)[A-Z_]*)=.+/\1=<скрыто>/' /root/antizapret/setup
else
	echo 'Файл не найден'
fi

section 'Файлы: совпадение с форком и с автором'
echo "Форк: ветка $FORK_BRANCH. «форк» — как в форке, «автор» — как у автора, «свой» — отличается от обоих."
FILES='
setup/root/antizapret/update.sh
setup/root/antizapret/parse.sh
setup/root/antizapret/doall.sh
setup/root/antizapret/up.sh
setup/root/antizapret/down.sh
setup/root/antizapret/watchdog.sh
setup/root/antizapret/proxy.py
setup/root/antizapret/client.sh
setup/root/antizapret/patch-openvpn.sh
setup/root/antizapret/openvpn-dco.sh
setup/etc/knot-resolver/kresd.conf
setup/etc/knot-resolver/dns.lua
setup/etc/knot-resolver/renumber.lua
setup/etc/knot-resolver/renumber2.lua
setup/etc/knot-resolver/renumber3.lua
setup/usr/lib/knot-resolver/kres_modules/fallback.lua
setup/etc/systemd/system/antizapret.service
setup/etc/systemd/system/antizapret-update.service
setup/etc/systemd/system/antizapret-update.timer
setup/etc/systemd/system/kresd@.service.d/override.conf
setup/etc/systemd/system/openvpn-server@.service.d/override.conf
setup/etc/systemd/system/wg-quick@.service.d/override.conf
setup/etc/sysctl.d/99-antizapret.conf
setup/etc/openvpn/server/antizapret-udp.conf
setup/etc/openvpn/server/antizapret-tcp.conf
setup/etc/openvpn/server/vpn-udp.conf
setup/etc/openvpn/server/vpn-tcp.conf
setup/etc/openvpn/server/scripts/client-connect.sh
setup/etc/openvpn/server/scripts/client-disconnect.sh
setup/etc/wireguard/templates/antizapret.conf
setup/etc/wireguard/templates/vpn.conf
setup/root/antizapret/download/include-hosts.txt
setup/root/antizapret/download/include-warp-hosts.txt
setup/root/antizapret/download/include-adblock-hosts.txt
setup/root/antizapret/download/exclude-adblock-hosts.txt
setup/root/antizapret/download/deny-rpz.txt
setup/root/antizapret/download/deny2-rpz.txt
setup/root/antizapret/download/deny3-rpz.txt
setup/root/antizapret/download/google-ips.txt
setup/root/antizapret/download/telegram-ips.txt
'
for f in $FILES; do
	local_path="/${f#setup/}"
	name="${f#setup/}"
	curl -fsSL --max-time 30 "$FORK/$f" -o "$TMP/fork" 2>/dev/null || rm -f "$TMP/fork"
	curl -fsSL --max-time 30 "$UPSTREAM/$f" -o "$TMP/up" 2>/dev/null || rm -f "$TMP/up"
	rm -f "$TMP/local"
	[[ -f "$local_path" ]] && cp "$local_path" "$TMP/local"
	# Шифры в конфигах OpenVPN переписывает openvpn-dco.sh при включении DCO — это не ручная правка
	if [[ "$f" == setup/etc/openvpn/server/*.conf ]]; then
		for c in "$TMP/local" "$TMP/fork" "$TMP/up"; do
			[[ -f "$c" ]] && sed -i '/^data-ciphers\|^disable-dco/d' "$c"
		done
	fi
	if [[ ! -f "$local_path" ]]; then
		state='нет на сервере'
	elif [[ -f "$TMP/fork" ]] && cmp -s "$TMP/local" "$TMP/fork"; then
		state='форк'
		[[ -f "$TMP/up" ]] && cmp -s "$TMP/local" "$TMP/up" && state='форк = автор'
	elif [[ -f "$TMP/up" ]] && cmp -s "$TMP/local" "$TMP/up"; then
		state='автор'
	else
		state='свой'
	fi
	extra=
	[[ ! -f "$TMP/fork" ]] && extra+=' (в форке нет)'
	[[ ! -f "$TMP/up" ]] && extra+=' (у автора нет)'
	[[ -f "$local_path" ]] && extra+="  изм. $(date -r "$local_path" '+%F %R')"
	printf '%-58s %-14s%s\n' "$name" "$state" "$extra"
	# Для скриптов и конфигов с отличием от форка показываем короткий diff
	if [[ "$state" == 'свой' && -f "$TMP/fork" && "$f" != *download/* ]]; then
		diff -u "$TMP/fork" "$TMP/local" | sed -n '3,$p' | grep -E '^[-+]' | head -n 12 | sed 's/^/      /'
	fi
done

section 'Пользовательские файлы (только число строк без комментариев)'
for f in /root/antizapret/config/*.txt /root/antizapret/custom-*.sh /etc/knot-resolver/custom*.lua; do
	[[ -f "$f" ]] || continue
	n="$(grep -cvE '^\s*(#|--|;|$)' "$f")"
	[[ "$f" == *.sh ]] && n="$(grep -cvE '^\s*(#|$)' "$f")"
	[[ "$n" -gt 0 ]] && printf '%-50s %s\n' "$f" "$n"
done

section 'Списки и результаты'
grep -E '^(SCRIPTS|LISTS)_REPO=' /root/antizapret/update.sh
for f in /root/antizapret/download/*; do
	printf '%-50s %10s байт  %s\n' "$f" "$(stat -c %s "$f")" "$(date -r "$f" '+%F %R')"
done
for f in /root/antizapret/result/*.txt; do
	printf '%-50s %s строк\n' "$f" "$(wc -l < "$f")"
done
for f in /etc/knot-resolver/*.rpz; do
	printf '%-50s %8s  %s\n' "$f" "$(du -h "$f" | cut -f1)" "$(date -r "$f" '+%F %R')"
done
echo "Память kresd@1: $(ps -o rss= -p "$(systemctl show -p MainPID --value kresd@1)" 2>/dev/null | awk '{printf "%d МБ", $1/1024}')"

section 'Открытые порты (слушают не только localhost)'
ss -H -tulpn 2>/dev/null | awk '$5 !~ /^(127\.|\[::1\]|\[::ffff:127)/' | awk '{printf "%-4s %-28s %s\n", $1, $5, $7}' | sort -u

section 'Защита'
for set in antizapret-block antizapret-allow antizapret-deny antizapret-torrent; do
	ipset list -t "$set" &>/dev/null && printf '%-22s %s записей\n' "$set" "$(ipset list "$set" | grep -cE '^[0-9a-f]+[.:]')"
done
echo "Правила iptables для порта панели 8080: $(iptables -S 2>/dev/null | grep -c -- '--dport 8080')"

section 'AdminPanelAZ'
if [[ -d /opt/AdminPanelAZ ]]; then
	git -C /opt/AdminPanelAZ log -1 --format='Коммит %h от %cs: %s' 2>/dev/null
	grep -hE '^(LOCAL_ANTIZAPRET_ENABLED|APP_PORT|PORT)=' /opt/AdminPanelAZ/backend/.env 2>/dev/null
else
	echo 'Не установлена'
fi
} 2>&1 | mask

echo
echo 'Готово. Скопируйте весь вывод.'
