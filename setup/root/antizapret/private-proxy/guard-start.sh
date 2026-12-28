#!/bin/bash
set -eu
cd /root/claude-proxy
# ACCEPT в nft не отменяет последующий DROP в iptables (CLIENT_ISOLATION).
# Состав клиентов и исходный порт уже проверены в input_guard.
rule=(-i antizapret -p tcp --dport 12345 -m conntrack --ctstate DNAT --ctorigdst 100.127.251.0/24 -m comment --comment az_claude_guard -j ACCEPT)
desktop=(-i antizapret -d 127.6.6.7 -p tcp --dport 17891 -m conntrack --ctstate DNAT --ctorigdst 100.127.251.1 --ctorigdstport 17891 -m comment --comment az_claude_desktop -j ACCEPT)
remove_input() {
    while iptables -w -C INPUT "${desktop[@]}" 2>/dev/null; do
        iptables -w -D INPUT "${desktop[@]}"
    done
    while iptables -w -C INPUT "${rule[@]}" 2>/dev/null; do
        iptables -w -D INPUT "${rule[@]}"
    done
}
case "${1:-load}" in
    remove)
        remove_input
        if nft list table ip az_claude_guard >/dev/null 2>&1; then
            nft delete table ip az_claude_guard
        fi
        ;;
    load)
        nft -f guard.nft
        remove_input
        iptables -w -I INPUT 1 "${rule[@]}"
        if grep -q '^ *iifname .*dnat to 127[.]6[.]6[.]7$' guard.nft; then
            iptables -w -I INPUT 1 "${desktop[@]}"
        fi
        ;;
    *) exit 2 ;;
esac
