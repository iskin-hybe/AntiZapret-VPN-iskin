#!/bin/bash
#
# Куда ходит трафик клиентов VPN и какие адреса профиль АнтиЗапрета пустил бы мимо туннеля.
# Снимает заголовки пакетов от клиентов на N секунд, считает пакеты по адресам назначения,
# сверяет их с маршрутами АЗ (result/route-ips.txt) и показывает владельцев адресов (RIPEstat).
# Только читает: ничего не меняет на сервере, содержимое пакетов не сохраняет.
#
# Запуск на сервере от root, пока на телефоне идёт проверяемое действие (например, звонок):
#   curl -fsSL https://raw.githubusercontent.com/iskin-hybe/AntiZapret-VPN-iskin/main/tools/client-flows.sh | bash
#   ... | bash -s 90               # снимать 90 секунд (по умолчанию 60)
#   ... | bash -s 90 iskinPHONE    # только один клиент: по имени (оба его адреса, АЗ и полный VPN) или по адресу в туннеле
#   ... | bash -s 90 nameA,nameB   # несколько клиентов через запятую
#
# Удобнее всего проверять с профилем полного VPN: в нём через сервер идёт весь трафик телефона,
# и видно, какие адреса нужны сервису. Строки «мимо АЗ» — то, что в профиле АЗ идёт напрямую.
#
export LC_ALL=C.UTF-8

SECS="${1:-60}"
CLIENTS="${2:-}"

[[ "$EUID" -eq 0 ]] || { echo 'Запустите от root'; exit 1; }
[[ "$SECS" =~ ^[0-9]+$ ]] || { echo "Неверное число секунд: $SECS"; exit 1; }
command -v tcpdump >/dev/null || { echo 'Нужен tcpdump: apt-get install -y tcpdump'; exit 1; }

source /root/antizapret/setup
[[ "$ALTERNATIVE_CLIENT_IP" == 'y' ]] && IP="${CLIENT_IP:-172}" || IP=10
[[ "$ALTERNATIVE_FAKE_IP" == 'y' ]] && FAKE="${FAKE_IP:-198.18}" || FAKE="$IP.30"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Имена клиентов WireGuard/AmneziaWG по адресам в туннеле (ключи из конфигов не читаем)
for f in /etc/wireguard/antizapret.conf /etc/wireguard/vpn.conf; do
	[[ -f "$f" ]] && awk '/^# Client = /{name=$4} /^AllowedIPs = /{split($3, a, "/"); if (name != "") print a[1], name; name=""}' "$f"
done > "$TMP/names"

