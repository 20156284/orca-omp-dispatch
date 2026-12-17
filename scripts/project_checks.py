"""識別專案、判定直接依賴與合併影響。只讀取候選檔案，不負責派工。"""
import json
import os
from fnmatch import fnmatch
import posixpath
import re
import sys
from pathlib import Path


def stack(root):
    root = Path(root)
    pub = root / 'pubspec.yaml'
    try:
        if pub.is_file() and re.search(r'(?m)^flutter\s*:|^[ \t]+sdk:\s*["\']?flutter["\']?\s*(?:#.*)?$',
                                       pub.read_text()):
            return 'flutter'
        manifest = json.loads((root / 'package.json').read_text())
    except (OSError, ValueError):
        return 'generic'
    if not isinstance(manifest, dict):
        return 'generic'
    names = {name for group in ('dependencies', 'devDependencies', 'peerDependencies')
             if isinstance(manifest.get(group), dict) for name, spec in manifest[group].items()
             if isinstance(spec, str) and spec.strip()}
    frameworks = names & {'vue', 'react'}
    return next(iter(frameworks)) if len(frameworks) == 1 else 'generic'


MANIFESTS = {'pubspec.yaml', 'package.json'}
VERSION = re.compile(r'[0-9]+\.[0-9]+\.[0-9]+(?:-[\w.-]+)?(?:\+[\w.-]+)?')


PREPARATION = re.compile(r'(?m)^- 依[賴赖][準准][備备][:：][ \t]*(.*)$')


def defer_dependencies(ticket):
    """僅靜態單可延後安裝。送驗前另從 Git 確認實際變動只含版本。"""
    if ticket.verify or ticket.onsite != 'never' or len(ticket.files) != 1 or ticket.files[0] not in MANIFESTS:
        return False
    text = ticket.path.read_text().split('\n## 第 ', 1)[0]
    policy = PREPARATION.findall(text)
    if policy:
        return len(policy) == 1 and policy[0].strip() == '禁止'
    # 既有工單的限制仍生效，以後由共用欄位決定。
    return bool(ticket.files[0] == 'pubspec.yaml' and re.search(r'版本[號号]|version\b', text)
                and re.search(r'(?:不得|不可|禁止|不)\s*(?:跑|執行|执行)?\s*`?(?:flutter\s+)?pub\s+get\b', text))


def _unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError('重複的 JSON 欄位')
    return result


def _metadata(name, text):
    if name == 'package.json':
        data = json.loads(text, object_pairs_hook=_unique)
        version = data.pop('version') if isinstance(data, dict) else None
        return version, json.dumps(data, sort_keys=True, allow_nan=False)
    keys = re.findall(r'''(?m)^["']?([\w.-]+)["']?[ \t]*:''', text)
    match = re.search(r'(?m)^version:[ \t]*([^ \t\n]+)[ \t]*$', text)
    if not match or len(keys) != len(set(keys)):
        raise ValueError('無法確認 pubspec.yaml 的唯一版本')
    return match[1], text[:match.start(1)] + text[match.end(1):]


def metadata_only(slot):
    """只接受單一現存一般檔的頂層 version 修改，拒絕權限變動、重複鍵與夾帶依賴。"""
    base = slot.git('merge-base', 'main', 'HEAD').stdout.strip()
    diff = slot.git('diff', '--raw', '--no-renames', base, 'HEAD').stdout
    change = re.fullmatch(r':(100644|100755) \1 [0-9a-f]+ [0-9a-f]+ M\t([^\n]+)\n', diff)
    if not change or change[2] not in MANIFESTS:
        return False
    name = change[2]
    try:
        before, after = (_metadata(name, slot.git('show', rev + ':' + name).stdout) for rev in (base, 'HEAD'))
    except (ValueError, KeyError):
        return False
    return (before[1] == after[1] and before[0] != after[0]
            and all(isinstance(value, str) and VERSION.fullmatch(value) for value in (before[0], after[0])))


MODULES = {'.js', '.jsx', '.ts', '.tsx', '.vue', '.cjs', '.mjs', '.cts', '.mts'}
CONFIG = {'package.json', 'package-lock.json', 'yarn.lock', 'pnpm-lock.yaml', 'bun.lock', 'bun.lockb'}
IMPORT = re.compile(r'''(?:\b(?:import|from)\s*|\b(?:require|import)\s*\(\s*|\bsrc\s*=\s*)["']([^"']+)["']''')
DYNAMIC = re.compile(r'''\b(?:require|import)\s*\((?!\s*["'][^"']+["']\s*[,\)])''')


def _references(root, source, targets):
    """只與候選檔比對，檔案已刪除仍可命中。讀不到或動態載入時保守重驗。"""
    if not targets or Path(source).suffix not in MODULES:
        return set()

    def uncertain():
        return {name for name in targets if Path(name).suffix in MODULES | {'.json', '.css', '.scss', '.less'}}

    path = root / source
    try:
        if path.resolve() != path or not path.is_relative_to(root) or not path.is_file():
            return uncertain()
        text = path.read_text()
    except (OSError, ValueError, RuntimeError):
        return uncertain()
    if DYNAMIC.search(text):
        return uncertain()
    paths = set()
    for ref in IMPORT.findall(text):
        ref = ref.split('?', 1)[0]
        if ref.startswith(('./', '../')):
            paths.add(posixpath.normpath(posixpath.join(posixpath.dirname(source), ref)))
        elif ref.startswith(('@/', '~/')):
            paths.update(('src/' + ref[2:], ref[2:]))
    matched = targets & paths
    for name in targets - matched:
        stem, suffix = posixpath.splitext(name)
        if suffix in MODULES and (stem in paths or stem.endswith('/index') and stem[:-6] in paths
                                  or suffix in ('.ts', '.tsx') and stem + '.js' in paths):
            matched.add(name)
    return matched


