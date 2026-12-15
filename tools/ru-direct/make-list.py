#!/usr/bin/env python3
"""
Список российских IPv4-сетей для режима «VPN главный, российские сети напрямую» в AmneziaVPN.

Источник — RIPEstat country-resource-list (сети, зарегистрированные за RU). К ним добавлены
локальные и служебные диапазоны, чтобы домашняя сеть, AirPlay и принтеры не уходили в туннель.
Сети, которые АЗ отправляет через VPN (download/*-ips.txt: Telegram, WhatsApp, Cloudflare), из
списка вычитаются, если вдруг пересекаются.

Запуск из корня репозитория:  python3 tools/ru-direct/make-list.py
Пишет tools/ru-direct/ru-ipv4.txt (CIDR по строке) и ru-ipv4-amnezia.json (импорт в AmneziaVPN).
"""
import glob, ipaddress, json, os, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
URL = ('https://stat.ripe.net/data/country-resource-list/data.json'
       '?resource=RU&v4_format=prefix&sourceapp=antizapret-ru-direct')
LOCAL = ['10.0.0.0/8', '100.64.0.0/10', '169.254.0.0/16', '172.16.0.0/12', '192.168.0.0/16', '224.0.0.0/4']

with urllib.request.urlopen(URL, timeout=60) as r:
    data = json.load(r)['data']
nets = [ipaddress.ip_network(p) for p in data['resources']['ipv4']]
nets += [ipaddress.ip_network(p) for p in LOCAL]

# То, что АЗ гонит через VPN, напрямую пускать нельзя
via_vpn = []
for f in glob.glob(os.path.join(ROOT, 'setup/root/antizapret/download/*-ips.txt')):
    for line in open(f):
        line = line.strip()
        if line and not line.startswith('#'):
            via_vpn.append(ipaddress.ip_network(line, strict=False))
result = []
for n in ipaddress.collapse_addresses(nets):
    parts = [n]
    for v in via_vpn:
        nxt = []
        for p in parts:
            if p.overlaps(v):
                if v.supernet_of(p):
                    continue
                nxt.extend(p.address_exclude(v))
            else:
                nxt.append(p)
        parts = nxt
    result.extend(parts)
result = list(ipaddress.collapse_addresses(result))

with open(os.path.join(HERE, 'ru-ipv4.txt'), 'w') as f:
    f.write(''.join(f'{n}\n' for n in result))
with open(os.path.join(HERE, 'ru-ipv4-amnezia.json'), 'w') as f:
    f.write('[\n' + ',\n'.join(json.dumps({'hostname': str(n), 'ip': ''}) for n in result) + '\n]\n')
print(f'Сетей: {len(result)}, запрос RIPEstat от {data.get("query_time", "?")}')
