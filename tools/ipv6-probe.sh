#!/bin/bash
#
# Шлёт ли телефон в профиле АЗ что-то по IPv6 (например, звонок WhatsApp).
# В профиле клиента должен быть IPv6-маршрут в AllowedIPs (например, 2000::/3): тогда IPv6 телефона
# уходит в туннель, но сервер его отбрасывает, и обычная запись трафика его не видит.
# Скрипт на время замера разрешает серверу принимать от этого клиента любой IPv6 (wg set ... ::/0),
# записывает заголовки пакетов и затем возвращает настройки WireGuard из конфига (wg syncconf).
# В сеть IPv6 не выпускается: на сервере IPv6 выключен, пакеты отбрасываются после записи.
#
# Запуск на сервере от root, звонок делать сразу после запуска:
#   curl -fsSL .../tools/ipv6-probe.sh | bash -s ИМЯ_КЛИЕНТА      # 90 секунд
#   curl -fsSL .../tools/ipv6-probe.sh | bash -s ИМЯ_КЛИЕНТА 120
#
export LC_ALL=C.UTF-8

NAME="${1:-}"
SECS="${2:-90}"
IFACE=antizapret
CONF="/etc/wireguard/$IFACE.conf"

[[ "$EUID" -eq 0 ]] || { echo 'Запустите от root'; exit 1; }
[[ "$NAME" =~ ^[A-Za-z0-9_-]+$ ]] || { echo 'Укажите имя клиента (как в client.sh, пункт 6): ... | bash -s ИМЯ'; exit 1; }
[[ "$SECS" =~ ^[0-9]+$ ]] || { echo "Неверное число секунд: $SECS"; exit 1; }
command -v tcpdump >/dev/null || { echo 'Нужен tcpdump: apt-get install -y tcpdump'; exit 1; }
command -v wg >/dev/null && [[ -f "$CONF" ]] || { echo "Нет wg или $CONF"; exit 1; }

# Публичный ключ и адрес клиента из его блока в конфиге (ключи не выводим)
PUB="$(awk -v n="$NAME" '$0 == "# Client = " n {f = 1; next} f && /^# Client = / {exit} f && /^PublicKey = / {print $3; exit}' "$CONF")"
CLIENT_IP="$(awk -v n="$NAME" '$0 == "# Client = " n {f = 1; next} f && /^# Client = / {exit} f && /^AllowedIPs = / {split($3, a, "/"); print a[1]; exit}' "$CONF")"
[[ -n "$PUB" && -n "$CLIENT_IP" ]] || { echo "Клиент $NAME не найден в $CONF"; exit 1; }
ORIG="$(wg show "$IFACE" allowed-ips | awk -v k="$PUB" '$1 == k {$1 = ""; print}' | xargs | tr ' ' ',')"
[[ -n "$ORIG" ]] || { echo "Клиент $NAME не найден в работающем $IFACE"; exit 1; }
if wg show "$IFACE" allowed-ips | grep -q '::/0'; then
	echo '::/0 уже есть у какого-то клиента, замер не запускаю'
	exit 1
fi

TMP="$(mktemp -d)"
RESTORED=n
restore() {
	[[ "$RESTORED" == y ]] && return
	RESTORED=y
	wg syncconf "$IFACE" <(wg-quick strip "$IFACE" 2>/dev/null) && echo 'Настройки WireGuard восстановлены из конфига.' \
		|| wg set "$IFACE" peer "$PUB" allowed-ips "$ORIG"
}
trap 'restore; rm -rf "$TMP"' EXIT
trap 'exit 1' INT TERM

wg set "$IFACE" peer "$PUB" allowed-ips "$ORIG,::/0" || exit 1
echo "Принимаю IPv6 от $NAME ($CLIENT_IP) $SECS с. Звоните сейчас."
timeout "$SECS" tcpdump -i "$IFACE" -nn -q -t -l "ip6 or (ip and src host $CLIENT_IP and not port 53)" > "$TMP/dump" 2>/dev/null < /dev/null
restore
echo "Готово, пакетов: $(wc -l < "$TMP/dump")"
echo

