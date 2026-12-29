"""Generate both sides of the private DNS policy from one validated list."""
import ipaddress
import re
from pathlib import Path

HERE = Path(__file__).resolve().parent
STATE = Path('/root/claude-proxy')
CLIENTS = STATE / 'clients.txt'
DOMAINS = STATE / 'domains.txt'
CONFIG = STATE / 'config.json'
BINARY = STATE / 'sing-box'
GUARD = STATE / 'guard.nft'
ENABLED = STATE / 'enabled'
KNOT = Path('/etc/knot-resolver')
CACHE = Path('/var/cache/knot-resolver-claude')
SYSTEM = Path('/etc/systemd/system')
WG = Path('/etc/wireguard/antizapret.conf')


def hostname(name):
    name = name.removesuffix('.').encode('idna').decode('ascii').lower()
    if len(name) > 253 or not all(
        re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', label)
        for label in name.split('.')
    ):
        raise ValueError('Некорректное имя хоста')
    return name


def domains(text):
    names = set()
    for line in text.splitlines():
        name = line.partition('#')[0].strip()
        if name:
            names.add(hostname(name))
    if not names:
        raise ValueError('Список доменов пуст')
    return sorted(names)


def peers():
    # Только одиночные /32 из серверных блоков AntiZapret, без full VPN.
    result = {}
    if WG.exists():
        for block in re.split(r'^# Client = ', WG.read_text(), flags=re.M)[1:]:
            name = block.splitlines()[0].strip()
            address = re.search(r'^AllowedIPs = ([0-9.]+)/32[ \t]*$', block, re.M)
            if not address or not re.fullmatch(r'[a-zA-Z0-9_-]{1,32}', name):
                raise ValueError('Проверьте блоки Client в ' + str(WG))
            ip = str(ipaddress.IPv4Address(address[1]))
            if ip in result.values() or name in result:
                raise ValueError('Повтор имени или адреса в ' + str(WG))
            result[name] = ip
    return result


def firewall(addresses, desktop=False):
    elements = 'elements = { ' + ', '.join(sorted(addresses)) + ' }' if addresses else ''
    rules = (HERE / 'guard.nft').read_text().replace('#CLIENTS', elements)
    if desktop:
        rules = rules.replace('#DESKTOP ', '')
    return rules


def policy(names):
    zones = ', '.join(repr(name) for name in names)
    return f"""local zones = policy.todnames({{{zones}}})
local fake = policy.STUB('127.0.0.1@15353')
local nodata = policy.ANSWER({{}}, true)
policy.add(policy.suffix(function(state, req)
    if req:current().stype == kres.type.A then
        return fake(state, req)
    end
    return nodata(state, req)
end, zones))
"""


DATADOG_US5 = ('http-intake.logs.us5.datadoghq.com', 'browser-intake-us5-datadoghq.com')


def configuration(proxy, names, desktop=False, block_datadog=False):
    if block_datadog:
        # Даже при своём списке DNS должен возвращать FakeIP, иначе приложение
        # сможет получить реальный адрес и не попасть в прозрачный вход.
        names = sorted(set(names).union(DATADOG_US5))
    config = {
        'log': {'level': 'warn'},
        'dns': {
            'servers': [
                {'type': 'local', 'tag': 'local'},
                {'type': 'fakeip', 'tag': 'fake', 'inet4_range': '100.127.251.0/24'},
            ],
            'rules': [
                {'domain_suffix': names, 'query_type': ['A'], 'server': 'fake'},
                {'action': 'predefined', 'rcode': 'NOERROR'},
            ],
            'strategy': 'ipv4_only',
        },
        'inbounds': [
            {'type': 'direct', 'tag': 'dns-in', 'listen': '127.0.0.1', 'listen_port': 15353},
            {'type': 'redirect', 'tag': 'tcp-in', 'listen': '0.0.0.0', 'listen_port': 12345},
        ],
        'outbounds': [proxy],
        'route': {
            'rules': [
                {'inbound': 'dns-in', 'action': 'hijack-dns'},
                {'domain_suffix': names, 'outbound': 'proxy'},
                {'action': 'reject'},
            ],
            'final': 'proxy',
        },
        'experimental': {'cache_file': {'enabled': True, 'store_fakeip': True}},
    }

    if desktop:
        # DNAT только из разрешённых WG-профилей. Адрес прокси в сети
        # FakeIP использует отдельный порт, не занимая адрес у DNS.
        config['inbounds'].append({
            'type': 'http', 'tag': 'desktop', 'listen': '127.6.6.7', 'listen_port': 17891,
        })
        config['route']['rules'][1:1] = [
            {'inbound': 'desktop', 'ip_is_private': True, 'action': 'reject'},
            {'inbound': 'desktop', 'domain_suffix': ['localhost', 'local', 'home.arpa'],
             'action': 'reject'},
            {'inbound': 'desktop', 'port': [80, 443], 'action': 'route', 'outbound': 'proxy'},
            {'inbound': 'desktop', 'action': 'reject'},
        ]
    if block_datadog:
        # Общий запрет перед разрешениями обоих входов. Только точные имена.
        config['route']['rules'].insert(1, {'domain': list(DATADOG_US5), 'action': 'reject'})
    return config


def outbound(address, port, user, password):
    if not 1 <= port <= 65535 or not all(1 <= len(s.encode()) <= 255 for s in (user, password)):
        raise ValueError('Порт 1–65535, логин и пароль от 1 до 255 байт')
    proxy = {'type': 'socks', 'tag': 'proxy', 'version': '5', 'server_port': port,
             'username': user, 'password': password, 'network': 'tcp'}
    try:
        proxy['server'] = str(ipaddress.IPv4Address(address))
    except ValueError:
        proxy['server'] = hostname(address)
        proxy['domain_resolver'] = {'server': 'local', 'strategy': 'ipv4_only'}
    return proxy
