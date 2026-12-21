#!/bin/bash
#
# Профиль АЗ (AmneziaWG) «всё через VPN, кроме российских сетей».
#
# Зачем: на iPhone в обычном профиле АЗ звонки WhatsApp идут мимо туннеля и не соединяются, а в
# полном VPN работают. Проверено: iPhone не нужен именно маршрут по умолчанию, хватает того, чтобы
# туннель покрывал почти все адреса (0.0.0.0/1 + 128.0.0.0/1 — звонок прошёл).
#
# Скрипт берёт профиль АЗ клиента и меняет в нём только AllowedIPs: все адреса минус российские
# сети (RIPEstat) и локальные диапазоны, плюс всё, что было в AllowedIPs профиля АЗ (подсеть АЗ с
# DNS, подменные адреса, маршруты АЗ) и текущий /etc/wireguard/ips. Ключи, адрес, DNS АЗ и параметры
# AmneziaWG остаются прежними. Результат: /root/antizapret/client/amneziawg/ru-direct/.
# В профиле приватный ключ: передавать только самому клиенту.
#
# Нужен RESTRICT_FORWARD=n в /root/antizapret/setup: иначе сервер пропускает от клиентов АЗ только
# адреса из списков АЗ, и незаблокированные зарубежные сайты не откроются.
#
# Запуск на сервере от root (можно несколько имён):
#   curl -fsSL .../tools/ru-direct/profile.sh | bash -s ИМЯ_КЛИЕНТА [ИМЯ2 ...]
#
# Точный профиль — около 22 тыс. сетей (~360 КБ). Если телефон с ним тормозит или не подключается,
# компактный вариант склеивает российские сети через промежутки до RU_GAP адресов (~5 тыс. сетей,
# ~85 КБ; все российские сети по-прежнему напрямую, но и ~70 млн чужих адресов из промежутков тоже):
#   curl -fsSL .../tools/ru-direct/profile.sh | RU_GAP=65536 bash -s ИМЯ_КЛИЕНТА
#
export LC_ALL=C.UTF-8
shopt -s nullglob

