"""Network assertions for the disposable VM. See tests/private-vm.sh."""
import socket
import struct
import sys
from pathlib import Path


def dns(name, private=True, tcp=False, kind=1):
    q = b''.join(bytes([len(s)]) + s.encode() for s in name.split('.')) + b'\0'
    packet = struct.pack('!HHHHHH', 42, 256, 1, 0, 0, 0) + q + struct.pack('!HH', kind, 1)
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM) as s:
        s.settimeout(8)
        s.bind(('10.29.8.2' if private else '10.29.8.3', 0))
        s.connect(('10.29.8.1', 53))
        if tcp:
            s.sendall(len(packet).to_bytes(2, 'big') + packet)
            data = s.recv(int.from_bytes(s.recv(2), 'big'), socket.MSG_WAITALL)
        else:
            s.send(packet)
            data = s.recv(4096)
    assert data[:2] == b'\0*', data
    if data[3] & 15 or data[6:8] == b'\0\0':
        return None
    if kind == 28:
        return socket.inet_ntop(socket.AF_INET6, data[-16:])
    return socket.inet_ntoa(data[-4:])


CORE = ('claude.ai', 'api.anthropic.com', 'downloads.claude.ai', 'auth.claude.com',
        'mcp-proxy.anthropic.com')
DATADOG = ('http-intake.logs.us5.datadoghq.com', 'browser-intake-us5-datadoghq.com')
SOCKS_TARGETS = CORE + DATADOG


DESKTOP = ('100.127.251.1', 17891)
BROWSER_SITE = 'accounts.spotify.com'


def connect_through_desktop(host, port=443):
    with socket.create_connection(DESKTOP, timeout=4) as sock:
        target = f'{host}:{port}'
        sock.sendall(f'CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n\r\n'.encode())
        f = sock.makefile('rb')
        if b' 200 ' not in f.readline(4096):
            return False
        while f.readline(4096) not in (b'\r\n', b''):
            pass
        sock.sendall(b'ping')
        return f.read(4) == b'pong'


def no_desktop_access(source):
    with socket.socket() as sock:
        sock.bind((source, 0))
        sock.settimeout(1)
        assert sock.connect_ex(DESKTOP) != 0, 'unexpected TCP access to desktop proxy'


def server(filtered=False):
    with socket.create_server(('127.0.0.1', 1080)) as listener:
        listener.settimeout(60)
        allowed = CORE if filtered else SOCKS_TARGETS
        for host in (*allowed, *allowed, BROWSER_SITE):
            s, _ = listener.accept()
            with s:
                s.settimeout(5)
                f = s.makefile('rb')
                assert f.read(1) == b'\x05'
                assert 2 in f.read(f.read(1)[0])
                s.sendall(b'\x05\x02')
                assert f.read(1) == b'\x01'
                assert f.read(f.read(1)[0]) == b'user'
                assert f.read(f.read(1)[0]) == b'test'
                s.sendall(b'\x01\x00')
                assert f.read(4) == b'\x05\x01\x00\x03'
                assert f.read(f.read(1)[0]) == host.encode()
                assert f.read(2) == b'\x01\xbb'
                s.sendall(b'\x05\0\0\x01' + bytes(6))
                assert f.read(4) == b'ping'
                s.sendall(b'pong')
                print('Authenticated SOCKS5 domain OK', host, flush=True)


def request(ip, port=443):
    with socket.create_connection((ip, port), timeout=3) as s:
        s.sendall(b'ping')
        return s.recv(4)


def blocked(ip):
    try:
        assert not request(ip)
    except OSError:
        pass


def client(filtered=False):
    names = Path('/root/claude-proxy/domains.txt').read_text().split() + [
        'api.anthropic.com', 'js.hcaptcha.com', 'api.hcaptcha.com',
        *[s + '.withpersona.com' for s in ('app', 'cdn', 'docs', 'inquiry', 'miniapp',
          'sdk', 'status', 't', 'webrtc-consumer', 'webrtc-stun')]]
    for tcp in (False, True):
        for name in names:
            address = dns(name, tcp=tcp)
            assert address and address.startswith('100.127.251.'), (name, address)
            assert dns(name, private=False, tcp=tcp) == '192.0.2.123'
        for other in ('other.example', 'api.us5.datadoghq.com', 'other-datadoghq.com'):
            assert dns(other, tcp=tcp) == '192.0.2.123'
        assert dns('claude.ai', tcp=tcp, kind=28) in (None, '::')
        for qtype in (64, 65):
            assert not dns('claude.ai', tcp=tcp, kind=qtype)
    print('Private and public TCP/UDP DNS OK', flush=True)
    # Проверяем отказ при работающем SOCKS5. Любая утечка в SOCKS5
    # приведёт к несовпадению ожидаемого домена на стороне server().
    if filtered:
        for host in DATADOG:
            blocked(dns(host))
            try:
                assert not connect_through_desktop(host)
            except OSError:
                pass
    allowed = CORE if filtered else SOCKS_TARGETS
    for host in allowed:
        assert request(dns(host)) == b'pong'
    for host in allowed:
        assert connect_through_desktop(host)
    print('Transparent and CONNECT OK, Datadog blocked:', filtered, flush=True)
    no_desktop_access('10.29.8.3')
    # При нарушении ограничений лишний запрос сломает и проверку SOCKS5.
    for host, port in [('claude.ai', 8080), ('localhost', 443), ('127.0.0.1', 443)]:
        try:
            assert not connect_through_desktop(host, port)
        except OSError:
            pass
    assert connect_through_desktop(BROWSER_SITE)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
        udp.sendto(b'udp', (dns('claude.ai'), 443))
    with socket.socket() as other:
        other.bind(('10.29.8.3', 0))
        other.settimeout(1)
        assert other.connect_ex((dns('claude.ai'), 443)) != 0
    try:
        socket.create_connection(('10.29.8.1', 12345), timeout=1)
    except OSError:
        return
    raise AssertionError('direct access to redirect port')


if __name__ == '__main__':
    mode = sys.argv[1]
    if mode in ('server', 'server-filtered'):
        server(mode == 'server-filtered')
    elif mode in ('client', 'client-filtered'):
        client(mode == 'client-filtered')
    elif mode == 'closed':
        no_desktop_access('10.29.8.2')
    elif mode == 'failed':
        try:
            assert not connect_through_desktop(BROWSER_SITE)
        except OSError:
            pass
        blocked(dns('api.anthropic.com'))
    elif mode == 'stopped':
        try:
            assert dns('uncached.claude.ai') is None
        except TimeoutError:
            pass
        assert dns('uncached.claude.ai', private=False) == '192.0.2.123'
