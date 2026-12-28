#!/bin/bash
# bash ~/Downloads/Claude-VPN.command
# Установка в ~/Applications. Не требует sudo, логина или пароля прокси.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077
fail() { echo "$*" >&2; exit 1; }
[[ $(uname -s) == Darwin ]] || fail 'Требуется macOS.'
[[ $EUID -ne 0 ]] || fail 'Запусти без sudo.'
[[ $# -le 1 ]] || fail 'Используй только один параметр.'
endpoint=http://100.127.251.1:17891

install_app() {
    local target="$HOME/Applications/Claude VPN.app" stage bundle
    [[ ! -e "$target" && ! -L "$target" ]] || fail 'Claude VPN.app уже существует. Для обновления сначала перенеси старую надстройку в Корзину.'
    mkdir -p "$HOME/Applications"
    stage=$(mktemp -d "$HOME/Applications/.claude-vpn.XXXXXXXX")
    bundle="$stage/Claude VPN.app"
    /usr/bin/osacompile -o "$bundle" - <<'APPLESCRIPT'
on run
    try
        set launcher to (POSIX path of (path to me)) & "/Contents/Resources/launcher.sh"
        do shell script "/bin/bash " & quoted form of launcher & " --launch"
    on error errText
        display dialog errText with title "Claude VPN" buttons {"OK"} default button 1 with icon caution
    end try
end run
APPLESCRIPT
    cp "$0" "$bundle/Contents/Resources/launcher.sh"
    /usr/bin/codesign --force --sign - "$bundle"
    /usr/bin/codesign --verify "$bundle"
    mv -n "$bundle" "$target"
    rmdir "$stage"
    echo 'Готово. Перетащи ~/Applications/Claude VPN.app в Dock. Подключи VPN и запускай Claude через эту иконку.'
}

tunnel() {
    /sbin/route -n get -inet "$1" 2>/dev/null | awk '
        /REJECT|BLACKHOLE/ { bad=1 }
        $1=="interface:" { iface=$2 }
        END { if (bad || iface !~ /^utun[0-9]+$/) exit 1; print iface }'
}

check_routes() {
    local a b
    a=$(tunnel 100.127.251.1) && b=$(tunnel 100.127.251.129) &&
        [[ "$a" == "$b" && "$a" == "${iface:-$a}" ]] ||
        fail 'Нет двух маршрутов sing-box через один VPN. Подключи выбранный профиль AntiZapret и проверь AllowedIPs.'
    iface=$a
}

check_dns() {
    local records key ip other found=0
    records=$(/usr/bin/dscacheutil -q host -a name "$1") || fail "Ошибка запроса DNS для $1."
    while read -r key ip other; do
        case "$key" in
            ip_address:)
                [[ "$ip" =~ ^100\.127\.251\.[0-9]+$ ]] && [[ $(tunnel "$ip") == "$iface" ]] ||
                    fail "Для $1 получен адрес вне маршрута sing-box. Проверь DNS профиля и кэш."
                found=1 ;;
            ipv6_address:)
                [[ "$ip" == :: ]] && continue
                if /sbin/route -n get -inet6 "$ip" >/dev/null 2>&1; then
                    fail "Для $1 доступен маршрут IPv6. Проверь DNS профиля и сторонний DNS."
                fi ;;
        esac
    done <<< "$records"
    [[ $found == 1 ]] || fail "DNS не вернул IPv4 sing-box для $1."
}

proxy_request() {
    /usr/bin/curl -q --silent --interface "$iface" --max-time 15 --connect-timeout 8 \
        --proxy "$endpoint" --noproxy '' "$@"
}

preflight() {
    local status
    check_routes
    check_dns claude.ai
    check_dns api.anthropic.com
    status=$(proxy_request --head --output /dev/null --write-out '%{http_connect} %{http_code}' https://claude.ai/) ||
        fail 'HTTPS через sing-box недоступен. Проверь пункт 12, выбор клиента и SOCKS5 на сервере.'
    [[ "$status" =~ ^200\ [234][0-9][0-9]$ ]] || fail 'Не удалось подтвердить туннель CONNECT и ответ HTTPS от claude.ai.'
    check_routes
}

require_stopped() {
    if /usr/bin/pgrep "$@" >/dev/null; then
        fail 'Claude уже работает. Закрой его через Cmd+Q и повтори запуск через Claude VPN.'
    else
        [[ $? == 1 ]] || fail 'Не удалось проверить, закрыт ли Claude.'
    fi
}

case "${1:---install}" in
    --install) install_app ;;
    --check)
        preflight
        echo 'Маршруты, DNS и HTTPS через прокси проверены. Вход в аккаунт и страна выхода не проверялись.' ;;
    --country)
        preflight
        country=$(proxy_request --fail https://ipinfo.io/country) || fail 'Не удалось проверить страну через ipinfo.io.'
        [[ "$country" =~ ^[A-Z][A-Z]$ ]] || fail 'Неожиданный ответ ipinfo.io.'
        echo "Страна выхода запроса к ipinfo.io — $country" ;;
    --launch)
        app=/Applications/Claude.app
        [[ -d "$app" ]] || app="$HOME/Applications/Claude.app"
        [[ -d "$app" ]] || fail 'Claude.app не найден в /Applications и ~/Applications.'
        require_stopped -x Claude
        preflight
        require_stopped -x Claude
        require_stopped -f '/Claude[.]app/Contents/MacOS/Claude([[:space:]]|$)'
        /usr/bin/open -a "$app" --env DISABLE_TELEMETRY=1 --env DISABLE_ERROR_REPORTING=1 \
            --env "HTTPS_PROXY=$endpoint" --env "HTTP_PROXY=$endpoint" \
            --env 'NO_PROXY=localhost,127.0.0.1,::1,.local' \
            --args "--proxy-server=$endpoint" --disable-quic ||
            fail 'macOS отклонила запуск Claude с параметрами.' ;;
    *) fail 'Доступны --install, --check, --country и --launch.' ;;
esac
