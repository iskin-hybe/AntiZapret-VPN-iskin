#!/bin/bash
#
# Профиль AmneziaWG «всё через VPN, кроме российских сетей».
#
# Зачем: на iPhone в профиле АЗ звонки WhatsApp идут мимо туннеля и не соединяются, а в полном VPN
# работают. Проверено: iPhone не нужен именно маршрут по умолчанию, хватает того, чтобы туннель
# покрывал почти все адреса (0.0.0.0/1 + 128.0.0.0/1 — звонок прошёл). Поэтому профиль полного VPN
# с AllowedIPs «все адреса минус российские сети» должен давать рабочие звонки, а российские сайты,
# банки и Госуслуги пойдут напрямую с адресом оператора.
#
# Скрипт скачивает список российских IPv4-сетей (RIPEstat), убирает из него маршруты АЗ
# (result/route-ips.txt: Telegram, WhatsApp, Cloudflare и свои), добавляет локальные диапазоны,
# считает дополнение и записывает копию профиля полного VPN клиента с этим AllowedIPs в
# /root/antizapret/client/amneziawg/ru-direct/. Остальное в профиле не меняется.
# В профиле приватный ключ: файл никому не пересылать.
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
RU_GAP="${RU_GAP:-0}"
[[ "$RU_GAP" =~ ^[0-9]+$ ]] || { echo "Неверное RU_GAP: $RU_GAP"; exit 1; }

ROUTES=/root/antizapret/result/route-ips.txt
OUT_DIR=/root/antizapret/client/amneziawg/ru-direct
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo 'Собираю AllowedIPs: все адреса минус российские сети (RIPEstat) и локальные диапазоны...'
python3 - "$ROUTES" "$RU_GAP" > "$TMP/allowed" <<'PYEOF' || { echo 'Не удалось собрать список, профиль не создан.'; exit 1; }
import ipaddress, json, os, sys, urllib.request

routes_file, gap = sys.argv[1], int(sys.argv[2])
URL = ('https://stat.ripe.net/data/country-resource-list/data.json'
       '?resource=RU&v4_format=prefix&sourceapp=antizapret-ru-direct')
# Локальные и служебные диапазоны: домашняя сеть, CGNAT оператора, multicast — напрямую
LOCAL = ['0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16',
         '172.16.0.0/12', '192.168.0.0/16', '224.0.0.0/3']

with urllib.request.urlopen(URL, timeout=60) as r:
    data = json.load(r)['data']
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
# (маршруты АЗ из склеенного всё равно вычитаются ниже)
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

# Маршруты АЗ должны идти через VPN, даже если попали в российские сети
via_vpn = []
if os.path.exists(routes_file):
    for line in open(routes_file):
        line = line.strip()
        if line and not line.startswith('#'):
            try:
                n = ipaddress.ip_network(line, strict=False)
            except ValueError:
                continue
            if n.version == 4:
                via_vpn.append(n)
else:
    print(f'Нет {routes_file}, маршруты АЗ не учтены', file=sys.stderr)

result = []
via = intervals(via_vpn)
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
print(f'Российских сетей: {len(ru)} (RIPEstat, {data.get("query_time", "?")}), маршрутов АЗ: {len(via_vpn)}, '
      f'в AllowedIPs: {len(allowed)} сетей'
      + (f', склейка до {gap} адресов: напрямую пойдут ещё {extra / 1e6:.1f} млн чужих адресов' if gap else ''),
      file=sys.stderr)
PYEOF

mkdir -p "$OUT_DIR"
umask 077
for NAME in "$@"; do
	SRC=(/root/antizapret/client/amneziawg/vpn/vpn-"$NAME"-\(*\)-am.conf)
	if [[ ${#SRC[@]} -ne 1 ]]; then
		echo "$NAME: не нашёл единственный профиль полного VPN AmneziaWG (найдено: ${#SRC[@]}), пропускаю."
		continue
	fi
	if [[ "$(grep -c '^AllowedIPs = ' "${SRC[0]}")" -ne 1 ]]; then
		echo "$NAME: в ${SRC[0]} не одна строка AllowedIPs, пропускаю."
		continue
	fi
	OUT="$OUT_DIR/$(basename "${SRC[0]}" -am.conf)-ru-am.conf"
	awk 'NR == FNR {a = $0; next} /^AllowedIPs = / {print "AllowedIPs = " a; next} {print}' "$TMP/allowed" "${SRC[0]}" > "$OUT"
	echo "$NAME: $OUT ($(( $(stat -c %s "$OUT") / 1024 )) КБ)"
done
echo
echo 'Профиль большой, QR-код не подойдёт: перенесите файл на телефон и откройте его в AmneziaWG.'
echo 'В файле приватный ключ, никому его не пересылайте.'