def related_files(root, mine, incoming):
    """JS/TS/Vue 雙向直接引用及該套件的共用設定，回傳需複驗的併入檔。"""
    root = Path(root).resolve()
    mine = set(mine)
    changed = set(incoming) - mine
    if not mine or not changed:
        return set()
    related = set()
    for name in changed:
        path = Path(name)
        if path.name in CONFIG or path.match('tsconfig*.json'):
            if any(path.parent in Path(f).parents and Path(f).suffix in MODULES for f in mine):
                related.add(name)
    for name in mine:
        related.update(_references(root, name, changed - related))
    for name in changed - related:
        if _references(root, name, mine):
            related.add(name)
    return related


DART_IMPORT = re.compile(r'''(?m)^\s*(?:import|export|part)\s+['"]([^'"]+)['"]''')
# 依赖档：并进来的改动没动到实际依赖和验收入口就不算和在途的单有关
DEPS = {'pubspec.yaml', 'pubspec.lock'}
# 僅在派工自己執行 pub get 的前後保護這些既有生成檔。施工與審查仍照常檢查清單。
REGISTRANTS = {'macos/Flutter/GeneratedPluginRegistrant.swift': b'Generated file. Do not edit.'}
for platform in ('linux', 'windows'):
    REGISTRANTS[f'{platform}/flutter/generated_plugin_registrant.cc'] = b'Generated file. Do not edit.'
    REGISTRANTS[f'{platform}/flutter/generated_plugins.cmake'] = b'Generated file, do not edit.'


def registrants(root):
    originals = {}
    for name, marker in REGISTRANTS.items():
        path = root / name
        if path.is_file() and path.resolve() == path.absolute():
            data = path.read_bytes()
            if marker in data[:128]:
                originals[path] = data
    return originals


def flutter(slot):
    sdk = slot.path / '.fvm/flutter_sdk/bin/flutter'
    return str(sdk) if sdk.exists() else 'flutter'


def imports(root, name, package):
    """这个 dart 文件直接引用的仓内文件（相对仓根）。"""
    path = root / name
    if path.suffix != '.dart' or not path.is_file():
        return set()
    found = set()
    for target in DART_IMPORT.findall(path.read_text(errors='replace')):
        if package and target.startswith(f'package:{package}/'):
            found.add('lib/' + target.split('/', 1)[1])
        elif ':' not in target:
            found.add(os.path.normpath(Path(name).parent / target))
    return found


def resolved(lock):
    """pubspec.lock 里各套件解析出的版本和来源，{套件: 内容}；dependency 一行只说谁要它，不算。"""
    body = lock.split('\npackages:\n', 1)[-1].split('\nsdks:\n', 1)[0] + '\n'
    return {name: re.sub(r'(?m)^    dependency: .*\n', '', block) for name, block in re.findall(r'(?m)^  (\S+):\n((?:    .*\n)+)', body)}


def dev_only(old, new):
    """pubspec.yaml 两个版本除了 dev_dependencies 一段以外是不是一样。"""
    rest = lambda text: re.sub(r'(?m)^dev_dependencies:.*\n(?:(?:[ \t#].*)?\n)*', '', text + '\n')
    return rest(old) == rest(new)


def dart_dependencies_changed(slot, old):
    """old 之后并进来的 pubspec 改动有没有动到实际依赖或验收入口。只改 dev_dependencies、原有套件解析出的版本都没变、
    增减的套件 lib/ 和 tool/（验收入口）都没引用，才算没动到；核不出来的一律当动到。"""
    show = lambda name: [slot.git('show', f'{rev}:{name}', ok=(0, 128)).stdout for rev in (old, 'HEAD')]
    before, after = map(resolved, show('pubspec.lock'))
    if (not before or not after or not dev_only(*show('pubspec.yaml'))
            or any(after.get(name, block) != block for name, block in before.items())):
        return True
    moved = sorted(set(before) ^ set(after))
    return bool(moved) and bool(slot.git('grep', '-lE', 'package:(' + '|'.join(map(re.escape, moved)) + ')/', 'HEAD', '--', 'lib', 'tool',
                                         ok=(0, 1)).stdout)

def incoming_changes(files, slot, old, shared):
    """old 之后并进来的主线改动里和这张单有关的文件：同一个文件、和本单的 dart 文件互相直接引用的、全仓共用的设定。
    依赖档的改动没动到实际依赖和验收入口就不算共用设定有变。"""
    incoming = slot.git('diff', '--name-only', old, 'HEAD').stdout.split('\n')[:-1]
    pubspec = slot.path / 'pubspec.yaml'
    package = (re.search(r'(?m)^name:\s*(\S+)', pubspec.read_text()) or [None, None])[1] if pubspec.is_file() else None
    mine = set(files)
    used = set().union(*(imports(slot.path, name, package) for name in mine))
    used.update(related_files(slot.path, mine, incoming))
    calm = DEPS if DEPS & set(incoming) and not dart_dependencies_changed(slot, old) else set()
    return sorted(name for name in incoming if name in mine | used or imports(slot.path, name, package) & mine
                  or name not in calm and any(fnmatch(name, pattern) for pattern in shared))

if __name__ == '__main__':
    print(stack(sys.argv[1]))