python3 - "$TMP/dump" /root/antizapret/result/route-ips.txt <<'PYEOF'
import ipaddress, json, sys, urllib.request
from collections import defaultdict

dump, routes_file = sys.argv[1:3]
routes = []
for line in open(routes_file):
    line = line.strip()
    if line and not line.startswith('#'):
        try:
            routes.append(ipaddress.ip_network(line, strict=False))
        except ValueError:
            pass

def split_addr(s):
    s = s.rstrip(':')
    host, _, port = s.rpartition('.')
    return host, port

flows = {4: defaultdict(lambda: [0, 0]), 6: defaultdict(lambda: [0, 0])}
src6 = set()
for line in open(dump, errors='replace'):
    f = line.split()
    try:
        i = f.index('IP6') if 'IP6' in f else f.index('IP')
        src, _ = split_addr(f[i + 1])
        dst, port = split_addr(f[i + 3])
        proto = f[i + 4].rstrip(',').lower()
        size = int(f[-1]) if f[-1].isdigit() else 0
        a = ipaddress.ip_address(dst); ipaddress.ip_address(src)
    except (ValueError, IndexError):
        continue
    if a.version == 6:
        src6.add(ipaddress.ip_network(f'{src}/32', strict=False))
    flows[a.version][(dst, proto, port)][0] += 1
    flows[a.version][(dst, proto, port)][1] += size

cache = {}
def owner(addr):
    if addr in cache:
        return cache[addr]
    res = '?'
    try:
        url = f'https://stat.ripe.net/data/network-info/data.json?resource={addr}&sourceapp=antizapret-ipv6-probe'
        with urllib.request.urlopen(url, timeout=10) as r:
            d = json.load(r)['data']
        names = []
        for asn in d.get('asns', []):
            url = f'https://stat.ripe.net/data/as-overview/data.json?resource=AS{asn}&sourceapp=antizapret-ipv6-probe'
            with urllib.request.urlopen(url, timeout=10) as r:
                names.append(f"AS{asn} {json.load(r)['data'].get('holder') or ''}")
        res = f"{', '.join(names) or '?'} {d.get('prefix') or ''}".strip()
    except Exception:
        pass
    cache[addr] = res
    return res

def show(title, fl, with_route):
    total = sum(v[0] for v in fl.values())
    udp = sum(v[0] for k, v in fl.items() if k[1] == 'udp')
    print(f'{title}: пакетов {total}, из них UDP {udp}')
    for (dst, proto, port), (pk, by) in sorted(fl.items(), key=lambda x: -x[1][0])[:20]:
        a = ipaddress.ip_address(dst)
        mark = ''
        if with_route:
            mark = 'в маршрутах АЗ' if any(a in n for n in routes) else 'мимо АЗ'
        print(f'  {pk:6} пак. {by // 1024:6} КБ  {proto:5} {dst + ":" + port:45} {mark:15} {owner(dst)}')
    print()

show('IPv6 из туннеля (то, что сервер обычно отбрасывает)', flows[6], False)
if src6:
    # Адрес телефона не выводим: только чья это сеть (по началу /32)
    print('Сеть телефона по IPv6:', '; '.join(sorted({owner(str(n.network_address)) for n in src6})))
    print()
show('IPv4 от клиента через туннель', flows[4], True)

meta6 = sum(pk for (dst, proto, port), (pk, by) in flows[6].items()
            if proto == 'udp' and 'AS32934' in owner(dst))
if meta6:
    print(f'ВЫВОД: телефон шлёт по IPv6 UDP к сетям Meta ({meta6} пак.). Звонок WhatsApp идёт по IPv6.')
elif flows[6]:
    print('ВЫВОД: IPv6 из туннеля есть, но UDP к Meta среди него нет.')
else:
    print('ВЫВОД: IPv6 от телефона не было. Либо у оператора или Wi-Fi нет IPv6, либо в профиле нет IPv6-маршрута,')
    print('       либо телефон (iPhone) не принимает IPv6-маршрут без IPv6-адреса в туннеле.')
PYEOF
