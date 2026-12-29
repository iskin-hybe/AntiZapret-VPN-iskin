"""Offline regression tests. Run python3 -B -m unittest discover -s tests."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
AZ = ROOT / 'setup/root/antizapret'
sys.path.insert(0, str(AZ / 'private-proxy'))
import manage
import release
import settings


class ConfigTest(unittest.TestCase):
    def test_domain_list(self):
        names = settings.domains(' # note\nExample.org.\nexample.ORG # duplicate\n')
        self.assertEqual(names, ['example.org'])
        self.assertIn("'example.org'", settings.policy(names))
        for bad in ['', 'a/b', 'user:pass', 'a;os.exit()', 'abc..org', '*.example.org']:
            with self.assertRaises(ValueError):
                settings.domains(bad)

    def test_datadog_receivers_only(self):
        names = settings.domains((settings.HERE / 'domains.txt').read_text())
        data = settings.configuration(settings.outbound('localhost', 1080, 'u', 'p'), names)
        for host in ('http-intake.logs.us5.datadoghq.com', 'browser-intake-us5-datadoghq.com'):
            self.assertIn(host, data['dns']['rules'][0]['domain_suffix'])
            self.assertIn(host, data['route']['rules'][1]['domain_suffix'])
            self.assertIn(repr(host), settings.policy(names))
            self.assertNotIn(host.split('.', 1)[1], names)
        self.assertNotIn('datadoghq.com', names)

    def test_no_direct_outbound(self):
        secret = 'a " # $ \\ ! : @ ь'
        proxy = settings.outbound('example.net', 1080, 'user', secret)
        names = settings.domains((settings.HERE / 'domains.txt').read_text())
        data = json.loads(json.dumps(settings.configuration(proxy, names)))
        self.assertEqual(data['outbounds'], [proxy])
        self.assertEqual(data['route']['final'], 'proxy')
        self.assertEqual(data['route']['rules'][-1]['action'], 'reject')
        self.assertEqual(data['dns']['rules'][0]['domain_suffix'], names)
        self.assertEqual(data['dns']['strategy'], 'ipv4_only')
        self.assertEqual(proxy['domain_resolver']['server'], 'local')
        self.assertNotIn('domain_resolver', settings.outbound('192.0.2.1', 1080, 'test', secret))

    def test_desktop_is_opt_in(self):
        proxy = settings.outbound('localhost', 1080, 'u', 'p')
        for enabled in (False, True):
            config = settings.configuration(proxy, ['claude.ai'], enabled)
            items = [i for i in config['inbounds'] if i['tag'] == 'desktop']
            self.assertEqual(len(items), int(enabled))
            self.assertEqual(config['outbounds'], [proxy])
            rules = [r for r in config['route']['rules'] if r.get('inbound') == 'desktop']
            guard = settings.firewall(['10.29.8.2'], enabled)
            active = [line for line in guard.splitlines() if not line.strip().startswith('#')]
            self.assertEqual(any('dnat to 127.6.6.7' in line for line in active), enabled)
            if enabled:
                self.assertEqual(items[0]['listen'], '127.6.6.7')
                self.assertEqual(items[0]['listen_port'], 17891)
                self.assertEqual(rules[-2]['port'], [80, 443])
                self.assertEqual(rules[-1]['action'], 'reject')
                self.assertTrue(all('ip saddr @private_clients' in line for line in active
                                    if '17891' in line and 'drop' not in line))
            else:
                self.assertFalse(rules)

    def test_failed_toggle_restores_previous_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            proxy = settings.outbound('localhost', 1080, 'u', 'p')
            with patch.multiple(manage, STATE=root, CONFIG=root / 'config.json', KNOT=root,
                                CLIENTS=root / 'clients.txt', DOMAINS=root / 'domains.txt',
                                GUARD=root / 'guard.nft'), patch.object(manage, 'run'), \
                 patch.object(manage, 'peers', return_value={'alice': '10.29.8.2'}), \
                 patch.object(manage, 'system') as system:
                manage.render(proxy, 'claude.ai')
                manage.sync({'alice'})
                previous = manage.GUARD.read_text()
                system.side_effect = [None, subprocess.CalledProcessError(1, 'restart'), None, None]
                with self.assertRaises(subprocess.CalledProcessError):
                    manage.set_desktop(True)
                self.assertFalse(manage.desktop_enabled())
                self.assertEqual(manage.GUARD.read_text(), previous)
                self.assertEqual(manage.saved_proxy(), proxy)

    def test_datadog_filter_preserves_domain_edits(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            proxy = settings.outbound('localhost', 1080, 'u', 'p')
            with patch.multiple(manage, STATE=root, CONFIG=root / 'config.json', KNOT=root,
                                DOMAINS=root / 'domains.txt'), patch.object(manage, 'run'), \
                 patch.object(manage, 'system') as system, patch('builtins.print'):
                manage.render(proxy, 'claude.ai', desktop=True)
                self.assertFalse(manage.datadog_blocked())
                manage.set_datadog_block(True)
                manage.render(proxy, 'claude.ai\nexample.org')
                self.assertTrue(manage.datadog_blocked())
                config = json.loads(manage.CONFIG.read_text())
                self.assertEqual(config['route']['rules'][1],
                                 {'domain': list(settings.DATADOG_US5), 'action': 'reject'})
                for host in settings.DATADOG_US5:
                    self.assertIn(host, config['dns']['rules'][0]['domain_suffix'])
                    self.assertIn(host, (root / 'claude-private.lua').read_text())
                    self.assertNotIn(host, manage.DOMAINS.read_text())
                system.side_effect = [subprocess.CalledProcessError(1, 'restart'), None]
                with self.assertRaises(subprocess.CalledProcessError):
                    manage.set_datadog_block(False)
                self.assertTrue(manage.datadog_blocked())
                system.side_effect = None
                manage.set_datadog_block(False)
                self.assertFalse(manage.datadog_blocked())
                self.assertTrue(manage.desktop_enabled())
                self.assertEqual(manage.saved_proxy(), proxy)
                self.assertEqual(manage.DOMAINS.read_text(), 'claude.ai\nexample.org')
                self.assertNotIn('datadoghq', manage.CONFIG.read_text())
                self.assertNotIn('datadoghq', (root / 'claude-private.lua').read_text())

    def test_bad_digest_preserves_binary(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / 'sing-box'
            binary.write_text('previous')
            def corrupt(args, **kwargs):
                Path(args[-1]).write_bytes(b'wrong')
            with patch.object(release, 'STATE', Path(tmp)), patch.object(release, 'BINARY', binary), \
                 patch.object(subprocess, 'check_output', return_value='arm64'), \
                 patch.object(subprocess, 'run', side_effect=corrupt):
                with self.assertRaisesRegex(ValueError, 'SHA-256'):
                    release.install()
            self.assertEqual(binary.read_text(), 'previous')

    def test_config_modes_and_invalid_update(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config = root / 'config.json'
            proxy = settings.outbound('localhost', 1080, 'user', 'test')
            with patch.multiple(manage, STATE=root, CONFIG=config, KNOT=root, DOMAINS=root / 'domains.txt'), \
                 patch.object(manage, 'run') as check:
                manage.render(proxy, 'example.org')
                self.assertEqual(config.stat().st_mode & 0o777, 0o600)
                self.assertEqual(manage.saved_proxy(), proxy)
                check.side_effect = subprocess.CalledProcessError(1, 'check')
                with self.assertRaises(subprocess.CalledProcessError):
                    manage.render(proxy, 'new.example')
                self.assertEqual((root / 'domains.txt').read_text(), 'example.org')
                self.assertNotIn('new.example', config.read_text())


class Profiles(unittest.TestCase):
    def test_real_generator(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            az, wg, state = root / 'az', root / 'wg', root / 'proxy'
            state.mkdir()
            wg.mkdir()
            for variant in ('wireguard', 'amneziawg'):
                for mode in ('antizapret', 'vpn'):
                    (az / 'client' / variant / mode).mkdir(parents=True)
            script = (AZ / 'client.sh').read_text()
            for src, dst in [('/root/antizapret', az), ('/root/claude-proxy', state),
                             ('/etc/wireguard', wg)]:
                script = script.replace(src, str(dst))
            (az / 'client.sh').write_text(script)
            (wg / 'templates').symlink_to(ROOT / 'setup/etc/wireguard/templates')
            (wg / 'key').write_text('PUBLIC_KEY=fixture')
            (wg / 'ips').write_text(', 198.18.0.0/15')
            (state / 'clients.txt').write_text('alice\n')
            for prefix, enabled, host in [(10, False, 'one'), (10, True, 'two'), (172, True, 'three')]:
                if enabled:
                    (state / 'enabled').touch()
                (az / 'setup').write_text(f'DEFAULT_IP={host}.example\n')
                for mode, subnet in [('antizapret', 29), ('vpn', 28)]:
                    blocks = [f'# Client = {name}\n# PrivateKey = fixture\n[Peer]\nPublicKey = fixture\n'
                              f'PresharedKey = fixture\nAllowedIPs = {prefix}.{subnet}.8.{idx}/32\n'
                              for idx, name in enumerate(['alice', 'bob'], start=12)]
                    (wg / (mode + '.conf')).write_text('\n'.join(blocks))
                with patch.object(settings, 'WG', wg / 'antizapret.conf'):
                    self.assertEqual(settings.peers()['alice'], f'{prefix}.29.8.12')
                subprocess.run(['bash', az / 'client.sh', 'wg-refresh'], check=True, stdout=subprocess.PIPE)
                files = list((az / 'client').rglob(f'*{host}.example*.conf'))
                self.assertEqual(len(files), 8)
                for path in files:
                    private = enabled and path.parent.name == 'antizapret' and 'alice' in path.name
                    for route in ['100.127.251.0/25', '100.127.251.128/25']:
                        self.assertEqual(path.read_text().count(route), int(private))
                self.assertNotIn('100.127.251.', (wg / 'ips').read_text())
