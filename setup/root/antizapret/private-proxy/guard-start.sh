#!/bin/bash
set -eu
cd /root/claude-proxy
# ACCEPT в nft не отменяет последующий DROP в iptables (CLIENT_ISOLATION).
# Состав клиентов и исходный порт уже проверены в input_guard.
rule=(-i antizapret -p tcp --dport 12345 -m conntrack --ctstate DNAT --ctorigdst 100.127.251.0/24 -m comment --comment az_claude_guard -j ACCEPT)
remove_input() {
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
        ;;
    *) exit 2 ;;
esac
