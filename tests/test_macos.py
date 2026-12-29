"""Offline fixtures for the macOS launch checks and local diagnostics."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

MAC = Path(__file__).resolve().parents[1] / 'macos'


class MacTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='home test ')
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)

    def test_trace_redacts_and_compares(self):
        machine = 'a01c' * 16
        user = '0b2d' * 16
        for name, value in [('.claude.json', user), ('.claude/backups/.claude.json.backup.123', '5'*64),
                            ('.claude/telemetry/events.json', user)]:
            path = self.home / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps({'machineId': machine, 'userId': value}))
        (self.home / '.claude/telemetry/link.json').symlink_to(self.home / '.claude.json')
        source = (MAC / 'Claude-ID-Trace.command').read_text().split("<<'PERL'\n")[1].split('\nPERL\n')[0]
        result = subprocess.check_output(['perl', '-'], input=source, text=True, env={'HOME': str(self.home)})
        self.assertIn('Копии Claude Code | 1 | 0 | 1 | 1', result)
        self.assertIn('Телеметрия Code | 1 | 1 | 1 | 1', result)
        self.assertIn('Точное совпадение двух ID — нет', result)
        for secret in [machine, user, 'events.json', str(self.home)]:
            self.assertNotIn(secret, result)

    def launcher(self, mode, scenario='ok'):
        source = (MAC / 'Claude-VPN.command').read_text()
        # Replace macOS tools with shell functions. No real network or GUI access.
        for tool in ('route', 'pgrep', 'open', 'osacompile', 'codesign', 'dscacheutil', 'curl'):
            source = source.replace('/usr/bin/' + tool, 'mock_' + tool).replace('/sbin/' + tool, 'mock_' + tool)
        source = source.replace('/Applications/Claude.app', '/Applications/Fixture.app')
        source = source.replace('app=/Applications/Fixture.app', 'app="$HOME/Applications/Fixture.app"')
        source = source.replace('$EUID -ne 0', '1 -ne 0')
        mocks = r"""