if [[ -n "$CLIENTS" ]]; then
	HOSTS=()
	for c in ${CLIENTS//,/ }; do
		if [[ "$c" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
			HOSTS+=("$c")
		elif [[ "$c" =~ ^[A-Za-z0-9_-]+$ ]] && found="$(awk -v n="$c" '$2 == n {print $1}' "$TMP/names")" && [[ -n "$found" ]]; then
			HOSTS+=($found)
		else
			echo "Клиент не найден: $c (имена — как в client.sh, пункт 6)"
			exit 1
		fi
	done
	SRC="$(printf 'src host %s or ' "${HOSTS[@]}")"
	# Для выбранных клиентов показываем и трафик к другим клиентам VPN
	FILTER="ip and (${SRC% or }) and not port 53"
else
	FILTER="ip and src net $IP.28.0.0/15 and not dst net $IP.28.0.0/15 and not port 53"
fi

echo "Снимаю трафик клиентов $SECS с. Сделайте на телефоне то, что проверяете (например, звонок)."
timeout "$SECS" tcpdump -i any -nn -q -t -l "$FILTER" > "$TMP/dump" 2>/dev/null < /dev/null
echo "Готово, пакетов: $(wc -l < "$TMP/dump")"
echo

python3 - "$TMP/dump" "$TMP/names" "$IP" "$FAKE" /root/antizapret/result/route-ips.txt <<'PYEOF'
import ipaddress, json, sys, urllib.request
from collections import defaultdict

dump, names_file, ip_prefix, fake_prefix, routes_file = sys.argv[1:6]

names = {}
for line in open(names_file):
    parts = line.split()
    if len(parts) == 2:
        names[parts[0]] = parts[1]

routes = []
for line in open(routes_file):
    line = line.strip()
    if line and not line.startswith('#'):
        try:
            routes.append(ipaddress.ip_network(line, strict=False))
        except ValueError:
            pass
fake_net = ipaddress.ip_network(f'{fake_prefix}.0.0/15')
vpn_net = ipaddress.ip_network(f'{ip_prefix}.28.0.0/16')
clients_net = ipaddress.ip_network(f'{ip_prefix}.28.0.0/15')

def split_addr(s):
    s = s.rstrip(':')
    host, _, port = s.rpartition('.')
    return host, port

flows = defaultdict(lambda: [0, 0])   # (src, dst, proto, port) -> [пакеты, байты]
for line in open(dump, errors='replace'):
    f = line.split()
    if 'Out' in f[:3]:   # tcpdump -i any: пакет между клиентами виден дважды, считаем только входящий
        continue
    try:
        i = f.index('IP')
        src, _ = split_addr(f[i + 1])
        dst, port = split_addr(f[i + 3])
        proto = f[i + 4].rstrip(',').lower()
        size = int(f[-1]) if f[-1].isdigit() else 0
        ipaddress.ip_address(src); ipaddress.ip_address(dst)
    except (ValueError, IndexError):
        continue
    flows[(src, dst, proto, port)][0] += 1
    flows[(src, dst, proto, port)][1] += size

if not flows:
    print('Пакетов от клиентов нет. Клиент подключён? Звонок шёл во время съёмки?')
    sys.exit()

def where(dst):
    a = ipaddress.ip_address(dst)
    if a in clients_net:
        return f"клиент VPN {names.get(dst, '')}".rstrip() if dst in names else 'сервер VPN'
    if a in fake_net:
        return 'АЗ (фейк-IP, домен из списка)'
    if any(a in n for n in routes):
        return 'АЗ (есть в маршрутах)'
    return 'МИМО АЗ'

owner_cache, as_cache = {}, {}
def ripe(path):
    url = f'https://stat.ripe.net/data/{path}&sourceapp=antizapret-client-flows'
    with urllib.request.urlopen(url, timeout=10) as r:
        return json.load(r)['data']

def owner(dst):
    if dst in owner_cache:
        return owner_cache[dst]
    res = ('?', '?')
    try:
        d = ripe(f'network-info/data.json?resource={dst}')
        prefix = d.get('prefix') or '?'
        holders = []
        for asn in d.get('asns', []):
            if asn not in as_cache:
                as_cache[asn] = ripe(f'as-overview/data.json?resource=AS{asn}').get('holder') or ''
            holders.append(f'AS{asn} {as_cache[asn]}')
        res = (prefix, ', '.join(holders) or '?')
    except Exception:
        pass
    owner_cache[dst] = res
    return res

def client_label(src):
    kind = 'полный VPN' if ipaddress.ip_address(src) in vpn_net else 'АЗ'
    return f"{names.get(src, src)} ({kind})"

# Сводка по клиентам
per_client = defaultdict(lambda: [0, 0, 0])
for (src, dst, proto, port), (pk, by) in flows.items():
    per_client[src][0] += pk
    if where(dst) == 'МИМО АЗ':
        per_client[src][1] += pk
    if proto == 'udp':
        per_client[src][2] += pk
print('Клиенты (звук звонков идёт по UDP):')
for src, (pk, miss, udp) in sorted(per_client.items(), key=lambda x: -x[1][0]):
    print(f'  {client_label(src):40} пакетов {pk:7}, UDP {udp:6}, мимо маршрутов АЗ {miss} ({100 * miss // pk}%)')
print()

# Самые активные направления
top = sorted(flows.items(), key=lambda x: -x[1][0])[:30]
print(f"{'пакетов':>8} {'КБ':>7}  {'прото':5} {'адрес:порт':24} {'куда пошло бы в профиле АЗ':30} владелец")
for (src, dst, proto, port), (pk, by) in top:
    w = where(dst)
    if w == 'МИМО АЗ' or w.startswith('АЗ (есть'):
        prefix, holder = owner(dst)
    else:
        prefix, holder = '', ''
    label = f'{dst}:{port}'
    print(f'{pk:8} {by // 1024:7}  {proto:5} {label:24} {w:30} {holder} {prefix}'.rstrip())
    if len(per_client) > 1:
        print(f"{'':42}клиент: {client_label(src)}")
print()

# Кандидаты в config/include-ips.txt: подсети, куда много пакетов шло мимо АЗ
cand = defaultdict(lambda: [0, set()])
for (src, dst, proto, port), (pk, by) in flows.items():
    if where(dst) == 'МИМО АЗ' and pk >= 50:
        prefix, holder = owner(dst)
        cand[(prefix, holder)][0] += pk
        cand[(prefix, holder)][1].add(f'{proto}/{port}')
if cand:
    print('Мимо АЗ шло больше 50 пакетов (кандидаты в config/include-ips.txt, решать по владельцу):')
    for (prefix, holder), (pk, ports) in sorted(cand.items(), key=lambda x: -x[1][0]):
        print(f'  {prefix:20} {pk:7} пакетов  {holder}  порты: {", ".join(sorted(ports)[:6])}')
else:
    print('Заметного трафика мимо маршрутов АЗ нет.')
PYEOF
