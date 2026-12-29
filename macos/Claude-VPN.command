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
datadog=(http-intake.logs.us5.datadoghq.com browser-intake-us5-datadoghq.com)
iface=''

install_app() {
    local launch_mode=--launch
    if [[ "$1" == --install-private ]]; then
        launch_mode=--launch-private
        echo 'Расширенный режим ограничит необязательный трафик Claude Code, включая автообновления Code и /feedback.'
    fi
    local target="$HOME/Applications/Claude VPN.app" stage bundle
    [[ ! -e "$target" && ! -L "$target" ]] || fail 'Claude VPN.app уже существует. Для обновления сначала перенеси старую надстройку в Корзину.'
    mkdir -p "$HOME/Applications"
    stage=$(mktemp -d "$HOME/Applications/.claude-vpn.XXXXXXXX")
    bundle="$stage/Claude VPN.app"
    /usr/bin/osacompile -o "$bundle" - <<APPLESCRIPT
on run
    try
        set launcher to (POSIX path of (path to me)) & "/Contents/Resources/launcher.sh"
        do shell script "/bin/bash " & quoted form of launcher & " $launch_mode"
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

check_https() {
    local status
    status=$(proxy_request --head --output /dev/null --write-out '%{http_connect} %{http_code}' "https://$1/") &&
        [[ "$status" =~ ^200\ [234][0-9][0-9]$ ]]
}

preflight() {
    check_routes
    check_dns claude.ai
    check_dns api.anthropic.com
    if [[ "${1:-}" == --launch-private ]]; then
        for host in "${datadog[@]}"; do check_dns "$host"; done
    fi
    check_https claude.ai || fail 'HTTPS через sing-box недоступен. Проверь пункт 12, выбор клиента и SOCKS5 на сервере.'
    check_routes
}

check_channels() {
    local host failed=0
    check_routes
    for host in claude.ai api.anthropic.com auth.claude.com mcp-proxy.anthropic.com downloads.claude.ai "${datadog[@]}"; do
        check_routes
        if ! (check_dns "$host"); then
            echo "$host — DNS или маршрут вне профиля"
            failed=1
            continue
        fi
        case "$host" in
            "${datadog[0]}"|"${datadog[1]}")
                echo "$host — DNS и маршрут OK, запрос к приёмнику не отправлялся" ;;
            *)
                if check_https "$host"; then
                    echo "$host — DNS, маршрут и HTTPS через прокси OK"
                else
                    echo "$host — нет подтверждения HTTPS через прокси"
                    failed=1
                fi ;;
        esac
    done
    check_routes
    echo 'Результаты относятся к проверочным запросам. Состояние блокировки Datadog смотри в пункте 13 на сервере.'
    return "$failed"
}

require_stopped() {
    if /usr/bin/pgrep "$@" >/dev/null; then
        fail 'Claude уже работает. Закрой его через Cmd+Q и повтори запуск через Claude VPN.'
    else
        [[ $? == 1 ]] || fail 'Не удалось проверить, закрыт ли Claude.'
    fi
}

case "${1:---install}" in
    --install|--install-private) install_app "${1:---install}" ;;
    --check-routes) check_channels ;;
    --check)
        preflight
        echo 'Маршруты, DNS и HTTPS через прокси проверены. Вход в аккаунт и страна выхода не проверялись.' ;;
    --country)
        preflight
        country=$(proxy_request --fail https://ipinfo.io/country) || fail 'Не удалось проверить страну через ipinfo.io.'
        [[ "$country" =~ ^[A-Z][A-Z]$ ]] || fail 'Неожиданный ответ ipinfo.io.'
        echo "Страна выхода запроса к ipinfo.io — $country" ;;
    --launch|--launch-private)
        app=/Applications/Claude.app
        [[ -d "$app" ]] || app="$HOME/Applications/Claude.app"
        [[ -d "$app" ]] || fail 'Claude.app не найден в /Applications и ~/Applications.'
        require_stopped -x Claude
        preflight "$1"
        require_stopped -x Claude
        require_stopped -f '/Claude[.]app/Contents/MacOS/Claude([[:space:]]|$)'
        bypass=localhost,127.0.0.1,::1,.local
        args=(--env DISABLE_TELEMETRY=1 --env DISABLE_ERROR_REPORTING=1
              --env "HTTPS_PROXY=$endpoint" --env "HTTP_PROXY=$endpoint" --env "NO_PROXY=$bypass"
              --env "https_proxy=$endpoint" --env "http_proxy=$endpoint" --env "no_proxy=$bypass")
        if [[ "$1" == --launch-private ]]; then
            args+=(--env CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1)
        fi
        /usr/bin/open -a "$app" "${args[@]}" --args "--proxy-server=$endpoint" --disable-quic ||
            fail 'macOS отклонила запуск Claude с параметрами.' ;;
    *) fail 'Доступны --install, --install-private, --check, --check-routes, --country, --launch и --launch-private.' ;;
esac
