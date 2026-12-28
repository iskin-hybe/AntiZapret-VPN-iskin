"""Install a verified official Linux binary without extracting other files."""
import hashlib
import json
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
from pathlib import Path

from settings import BINARY, CONFIG, HERE, STATE

VERSION = '1.14.4'
ARCH = {'armhf': 'armv7', 'armel': 'armv5', 'i386': '386', 'ppc64el': 'ppc64le',
        'mipsel': 'mipsle', 'mips64el': 'mips64le'}
CURL = ['curl', '-q', '--proto', '=https', '--proto-redir', '=https', '-fsSL',
        '--retry', '2', '--connect-timeout', '15', '--max-time', '300']


def install(latest=False):
    deb = subprocess.check_output(['dpkg', '--print-architecture'], text=True).strip()
    arch = ARCH.get(deb, deb)
    digests = json.loads((HERE / 'sha256.json').read_text())
    if arch not in digests:
        raise ValueError('Нет проверенной сборки sing-box для ' + deb)
    version = VERSION
    if latest:
        info = json.loads(subprocess.check_output(
            CURL + ['https://api.github.com/repos/SagerNet/sing-box/releases/latest']))
        version = info['tag_name'].removeprefix('v')
        if not re.fullmatch(r'\d+\.\d+\.\d+', version) or info['prerelease'] or info['draft']:
            raise ValueError('Нет стабильного релиза')
    stem = f'sing-box-{version}-linux-{arch}'
    name = stem + '.tar.gz'
    digest = digests[arch]
    if version != VERSION:
        digest = next((a['digest'].removeprefix('sha256:') for a in info['assets']
                       if a['name'] == name and a.get('digest')), None)
        if not digest:
            raise ValueError('Нет SHA-256 в метаданных релиза')
    url = f'https://github.com/SagerNet/sing-box/releases/download/v{version}/{name}'
    with tempfile.TemporaryDirectory(dir=STATE) as folder:
        archive = Path(folder) / name
        subprocess.run(CURL + [url, '-o', archive], check=True)
        with archive.open('rb') as f:
            if hashlib.file_digest(f, 'sha256').hexdigest() != digest:
                raise ValueError('Ошибка SHA-256 ' + name)
        binary = Path(folder) / 'sing-box'
        with tarfile.open(archive, 'r:gz') as tar:
            member = tar.getmember(stem + '/sing-box')
            if not member.isfile():
                raise ValueError('Некорректный архив')
            with binary.open('wb') as out:
                shutil.copyfileobj(tar.extractfile(member), out)
        binary.chmod(0o700)
        subprocess.run([binary, 'version'], check=True)
        if CONFIG.exists():
            subprocess.run([binary, 'check', '-c', CONFIG], check=True)
        os.replace(binary, BINARY)