uname() { echo Darwin; }
mock_route() {
    if [[ "$3" == -inet6 ]]; then [[ "$CASE" == ipv6 ]]; return; fi
    if [[ "$CASE" == reject ]]; then echo 'flags: <UP,REJECT>'; fi
    if [[ "$CASE" == missing ]]; then return 1; fi
    if [[ "$CASE" == split && "$4" == *.129 ]]; then echo 'interface: utun3'; return; fi
    if [[ "$CASE" == lost && -e "$HOME/probe" ]]; then echo 'interface: en0'; return; fi
    echo 'interface: utun4'
}
mock_dscacheutil() {
    [[ "$CASE" == empty ]] && return 0
    if [[ "$CASE" == stray && "$5" == browser-intake-us5-datadoghq.com ]]; then
        echo 'ip_address: 192.0.2.2'
        return
    fi
    echo 'ipv6_address: 2001:db8::1'
    echo 'ip_address: 100.127.251.20'
    if [[ "$CASE" == mixed && "$5" == api.anthropic.com ]]; then echo 'ip_address: 192.0.2.1'; fi
}
mock_curl() {
    echo "$*" >> "$HOME/probe"
    case "$CASE" in
        dead) return 7 ;;
        direct) echo '000 200' ;;
        *) if [[ "$*" == *ipinfo.io* ]]; then echo FR; else echo '200 403'; fi ;;
    esac
}
mock_pgrep() {
    if [[ "$CASE" == running || ( "$CASE" == race && -e "$HOME/probe" ) ]]; then return 0; fi
    return 1
}
mock_open() { printf '%s\n' "$@" > "$HOME/launched"; }
mock_osacompile() { mkdir -p "$2/Contents/Resources"; cat > "$2/test.applescript"; }
mock_codesign() { return 0; }
"""
        path = self.home / 'launch.command'
        path.write_text(mocks + source)
        (self.home / 'Applications/Fixture.app').mkdir(parents=True, exist_ok=True)
        return subprocess.run(['bash', str(path), mode], env={'HOME': str(self.home), 'CASE': scenario},
                              capture_output=True, text=True)

    def test_refuse_launch(self):
        for case in ('missing', 'split', 'reject', 'lost', 'mixed', 'empty', 'ipv6', 'dead', 'direct', 'running', 'race'):
            with self.subTest(case=case):
                (self.home / 'probe').unlink(missing_ok=True)
                (self.home / "launched").unlink(missing_ok=True)
                result = self.launcher('--launch', case)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.home / 'launched').exists())

    def test_launch(self):
        result = self.launcher('--launch')
        self.assertEqual(result.returncode, 0, result.stderr)
        args = (self.home / 'launched').read_text().splitlines()
        for arg in ('--disable-quic', 'DISABLE_TELEMETRY=1', 'DISABLE_ERROR_REPORTING=1',
                    '--proxy-server=http://100.127.251.1:17891', 'HTTPS_PROXY=http://100.127.251.1:17891'):
            self.assertIn(arg, args)
        probe = (self.home / 'probe').read_text()
        self.assertIn('--interface utun4', probe)
        self.assertIn('--proxy http://100.127.251.1:17891', probe)
        self.assertNotIn('ipinfo', probe)
        self.assertNotIn('CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1', args)

    def test_private_install_and_launch(self):
        result = self.launcher('--install-private')
        self.assertEqual(result.returncode, 0, result.stderr)
        installer = self.home / 'Applications/Claude VPN.app/test.applescript'
        self.assertIn(' --launch-private"', installer.read_text())
        result = self.launcher('--launch-private')
        self.assertEqual(result.returncode, 0, result.stderr)
        args = (self.home / 'launched').read_text().splitlines()
        for arg in ('CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1', 'DISABLE_TELEMETRY=1',
                    'DISABLE_ERROR_REPORTING=1', 'https_proxy=http://100.127.251.1:17891',
                    'http_proxy=http://100.127.251.1:17891'):
            self.assertIn(arg, args)
        self.assertNotIn('datadog', (self.home / 'probe').read_text())
        self.assertFalse((self.home / '.claude').exists())

    def test_private_refuses_outside_datadog_address(self):
        result = self.launcher('--launch-private', 'stray')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('browser-intake-us5-datadoghq.com', result.stderr)
        self.assertFalse((self.home / 'launched').exists())
        self.assertFalse((self.home / 'probe').exists())

    def test_channel_check(self):
        result = self.launcher('--check-routes')
        self.assertEqual(result.returncode, 0, result.stderr)
        requests = (self.home / 'probe').read_text().splitlines()
        self.assertEqual(len(requests), 5)
        for req in requests:
            self.assertIn('--proxy http://100.127.251.1:17891', req)
            self.assertIn('--head', req)
            self.assertNotIn('datadog', req)
        self.assertIn('browser-intake-us5-datadoghq.com', result.stdout)
        for case in ('dead', 'lost', 'stray', 'mixed', 'direct'):
            self.assertNotEqual(self.launcher('--check-routes', case).returncode, 0)
        self.assertFalse((self.home / 'launched').exists())

    def test_country_and_check_never_launch(self):
        self.assertEqual(self.launcher('--check').returncode, 0)
        self.assertIn('FR', self.launcher('--country').stdout)
        self.assertFalse((self.home / 'launched').exists())

    def test_install_preserves_existing_app(self):
        result = self.launcher('--install')
        self.assertEqual(result.returncode, 0, result.stderr)
        path = self.home / 'Applications/Claude VPN.app/Contents/Resources/launcher.sh'
        self.assertEqual(path.read_bytes(), (self.home / 'launch.command').read_bytes())
        path.write_text('existing')
        self.assertNotEqual(self.launcher('--install').returncode, 0)
        self.assertEqual(path.read_text(), 'existing')