[[ "$EUID" -eq 0 ]] || { echo 'Запустите от root'; exit 1; }
[[ $# -ge 1 ]] || { echo 'Укажите имя клиента (как в client.sh, пункт 6): ... | bash -s ИМЯ [ИМЯ2 ...]'; exit 1; }
for NAME in "$@"; do
	[[ "$NAME" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "Неверное имя клиента: $NAME"; exit 1; }
done
command -v python3 >/dev/null || { echo 'Нужен python3'; exit 1; }
command -v curl >/dev/null || { echo 'Нужен curl'; exit 1; }
RU_GAP="${RU_GAP:-0}"
[[ "$RU_GAP" =~ ^[0-9]+$ ]] || { echo "Неверное RU_GAP: $RU_GAP"; exit 1; }

SRC_DIR=/root/antizapret/client/amneziawg/antizapret
OUT_DIR=/root/antizapret/client/amneziawg/ru-direct
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Профили АЗ клиентов; их AllowedIPs (и текущие маршруты АЗ) остаются в туннеле
NAMES=() SRCS=()
for NAME in "$@"; do
	SRC=("$SRC_DIR"/antizapret-"$NAME"-\(*\)-am.conf)
	if [[ ${#SRC[@]} -ne 1 ]]; then
		echo "$NAME: не нашёл единственный профиль АЗ AmneziaWG (найдено: ${#SRC[@]}), пропускаю."
		continue
	fi
	if [[ "$(grep -c '^AllowedIPs = ' "${SRC[0]}")" -ne 1 ]]; then
		echo "$NAME: в ${SRC[0]} не одна строка AllowedIPs, пропускаю."
		continue
	fi
	NAMES+=("$NAME") SRCS+=("${SRC[0]}")
	sed -n 's/^AllowedIPs = //p' "${SRC[0]}" | tr ',' '\n' >> "$TMP/keep"
done
[[ ${#SRCS[@]} -gt 0 ]] || { echo 'Нет ни одного профиля, ничего не сделано.'; exit 1; }
[[ -f /etc/wireguard/ips ]] && tr ',' '\n' < /etc/wireguard/ips >> "$TMP/keep"
[[ -f /root/antizapret/result/route-ips.txt ]] && cat /root/antizapret/result/route-ips.txt >> "$TMP/keep"

echo 'Скачиваю список российских сетей (RIPEstat)...'
RIPE_URL='https://stat.ripe.net/data/country-resource-list/data.json?resource=RU&v4_format=prefix&sourceapp=antizapret-ru-direct'
if ! curl -fsS --connect-timeout 20 --max-time 120 --retry 5 --retry-delay 10 --retry-all-errors -o "$TMP/ru.json" "$RIPE_URL"; then
	echo 'RIPEstat не ответил за 6 попыток, профиль не создан. Запустите скрипт ещё раз чуть позже.'
	exit 1
fi

echo 'Собираю AllowedIPs: все адреса минус российские сети и локальные диапазоны...'
python3 - "$TMP/keep" "$RU_GAP" "$TMP/ru.json" > "$TMP/allowed" <<'PYEOF' || { echo 'Не удалось собрать список, профиль не создан.'; exit 1; }
import ipaddress, json, sys

keep_file, gap, ru_file = sys.argv[1], int(sys.argv[2]), sys.argv[3]
# Локальные и служебные диапазоны: домашняя сеть, CGNAT оператора, multicast — напрямую
# (подсеть АЗ и подменные адреса из 10.x возвращаются в туннель через keep)
LOCAL = ['0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16',
         '172.16.0.0/12', '192.168.0.0/16', '224.0.0.0/3']

with open(ru_file) as f:
    data = json.load(f)['data']
ru = data['resources']['ipv4']
if len(ru) < 5000:
    sys.exit(f'RIPEstat вернул подозрительно мало российских сетей: {len(ru)}')

def intervals(nets):
    out = []
    for s, e in sorted((int(n.network_address), int(n.broadcast_address)) for n in nets):
        if out and s <= out[-1][1] + 1:
            out[-1][1] = max(out[-1][1], e)
        else:
            out.append([s, e])
    return out

exclude = intervals([ipaddress.ip_network(p) for p in ru + LOCAL])
# Компактный вариант: российские сети, между которыми меньше gap адресов, склеиваются
# (то, что должно идти через VPN, из склеенного всё равно вычитается ниже)
direct_before = sum(e - s + 1 for s, e in exclude)
if gap:
    merged = []
    for s, e in exclude:
        if merged and s - merged[-1][1] - 1 <= gap:
            merged[-1][1] = e
        else:
            merged.append([s, e])
    exclude = merged
extra = sum(e - s + 1 for s, e in exclude) - direct_before

# AllowedIPs профиля АЗ и маршруты АЗ идут через VPN, даже если попали в российские или локальные
keep = []
for line in open(keep_file):
    line = line.strip()
    if line and not line.startswith('#'):
        try:
            n = ipaddress.ip_network(line, strict=False)
        except ValueError:
            continue
        if n.version == 4:
            keep.append(n)
private = [ipaddress.ip_network('10.0.0.0/8'), ipaddress.ip_network('172.16.0.0/12')]
if not any(n.subnet_of(p) for n in keep for p in private):
    sys.exit('В AllowedIPs профиля АЗ нет подсети АЗ (10.x или 172.x): DNS АЗ не попадёт в туннель')

result = []
via = intervals(keep)
for s, e in exclude:
    parts = [(s, e)]
    for a, b in via:
        if b < s or a > e:
            continue
        nxt = []
        for x, y in parts:
            if b < x or a > y:
                nxt.append((x, y))
                continue
            if x < a:
                nxt.append((x, a - 1))
            if b < y:
                nxt.append((b + 1, y))
        parts = nxt
    result += parts
result.sort()

allowed, cur = [], 0
for s, e in result:
    if s > cur:
        allowed += ipaddress.summarize_address_range(ipaddress.IPv4Address(cur), ipaddress.IPv4Address(s - 1))
    cur = max(cur, e + 1)
if cur <= 2**32 - 1:
    allowed += ipaddress.summarize_address_range(ipaddress.IPv4Address(cur), ipaddress.IPv4Address(2**32 - 1))

print(', '.join(str(n) for n in allowed))
print(f'Российских сетей: {len(ru)} (RIPEstat, {data.get("query_time", "?")}), '
      f'сетей АЗ в туннеле: {len(keep)}, в AllowedIPs: {len(allowed)} сетей'
      + (f', склейка до {gap} адресов: напрямую пойдут ещё {extra / 1e6:.1f} млн чужих адресов' if gap else ''),
      file=sys.stderr)
PYEOF

mkdir -p "$OUT_DIR"
umask 077
for i in "${!SRCS[@]}"; do
	OUT="$OUT_DIR/$(basename "${SRCS[$i]}" -am.conf)-ru-am.conf"
	awk 'NR == FNR {a = $0; next} /^AllowedIPs = / {print "AllowedIPs = " a; next} {print}' "$TMP/allowed" "${SRCS[$i]}" > "$OUT"
	echo "${NAMES[$i]}: $OUT ($(( $(stat -c %s "$OUT") / 1024 )) КБ)"
done
echo
echo 'Профиль большой, QR-код не подойдёт: перенесите файл на телефон и откройте его в AmneziaWG.'
echo 'В файле приватный ключ: передавайте его только самому клиенту.'

if grep -q '^RESTRICT_FORWARD=y' /root/antizapret/setup 2>/dev/null || iptables -w -S FORWARD 2>/dev/null | grep -q 'antizapret-forward'; then
	echo
	echo 'ВНИМАНИЕ: на сервере включено ограничение RESTRICT_FORWARD. С ним в этом профиле откроются'
	echo 'только заблокированные сайты, остальные зарубежные — нет. Выключите его:'
	echo "  sed -i 's/^RESTRICT_FORWARD=.*/RESTRICT_FORWARD=n/' /root/antizapret/setup && systemctl restart antizapret"
fi
