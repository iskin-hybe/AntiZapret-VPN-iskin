#!/bin/bash
#
# Профиль «VPN главный, российские сети напрямую» для приложения AmneziaVPN.
#
# Зачем: на iPhone при профиле АЗ (VPN не главный маршрут) WhatsApp отправляет звонок через сеть
# оператора, мимо туннеля, и звонок не соединяется. Если VPN главный (маршрут по умолчанию), звонок
# идёт через туннель. AmneziaVPN умеет держать VPN главным и пускать адреса из списка напрямую,
# но только если в профиле стоит ровно «AllowedIPs = 0.0.0.0/0, ::/0». В профиле полного VPN
# у нас «0.0.0.0/0», поэтому скрипт делает копию с нужной строкой.
#
# Берёт готовый профиль полного VPN клиента (client.sh его уже создал), пишет копию в
# /root/antizapret/client/amneziawg/ru-direct/ и, если есть qrencode, показывает QR-код
# для импорта в AmneziaVPN. В профиле приватный ключ: QR и файл никому не пересылать.
#
# Запуск на сервере от root:
#   curl -fsSL .../tools/ru-direct/profile.sh | bash -s ИМЯ_КЛИЕНТА
#
export LC_ALL=C.UTF-8
shopt -s nullglob

NAME="${1:-}"
[[ "$EUID" -eq 0 ]] || { echo 'Запустите от root'; exit 1; }
[[ "$NAME" =~ ^[A-Za-z0-9_-]+$ ]] || { echo 'Укажите имя клиента (как в client.sh, пункт 6): ... | bash -s ИМЯ'; exit 1; }

SRC=(/root/antizapret/client/amneziawg/vpn/vpn-"$NAME"-\(*\)-am.conf)
if [[ ${#SRC[@]} -ne 1 ]]; then
	echo "Не нашёл единственный профиль полного VPN AmneziaWG для $NAME (найдено: ${#SRC[@]})."
	echo 'Создайте клиента WireGuard/AmneziaWG через client.sh (пункт 4) или пересоздайте профили (пункт 7).'
	exit 1
fi

if [[ "$(grep -c '^AllowedIPs = ' "${SRC[0]}")" -ne 1 ]]; then
	echo "В ${SRC[0]} не одна строка AllowedIPs, не трогаю."
	exit 1
fi

OUT_DIR=/root/antizapret/client/amneziawg/ru-direct
OUT="$OUT_DIR/$(basename "${SRC[0]}" -am.conf)-ru-direct.conf"
mkdir -p "$OUT_DIR"
umask 077
sed 's#^AllowedIPs = .*#AllowedIPs = 0.0.0.0/0, ::/0#' "${SRC[0]}" > "$OUT"

echo "Готово: $OUT"
echo 'Отличие от профиля полного VPN одно: AllowedIPs = 0.0.0.0/0, ::/0 (иначе AmneziaVPN не включит исключения).'
echo
if command -v qrencode >/dev/null; then
	echo 'QR-код для AmneziaVPN (в приложении: добавить → QR-код). В нём приватный ключ, не пересылайте его.'
	qrencode -t ansiutf8 < "$OUT"
else
	echo 'Чтобы показать QR-код, установите qrencode и запустите скрипт ещё раз:  apt-get install -y qrencode'
	echo 'Или перенесите файл на телефон и откройте его в AmneziaVPN.'
fi
