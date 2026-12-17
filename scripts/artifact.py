"""独立的版本与制品契约；只依赖 Python 标准库和 Git。"""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

VERSION = r'(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)'


def git(*args):
    return subprocess.check_output(['git', *args], text=True).strip()


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def semver(value):
    require(re.fullmatch(VERSION, value), '版本必须为 X.Y.Z')
    return tuple(map(int, value.split('.')))


def bump(current, messages):
    major, minor, patch = semver(current)
    if re.search(r'^(?:\w+(?:\([^\n)]*\))?!:|BREAKING[ -]CHANGE:)', messages, re.M):
        return f'{major+1}.0.0'
    if re.search(r'^feat(?:\([^\n)]*\))?:', messages, re.M):
        return f'{major}.{minor+1}.0'
    if re.search(r'^(?:fix|perf)(?:\([^\n)]*\))?:', messages, re.M):
        return f'{major}.{minor}.{patch+1}'
    return current


def version(base, advance=False):
    semver(base)
    tags = git('tag', '--merged', 'HEAD').splitlines()
    last = max((t[1:] for t in tags if re.fullmatch('v'+VERSION, t)), key=semver, default=None)
    if not last or not advance:
        return last or base
    return bump(last, git('log', '--no-merges', '--format=%B', f'v{last}..HEAD'))


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def artifact(action, file, number, head, identity, expected=None):
    semver(number)
    path = Path(file)
    manifest = path.parent / 'manifest.json'
    checksum = path.with_suffix('.dmg.sha256')
    require(path.is_file() and not path.is_symlink() and path.name.endswith('-'+number+'.dmg'), '缺少对应版本的 DMG')
    require(git('rev-parse', '--is-shallow-repository') == 'false', '构建号需要完整 Git 历史')
    require(head == git('rev-parse', 'HEAD') and not git('status', '--porcelain'), '提交不匹配或工作区不干净')
    sha = digest(path)
    data = dict(version=number, build=git('rev-list', '--count', head), commit=head,
                file=path.name, sha256=sha, identity=identity, accepted=True)
    line = f'{sha}  {path.name}\n'
    if action == 'record':
        require(expected == sha, '验收期间 DMG 已改变')
        for dest, text in [(checksum, line), (manifest, json.dumps(data, indent=2)+'\n')]:
            with tempfile.NamedTemporaryFile('w', dir=path.parent, delete=False) as stream:
                stream.write(text)
            os.replace(stream.name, dest)
    else:
        require(action == 'verify' and manifest.is_file() and checksum.is_file()
                and not manifest.is_symlink() and not checksum.is_symlink()
                and json.loads(manifest.read_text()) == data and checksum.read_text() == line,
                '缺少验收记录或制品已变化，请重新验收')
    return checksum


if __name__ == '__main__':
    action, *args = sys.argv[1:]
    if action in ('current', 'next'):
        print(version(args[0], action == 'next'))
    elif action == 'sha':
        print(digest(Path(args[0])))
    else:
        artifact(action, *args)
