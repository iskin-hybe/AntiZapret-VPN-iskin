#!/usr/bin/python3
"""Root-only management of the optional AntiZapret proxy."""
import fcntl
import getpass
import json
import os
import shutil
import subprocess
import sys
import tempfile
import warnings
from urllib.parse import quote

import release
from settings import (BINARY, CACHE, CLIENTS, CONFIG, DATADOG_US5, DOMAINS, ENABLED, GUARD,
                      HERE, KNOT, STATE, SYSTEM, configuration, domains,
                      firewall, outbound, peers, policy)

DNS = 'kresd@1claude.service'
PROXY = 'az-claude-proxy.service'
GC = 'az-claude-private-cache.service'
FIREWALL = 'az-claude-guard.service'
SERVICES = [FIREWALL, PROXY, DNS, GC]
DEPENDENTS = ['antizapret', 'wg-quick@antizapret', 'wg-quick@vpn',
              'openvpn-server@antizapret-udp', 'openvpn-server@antizapret-tcp',
              'openvpn-server@vpn-udp', 'openvpn-server@vpn-tcp']
SCRIPT = STATE / 'guard-start.sh'
MANAGED = STATE / '.managed'
FILES = {
    **{SYSTEM / unit: unit for unit in (FIREWALL, PROXY, GC)},
    **{SYSTEM / (unit + '.service.d/az-claude.conf'): 'guard.conf' for unit in DEPENDENTS},
    SYSTEM / (DNS + '.d/az-claude.conf'): 'kresd-private.conf',
    KNOT / 'claude-private.conf': 'claude-private.conf',
}


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def system(*args):
    run('systemctl', *args)


def write(path, text, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o755)
    with tempfile.NamedTemporaryFile('w', dir=path.parent, delete=False) as tmp:
        tmp.write(text)
    os.chmod(tmp.name, mode)
    os.replace(tmp.name, path)


def credentials():
    host = input('Адрес SOCKS5 (IPv4 или домен): ').strip()
    port = int(input('Порт: '))
    user = input('Логин: ')
    # Не допускаем открытый ввод при отсутствии терминала.
    with warnings.catch_warnings():
        warnings.simplefilter('error', getpass.GetPassWarning)
        password = getpass.getpass('Пароль: ')
    return outbound(host, port, user, password)


def saved_proxy():
    return json.loads(CONFIG.read_text())['outbounds'][0]


def selected():
    return set(CLIENTS.read_text().split()) if CLIENTS.exists() else set()


def choose():
    clients = peers()
    current = selected() & clients.keys()
    for name, addr in clients.items():
        print('[x]' if name in current else '[ ]', name, addr)
    while True:
        reply = input('Имена через пробел (Enter — сохранить, "-" — снять все): ').strip()
        names = current if not reply else set() if reply == '-' else set(reply.split())
        if names <= clients.keys():
            return names
        print('Неизвестный клиент:', ', '.join(sorted(names - clients.keys())))


def desktop_enabled():
    if not CONFIG.exists():
        return False
    return any(item.get('tag') == 'desktop' for item in json.loads(CONFIG.read_text())['inbounds'])


def datadog_blocked():
    if not CONFIG.exists():
        return False
    rules = json.loads(CONFIG.read_text())['route']['rules']
    return any(rule.get('action') == 'reject' and rule.get('domain') == list(DATADOG_US5)
               for rule in rules)


def render(proxy, text, desktop=None, block_datadog=None):
    if desktop is None:
        desktop = desktop_enabled()
    if block_datadog is None:
        block_datadog = datadog_blocked()
    config = configuration(proxy, domains(text), desktop, block_datadog)
    names = config['dns']['rules'][0]['domain_suffix']
    data = json.dumps(config, indent=2) + '\n'
    with tempfile.NamedTemporaryFile('w', suffix='.json', dir=STATE) as candidate:
        candidate.write(data)
        candidate.flush()
        run(BINARY, 'check', '-c', candidate.name)
    write(CONFIG, data)
    write(KNOT / 'claude-private.lua', policy(names), 0o644)
    write(DOMAINS, text)


def sync(names):
    clients = peers()
    names = names & clients.keys()
    rules = firewall([clients[name] for name in names], desktop_enabled())
    run('nft', '-c', '-f', '-', input=rules, text=True)
    write(GUARD, rules)
    system('reload-or-restart', FIREWALL)
    write(CLIENTS, ''.join(name + '\n' for name in sorted(names)))


