#!/bin/bash
#
# Почему не работает VPN: службы, DNS, выход в интернет и доходят ли пакеты телефона до сервера.
# Только читает, ничего не меняет и не перезапускает.
#
# Запуск на сервере от root; пока идёт замер, включать и выключать VPN на телефоне:
#   curl -fsSL .../tools/vpn-check.sh | bash          # замер 60 секунд
#   curl -fsSL .../tools/vpn-check.sh | bash -s 120
#
# Ключи не выводятся. IP сервера не выводится, от адресов клиентов остаются первые два числа.
#
export LC_ALL=C.UTF-8

[[ "$EUID" -eq 0 ]] || { echo 'Запустите от root'; exit 1; }
SECS="${1:-60}"
[[ "$SECS" =~ ^[0-9]+$ ]] || { echo "Неверная длительность: $SECS"; exit 1; }
for bin in python3 tcpdump wg curl; do
	command -v "$bin" >/dev/null || { echo "Нужен $bin"; exit 1; }
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

DEV="$(ip route get 1.2.3.4 2>/dev/null | grep -oP 'dev \K\S+')"
IP="$(ip route get 1.2.3.4 2>/dev/null | grep -oP 'src \K\S+')"
[[ -n "$DEV" && -n "$IP" ]] || { echo 'Не найден основной сетевой интерфейс'; exit 1; }

section() { echo; echo "=== $* ==="; }
mask() { sed -u -e "s/${IP//./\\.}/<IP_СЕРВЕРА>/g"; }

section 'Сервер'
echo "Дата:    $(date '+%F %R %Z'), работает: $(uptime -p), загрузка: $(cut -d' ' -f1-3 /proc/loadavg)"
free -m | awk 'NR==2{printf "Память:  %s из %s МБ занято, доступно %s МБ\n", $3, $2, $7}'
df -h / | awk 'NR==2{printf "Диск:    занято %s, свободно %s\n", $5, $4}'
echo "Соединений: $(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null) из $(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)"
OOM="$(journalctl -k -b --no-pager -o cat 2>/dev/null | grep -ci 'out of memory')"
[[ "$OOM" -gt 0 ]] && echo "ВНИМАНИЕ: не хватало памяти, ядро убивало процессы: $OOM раз"

section 'Службы'
for unit in antizapret kresd@1 kresd@2 kresd@3 wg-quick@antizapret wg-quick@vpn \
	openvpn-server@antizapret-udp openvpn-server@vpn-udp; do
	systemctl cat "$unit" &>/dev/null || continue
	printf '%-31s %-9s с %s\n' "$unit" "$(systemctl is-active "$unit" 2>/dev/null)" \
		"$(systemctl show -p ActiveEnterTimestamp --value "$unit" 2>/dev/null)"
done
echo "Упавшие: $(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')"
echo "Ночное обновление: $(systemctl show antizapret-update -p Result --value 2>/dev/null), $(systemctl show antizapret-update -p ExecMainExitTimestamp --value 2>/dev/null)"

section 'Сеть и правила'
echo "Пересылка пакетов (ip_forward): $(cat /proc/sys/net/ipv4/ip_forward)"
echo "Порты WireGuard слушают: $(wg show all listen-port 2>/dev/null | awk '{printf "%s:%s ", $1, $2}')"
NAT="$(iptables -w -t nat -S 2>/dev/null)"
echo "Перенаправление 52443 и 52080: $(grep -cE -- '--dport (52443|52080) .*DNAT' <<< "$NAT") из 2"
echo "Запасные порты 540 и 580: $(grep -cE -- '--dport (540|580) .*DNAT' <<< "$NAT") из 2"
echo "DNS для АЗ и полного VPN: $(grep -cE -- '--dport 53 .*to-destination 127\.' <<< "$NAT") правил"
echo 'Подмена адреса на выходе (SNAT/MASQUERADE):'
grep -E -- '-A POSTROUTING .*-j (SNAT|MASQUERADE)' <<< "$NAT" | sed 's/^/  /' | mask
EP="$(grep -rhm1 '^Endpoint = ' /root/antizapret/client/amneziawg/antizapret/ 2>/dev/null | head -n 1 | sed -E 's/^Endpoint = (.*):[0-9]+$/\1/')"
EP_IP="$(getent ahostsv4 "$EP" 2>/dev/null | awk 'NR==1{print $1}')"
if [[ -z "$EP" ]]; then
	echo 'Адрес сервера в профилях: профили не найдены'
