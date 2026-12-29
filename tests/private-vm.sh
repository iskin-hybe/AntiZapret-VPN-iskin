#!/bin/bash
# Для одноразовой ВМ без внешней сети, запустить из корня проекта.
# Нужны Debian 13, systemd, Knot 5, lua-cqueues, iproute2, nftables,
# iptables, wireguard-tools, python3, /sing-box (проверенный amd64 1.14.4).
set -euo pipefail
[[ "${1:-}" == --disposable-vm && -x /sing-box && ! -e /root/antizapret && ! -e /root/claude-proxy ]]
[[ ! -e /etc/wireguard/key && ! -e /etc/wireguard/antizapret.conf ]]
export SYSTEMD_PAGER=cat SYSTEMD_COLORS=0
testdir="$PWD/tests"
mkdir -p /root/antizapret/client/{wireguard,amneziawg}/{vpn,antizapret}
cp -r setup/root/antizapret/{client.sh,private-proxy} /root/antizapret/
chmod +x /root/antizapret/client.sh
cp -r setup/etc/{wireguard,knot-resolver} /etc/
chmod -R a+rX /etc/knot-resolver
cp setup/usr/lib/knot-resolver/kres_modules/fallback.lua /usr/lib/knot-resolver/kres_modules/
chmod 644 /usr/lib/knot-resolver/kres_modules/fallback.lua
echo DEFAULT_IP=192.0.2.10 > /root/antizapret/setup
# Детерминированный ответ для обычных доменов, в том числе при отказе STUB.
echo "policy.add(policy.all(policy.ANSWER({[kres.type.A] = {rdata = kres.str2ip('192.0.2.123'), ttl = 60}}, true)))" >> /etc/knot-resolver/custom.lua
trap 'journalctl -b --no-pager -n 25; nft list ruleset' ERR
ip link set lo up
mkdir -p /run/knot-resolver/control
chown -R knot-resolver:knot-resolver /run/knot-resolver /var/cache/knot-resolver
ip netns add client
ip link add antizapret type veth peer name wg0 netns client
ip addr add 10.29.8.1/24 dev antizapret
ip link set antizapret up
ip netns exec client ip link set wg0 up
ip netns exec client ip addr add 10.29.8.2/24 dev wg0
ip netns exec client ip addr add 10.29.8.3/24 dev wg0
ip netns exec client ip route add default via 10.29.8.1
ip link add dummy0 type dummy
ip link set dummy0 up
ip route add 100.127.251.0/24 dev dummy0
sysctl -w net.ipv4.ip_forward=1 net.ipv4.conf.all.route_localnet=1
iptables -t nat -A PREROUTING -s 10.29.0.0/16 -p udp --dport 53 -j DNAT --to-destination 127.1.1.1
iptables -t nat -A PREROUTING -s 10.29.0.0/16 -p tcp --dport 53 -j DNAT --to-destination 127.1.1.1
iptables -I INPUT -s 10.28.0.0/15 -p tcp ! --dport 53 -j DROP
nft add table ip antizapret
nft add chain ip antizapret warp_hook '{ type filter hook prerouting priority -150 ; policy accept ; }'
nft add chain ip antizapret mapping_hook '{ type nat hook prerouting priority -50 ; policy accept ; }'
nft add rule ip antizapret warp_hook ip saddr 10.29.0.0/16 ip daddr 198.18.0.0/15 meta mark set 0x2
cd /root/antizapret
./client.sh 4 alice
./client.sh 4 bob
if grep -rFq 100.127.251. client/; then exit 1; fi
systemctl restart kresd@1
# Подменены только загрузка бинарника и ввод реквизитов.
echo alice | PYTHONPATH=private-proxy python3 -c '
import manage, shutil
manage.credentials = lambda: manage.outbound("localhost", 1080, "user", "test")
manage.release.install = lambda: shutil.copy("/sing-box", manage.BINARY)
manage.main(["enable"])'
ip netns exec client python3 "$testdir/private_network.py" closed
printf '12\ny\n' | ./client.sh 10
nft list hooks || true
python3 "$testdir/private_network.py" server &
pid=$!
sleep 1
ip netns exec client python3 "$testdir/private_network.py" client
wait "$pid"
ip netns exec client python3 "$testdir/private_network.py" failed
printf '13\ny\n' | ./client.sh 10
python3 "$testdir/private_network.py" server-filtered &
pid=$!
sleep 1
ip netns exec client python3 "$testdir/private_network.py" client-filtered
wait "$pid"
printf '13\nn\n' | ./client.sh 10
systemctl stop az-claude-proxy
ip netns exec client python3 "$testdir/private_network.py" stopped
nft list table ip az_claude_guard
nft list chain ip az_claude_guard udp_guard | grep -Eq 'packets [1-9]'
nft list chain ip az_claude_guard forward_guard | grep -Eq 'packets [1-9]'
systemctl stop az-claude-guard
nft delete table ip az_claude_guard
systemctl start wg-quick@vpn
systemctl is-active az-claude-guard
nft list table ip az_claude_guard >/dev/null
[[ $(stat -c %a /root/claude-proxy/config.json) == 600 ]]
[[ -s /var/cache/knot-resolver/data.mdb && -s /var/cache/knot-resolver-claude/data.mdb ]]
echo 'DEFAULT_IP=192.0.2.11' >setup
sha256sum /root/claude-proxy/{config.json,clients.txt,domains.txt} > /expected
echo | python3 private-proxy/manage.py enable
sha256sum -c /expected
printf '6\n+extra.example\n-claude.app\n\n' | ./client.sh 10
grep -q extra.example /etc/knot-resolver/claude-private.lua
grep -q '"tag": "desktop"' /root/claude-proxy/config.json
printf '12\nn\n' | ./client.sh 10
ip netns exec client python3 "$testdir/private_network.py" closed
if iptables -S INPUT | grep -q az_claude_desktop; then exit 1; fi
if grep -q claude.app /root/claude-proxy/config.json; then exit 1; fi
for dir in wireguard amneziawg; do
    grep -Fq '100.127.251.0/25, 100.127.251.128/25' client/$dir/antizapret/*alice*192.0.2.11*
    if grep -Fq 100.127.251. client/$dir/{antizapret/*bob*,vpn/*} /etc/wireguard/ips; then exit 1; fi
done
./client.sh 5 alice
./client.sh 4 charlie </dev/null
if nft list set ip az_claude_guard private_clients | grep -q 10.29.8.2; then exit 1; fi
python3 private-proxy/manage.py disable
test -s /root/claude-proxy/config.json
if nft list table ip az_claude_guard 2>/dev/null; then exit 1; fi
nft list table ip antizapret
printf '11\ny\n' | ./client.sh 10
test ! -e /root/claude-proxy
test ! -e /etc/knot-resolver/claude-private.lua
systemctl is-active kresd@1 wg-quick@vpn
echo VM_OK