def refresh():
    run(HERE.parent / 'client.sh', 'wg-refresh')
    print('Профили обновлены. Импортируйте изменённые профили заново.')


def enable(desktop=None):
    if not MANAGED.exists():
        if ((STATE.exists() and any(STATE.iterdir())) or CACHE.exists()
                or (KNOT / 'claude-private.lua').exists() or any(p.exists() for p in FILES)):
            raise ValueError('Найдена ручная установка. Сначала сохраните и перенесите её отдельно.')
        STATE.mkdir(mode=0o700, exist_ok=True)
        MANAGED.touch()
    STATE.chmod(0o700)
    proxy = saved_proxy() if CONFIG.exists() else credentials()
    names = choose()
    if not BINARY.exists():
        release.install()
    render(proxy, (DOMAINS if DOMAINS.exists() else HERE / 'domains.txt').read_text(), desktop)
    write(SCRIPT, (HERE / SCRIPT.name).read_text(), 0o700)
    for target, source in FILES.items():
        write(target, (HERE / source).read_text(), 0o644)
    CACHE.mkdir(mode=0o750, exist_ok=True)
    shutil.chown(CACHE, 'knot-resolver', 'knot-resolver')
    system('daemon-reload')
    sync(names)
    system('enable', *SERVICES)
    ENABLED.touch()
    system('restart', PROXY, DNS, GC)
    for unit in SERVICES:
        system('is-active', '--quiet', unit)
    refresh()


def disable():
    # Сначала закрываем listener. Guard снимается только после остановки.
    system('disable', '--now', DNS, GC, PROXY)
    for path in FILES:
        if path.name == 'az-claude.conf' and path.parent.name != DNS + '.d':
            path.unlink(missing_ok=True)
    system('daemon-reload')
    system('disable', '--now', FIREWALL)
    ENABLED.unlink(missing_ok=True)
    run(SCRIPT, 'remove')
    for path in FILES:
        path.unlink(missing_ok=True)
    (KNOT / 'claude-private.lua').unlink(missing_ok=True)
    system('daemon-reload')
    refresh()


def purge():
    if input('Удалить настройки, пароль, бинарник и кэш? [y/N]: ') != 'y':
        return
    if ENABLED.exists() or ((SYSTEM / FIREWALL).exists() and SCRIPT.exists()):
        disable()
    for folder in (CACHE, STATE):
        if folder.is_dir():
            shutil.rmtree(folder)


def edit():
    text = DOMAINS.read_text()
    print(text)
    print('Введите +домен или -домен. Enter применяет изменения.')
    while change := input('> ').strip():
        name = domains(change[1:])[0]
        if change.startswith('+'):
            text = text.rstrip() + '\n' + name + '\n'
        elif change.startswith('-'):
            text = ''.join(line for line in text.splitlines(True) if name not in domains_or_empty(line))
        else:
            raise ValueError('Нужен знак + или -')
    render(saved_proxy(), text)
    system('restart', PROXY, DNS)


def domains_or_empty(line):
    return domains(line) if line.partition('#')[0].strip() else []


def probe(location):
    proxy = saved_proxy()
    # Передаём URL и авторизацию curl через stdin, не через argv.
    user = quote(proxy['username'], safe='')
    password = quote(proxy['password'], safe='')
    url = f"socks5h://{user}:{password}@{proxy['server']}:{proxy['server_port']}"
    target = 'https://ipinfo.io/json' if location else 'https://example.com/'
    result = run('curl', '-q', '--config', '-', '--noproxy', '', '--max-time', '20',
                 '-fsS', target, input=f'proxy = "{url}"\n', text=True, stdout=subprocess.PIPE)
    if location:
        info = json.loads(result.stdout)
        print(info['ip'], info['country'])
    else:
        print('SOCKS5 доступен, HTTPS-запрос выполнен.')


def set_datadog_block(enabled):
    previous = datadog_blocked()
    proxy, text = saved_proxy(), DOMAINS.read_text()
    try:
        render(proxy, text, block_datadog=enabled)
        system('restart', PROXY, DNS)
    except (OSError, ValueError, subprocess.CalledProcessError):
        render(proxy, text, block_datadog=previous)
        system('restart', PROXY, DNS)
        raise
    print('Блокировка двух приёмников Datadog US5', 'включена' if enabled else 'отключена')
    print('Переподключите VPN и очистите кэш DNS на клиенте.')