elif [[ "$EP_IP" == "$IP" ]]; then
	echo 'Адрес сервера в профилях: совпадает с текущим'
else
	echo 'ВНИМАНИЕ: адрес сервера в профилях НЕ совпадает с текущим адресом сервера'
fi

section 'Выход в интернет с сервера'
URLS=(https://www.google.com https://www.youtube.com https://ya.ru https://www.gosuslugi.ru)
for i in "${!URLS[@]}"; do
	curl -4 -sS -o /dev/null -w 'код %{http_code}, %{time_total} с' --connect-timeout 7 --max-time 12 "${URLS[$i]}" > "$TMP/url$i" 2>&1 < /dev/null &
done
wait
for i in "${!URLS[@]}"; do
	printf '%-28s %s\n' "${URLS[$i]}" "$(tail -n 1 "$TMP/url$i")"
done

section 'DNS'
python3 - <<'PYEOF'
import os, socket, struct
from concurrent.futures import ThreadPoolExecutor

def ask(server, name):
    q = os.urandom(2) + b'\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00'
    q += b''.join(bytes([len(p)]) + p.encode() for p in name.split('.')) + b'\0\0\x01\0\x01'
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(5)
    try:
        s.sendto(q, (server, 53))
        r = s.recv(4096)
    except OSError as e:
        return f'НЕТ ОТВЕТА ({e})'
    finally:
        s.close()
    pos, out = len(q), []
    try:
        for _ in range(struct.unpack('>H', r[6:8])[0]):
            while r[pos] and r[pos] < 192:
                pos += r[pos] + 1
            pos += 2 if r[pos] >= 192 else 1
            typ, _, _, ln = struct.unpack('>HHIH', r[pos:pos + 10])
            pos += 10
            if typ == 1:
                out.append(socket.inet_ntoa(r[pos:pos + ln]))
            pos += ln
    except (IndexError, struct.error):
        return 'непонятный ответ'
    return ', '.join(out[:3]) or f'пустой ответ (код {r[3] & 15})'

tests = [(t, srv, n) for t, srv in (('АЗ', '127.1.1.1'), ('полный VPN', '127.2.2.2')) for n in ('youtube.com', 'ya.ru')]
with ThreadPoolExecutor() as pool:
    for (title, _, name), answer in zip(tests, pool.map(lambda x: ask(x[1], x[2]), tests)):
        print(f'{title:<11} {name:<12} {answer}')
print('(для АЗ у youtube.com должен быть подменный адрес: 10.30.x, 10.31.x или 198.18.x)')
PYEOF

section 'Последние ошибки служб (3 дня)'
journalctl --since '3 days ago' -p err --no-pager -o short-iso -u antizapret -u antizapret-update -u 'kresd@*' -u 'wg-quick@*' 2>/dev/null \
	| grep -v '^-- ' | tail -n 10 | cut -c 1-220 | mask

section "Замер $SECS секунд"
echo '>>> СЕЙЧАС выключите и включите VPN на телефоне, потом откройте любой сайт. <<<'
wg show all latest-handshakes > "$TMP/hs_before" 2>/dev/null
IN='dst port 52443 or dst port 52080 or dst port 51443 or dst port 51080 or dst port 540 or dst port 580'
OUT="${IN//dst port/src port}"
timeout "$SECS" tcpdump -i "$DEV" -nn -q -t -l -x -s 64 "udp and ((dst host $IP and ($IN)) or (src host $IP and ($OUT)))" \
	> "$TMP/dump" 2> "$TMP/err" < /dev/null
grep -q 'listening on' "$TMP/err" || { echo 'tcpdump не запустился:'; tail -n 3 "$TMP/err"; }
wg show all latest-handshakes > "$TMP/hs" 2>/dev/null
wg show all endpoints > "$TMP/ep" 2>/dev/null

{
	echo "Сервер запущен: $(uptime -s), WireGuard АЗ запущен: $(systemctl show -p ActiveEnterTimestamp --value wg-quick@antizapret 2>/dev/null)"
	BAD="$(for u in antizapret kresd@1 kresd@2 wg-quick@antizapret wg-quick@vpn; do [[ "$(systemctl is-active "$u" 2>/dev/null)" == active ]] || echo -n "$u "; done)"
	echo "Не работают службы: ${BAD:-нет}"
	echo "Правила портов: основные $(grep -cE -- '--dport (52443|52080) .*DNAT' <<< "$NAT") из 2, запасные $(grep -cE -- '--dport (540|580) .*DNAT' <<< "$NAT") из 2"
} > "$TMP/brief"
python3 - "$TMP" "$IP" "${SSH_CLIENT%% *}" <<'PYEOF'
import collections, re, socket, subprocess, sys, time

tmp, server, ssh_ip = sys.argv[1:4]
brief = open(f'{tmp}/brief').read().strip()

# Имя клиента по публичному ключу (сами ключи не выводятся)
names = {}
for iface, kind in (('antizapret', 'АЗ'), ('vpn', 'полный VPN')):
    name = None
    try:
        for line in open(f'/etc/wireguard/{iface}.conf'):
            if m := re.match(r'# Client = (.+)', line):
                name = m[1].strip()
            elif (m := re.match(r'PublicKey = (\S+)', line)) and name:
                names[iface, m[1]] = f'{name} ({kind})'
    except OSError:
        print(f'Нет /etc/wireguard/{iface}.conf')

def table(path):
    out = {}
    for line in open(f'{tmp}/{path}'):
        f = line.split()
        if len(f) == 3 and (f[0], f[1]) in names:
            out[f[0], f[1]] = f[2]
    return out

now = time.time()
before, after, endpoints = table('hs_before'), table('hs'), table('ep')
by_ip = collections.defaultdict(set)
for k, ep in endpoints.items():
    if int(after.get(k, 0)) > now - 600:
        by_ip[ep.rsplit(':', 1)[0]].add(names[k])

print('\nКогда клиенты подключались последний раз:')
def short(ip):
    return '.'.join(ip.split('.')[:2]) + '.x.x' if ip.count('.') == 3 else 'не IPv4' if ':' in ip else '?'

rows = sorted(((int(v), names[k], short(endpoints.get(k, '').rsplit(':', 1)[0])) for k, v in after.items() if int(v)), reverse=True)
for ts, name, addr in rows[:15]:
    age = int(now - ts)
    ago = f'{age} с' if age < 120 else f'{age // 60} мин' if age < 7200 else f'{age // 3600} ч' if age < 172800 else f'{age // 86400} дн'
    print(f'  {name:<34} {ago} назад, адрес {addr}')
if len(rows) > 15:
    print(f'  ... и ещё {len(rows) - 15}')
if not rows:
    print('  никто с последнего запуска WireGuard')

# Разбор пакетов: первый байт WireGuard — 1 запрос на подключение, 2 ответ сервера, 4 данные
stat, raw = collections.defaultdict(collections.Counter), b''

def packet(b):
    if len(b) < 28 or b[0] >> 4 != 4 or b[9] != 17:
        return
    h = (b[0] & 15) * 4
    src, dst = socket.inet_ntoa(b[12:16]), socket.inet_ntoa(b[16:20])
    size, typ = int.from_bytes(b[h + 4:h + 6], 'big') - 8, b[h + 8:h + 12]
    incoming = dst == server
    s = stat[src if incoming else dst]
    s['in' if incoming else 'out'] += 1
    if incoming:
        s['port', int.from_bytes(b[h + 2:h + 4], 'big')] += 1
        s['init'] += typ == b'\1\0\0\0' and size == 148
        s['data'] += typ == b'\4\0\0\0' and size >= 32
    else:
        s['resp'] += typ == b'\2\0\0\0' and size == 92

for line in open(f'{tmp}/dump', errors='replace'):
    if m := re.match(r'\s+0x[0-9a-f]+:\s+((?:[0-9a-f]{2,4} ?)+)', line):
        raw += bytes.fromhex(m[1].replace(' ', ''))
    else:
        packet(raw)
        raw = b''
packet(raw)

def in_set(name, ip):
    return subprocess.run(['ipset', 'test', name, ip], capture_output=True).returncode == 0

print('\nКто обращался к портам WireGuard/AmneziaWG за время замера:')
verdicts = collections.Counter()
for ip, s in sorted(stat.items(), key=lambda x: -x[1]['in'])[:15]:
    ports = ', '.join(str(k[1]) for k in s if isinstance(k, tuple))
    banned = [n for n in ('antizapret-block', 'antizapret-deny') if in_set(n, ip)]
    if s['data']:
        v = 'ok'; text = 'подключён, данные идут'
    elif s['resp']:
        v = 'noreturn'; text = 'сервер ответил, но телефон не продолжил: ответ до него не доходит'
    elif s['init']:
        v = 'refused'; text = 'запрос пришёл, сервер НЕ ответил'
    elif s['in']:
        v = 'cut'; text = 'приходит только мусор AmneziaWG, самого запроса нет: его режут по дороге'
    else:
        v = 'silent'; text = 'сервер шлёт, от клиента ничего не приходит'
    verdicts[v] += 1
    who = ', '.join(sorted(by_ip.get(ip, ()))) or 'клиент не определён'
    label = short(ip) + (' [адрес вашего SSH]' if ip == ssh_ip else '')
    print(f'  {label}  {who}, порт {ports or "-"}')
    print(f'     принято {s["in"]} (запросов {s["init"]}, данных {s["data"]}), отправлено {s["out"]} (ответов на запрос {s["resp"]})')
    print(f'     {text}' + (f'; ЗАБАНЕН на сервере: {", ".join(banned)}' if banned else ''))
if not stat:
    print('  никто: ни одного пакета')

if ssh_ip and ssh_ip not in stat:
    print(f'  С адреса вашего SSH ({short(ssh_ip)}) к портам VPN не пришло ни одного пакета.')

new = sum(1 for k, v in after.items() if int(v) > int(before.get(k, 0)))
print(f'\nНовых подключений за время замера: {new}')
print('\n=== Итог ===')
print(brief)
print(f'Клиентов подключалось с запуска WireGuard: {len(rows)} из {len(names)}')
if not stat:
    print('Пакеты телефона до сервера не доходят. Если VPN на телефоне в это время включали —')
    print('их блокирует оператор/провайдер или хостер, либо в профиле другой адрес сервера.')
if verdicts['ok']:
    print(f'Туннель работает у {verdicts["ok"]} адресов. Если сайты при этом не открываются — смотреть DNS и выход в интернет выше.')
if verdicts['noreturn'] or verdicts['cut']:
    print('Есть клиенты, у которых подключение обрывается по дороге: похоже на блокировку у оператора/провайдера.')
if verdicts['refused']:
    print('Есть клиенты, которым сервер не отвечает: бан на сервере, неизвестный ключ или сбой WireGuard.')
if verdicts['silent']:
    print('Есть клиенты, от которых пакеты перестали приходить: VPN у них выключен или путь до сервера закрыт.')
PYEOF
echo
echo 'Готово. Скопируйте весь вывод, а если не помещается — хотя бы от строки «Когда клиенты подключались» до конца.'