def set_desktop(enabled):
    # При отключении сначала перекрываем доступ. При включении listener
    # остаётся на loopback, пока правила не разрешат DNAT.
    previous = desktop_enabled()
    try:
        render(saved_proxy(), DOMAINS.read_text(), enabled)
        sync(selected())
        system('restart', PROXY)
    except (OSError, ValueError, subprocess.CalledProcessError):
        render(saved_proxy(), DOMAINS.read_text(), previous)
        sync(selected())
        system('restart', PROXY)
        raise
    print('Вход Claude Desktop', 'включён (100.127.251.1:17891)' if enabled else 'отключён')


def menu():
    print('sing-box:', 'включён' if ENABLED.exists() else 'отключён')
    print('1 Включить / настроить    2 Отключить       3 Реквизиты SOCKS5\n'
          '4 Проверить SOCKS5        5 IP и страна     6 Домены\n'
          '7 Выбрать клиентов        8 Службы          9 Диагностика\n'
          '10 Обновить sing-box      11 Удалить        Enter Выход')
    if ENABLED.exists() and MANAGED.exists():
        print('12 Вход для Claude Desktop через VPN —', 'включён' if desktop_enabled() else 'отключён')
        print('13 Блокировка двух приёмников Datadog US5 —', 'включена' if datadog_blocked() else 'отключена')
    op = input('Выбор: ').strip()
    if not op:
        return
    if op == '1':
        enable()
    elif not MANAGED.exists():
        raise ValueError('Сначала включите sing-box')
    elif op == '11':
        purge()
    elif not ENABLED.exists():
        raise ValueError('Сначала включите sing-box')
    elif op == '2':
        disable()
    elif op == '3':
        render(credentials(), DOMAINS.read_text())
        system('restart', PROXY)
    elif op in ('4', '5'):
        probe(op == '5')
    elif op == '6':
        edit()
    elif op == '7':
        sync(choose())
        refresh()
    elif op == '8':
        system('--no-pager', 'status', *SERVICES)
    elif op == '9':
        run(BINARY, 'version')
        run(BINARY, 'check', '-c', CONFIG)
        run('nft', 'list', 'table', 'ip', 'az_claude_guard')
        run('journalctl', '--no-pager', '-n', '30', *['-u' + unit for unit in SERVICES])
    elif op == '12':
        print('Разрешает выбранным клиентам HTTP-прокси на порты 80/443 для любых сайтов.')
        choice = input('Включить вход для Claude Desktop? [y/n, Enter — оставить]: ').strip()
        if choice in ('y', 'n'):
            set_desktop(choice == 'y')
        elif choice:
            raise ValueError('Ожидается y или n')
    elif op == '13':
        print('Для всех приложений выбранных клиентов. При включении приоритет над списком доменов.')
        print(*DATADOG_US5, sep='\n')
        choice = input('Блокировать эти адреса? [y/n, Enter — оставить]: ').strip()
        if choice in ('y', 'n'):
            set_datadog_block(choice == 'y')
        elif choice:
            raise ValueError('Ожидается y или n')
    elif op == '10':
        release.install(latest=True)
        system('restart', PROXY)


def main(args):
    with open('/run/az-claude.lock', 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if args not in (['menu'], ['enable'], ['enable', 'y'], ['enable', 'n']) and not MANAGED.exists():
            raise ValueError('Установка не управляется AntiZapret')
        if args == ['menu']:
            menu()
        elif args in (['enable'], ['enable', 'y'], ['enable', 'n']):
            enable(None if len(args) == 1 else args[1] == 'y')
        elif args == ['disable'] and ENABLED.exists():
            disable()
        elif args == ['apply'] and ENABLED.exists():
            render(saved_proxy(), DOMAINS.read_text())
            system('restart', PROXY, DNS)
        elif args == ['sync'] and ENABLED.exists():
            sync(selected())
        elif len(args) == 2 and args[0] == 'forget' and MANAGED.exists():
            names = selected() - {args[1]}
            if ENABLED.exists():
                sync(names)
            else:
                write(CLIENTS, '\n'.join(sorted(names)) + '\n')
        elif len(args) == 2 and args[0] == 'assign' and ENABLED.exists():
            sync(selected() | {args[1]})
        else:
            raise ValueError('Проверьте команду и состояние sing-box')


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, subprocess.CalledProcessError, EOFError,
            getpass.GetPassWarning, KeyError) as error:
        sys.exit(f'sing-box: {error}')
