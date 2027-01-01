"""Check localization resources from the repository root."""
import json
import plistlib
import re
from pathlib import Path

quoted = r'"(?:[^"\\]|\\.)*"'
entry = re.compile(rf'({quoted})\s*=\s*({quoted})\s*;')
space = re.compile(r'(?:\s+|//[^\n]*|/\*.*?\*/)*', re.S)
tokens = re.compile(r'%(?:%|arg|(?:\d+\$)?[-+#0]*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|ll|[hlLztjq])?[@diouxXfFeEgGaAcCsSp]|#@\w+@)|[\n\t]')
errors = checked = warnings = files = 0


def strings(path):
    data = path.read_bytes()
    if data.startswith((b'bplist', b'<?xml')):
        return plistlib.loads(data)
    text = data.decode('utf-16' if data.startswith((b'\xff\xfe', b'\xfe\xff')) else 'utf-8-sig')
    result = {}
    pos = space.match(text).end()
    while pos < len(text):
        match = entry.match(text, pos)
        if not match:
            raise ValueError(f'{path} at offset {pos}')
        key, value = map(json.loads, match.groups())
        result[key] = value
        pos = space.match(text, match.end()).end()
    return result


def check(key, source, ru):
    global errors, checked, warnings
    checked += 1
    if re.search('[㐀-鿿]', ru) or tokens.findall(source) != tokens.findall(ru):
        errors += 1
        print('ERROR', path, repr(key), repr(source), repr(ru))
    if source and not re.search('[㐀-鿿]', source) and len(ru) > len(source)*1.5:
        warnings += 1
        print('length warning', path, repr(key), len(source), len(ru))


for root in ('LiveContainer', 'SideStorePatches', 'StikDebugPatches'):
    for path in sorted(Path(root).rglob('*')):
        if 'Dependencies' in path.parts: continue
        if path.suffix == '.xcstrings':
            files += 1
            for key, record in json.loads(path.read_text())['strings'].items():
                loc = record.get('localizations', {})
                ru = loc['ru']
                en = loc.get('en', {})
                if 'stringUnit' in ru:
                    check(key, en.get('stringUnit', {}).get('value', key),
                          ru['stringUnit']['value'])
                groups = [(en, ru)] if 'variations' in ru else []
                for name, sub in ru.get('substitutions', {}).items():
                    source = en['substitutions'][name]
                    for field in ('argNum', 'formatSpecifier'):
                        if sub[field] != source[field]:
                            raise ValueError(f'{key}: {field}')
                    groups.append((source, sub))
                for source, target in groups:
                    forms = source['variations']['plural']
                    for form, unit in target['variations']['plural'].items():
                        check(key, forms.get(form, forms['other'])['stringUnit']['value'],
                              unit['stringUnit']['value'])
        elif path.suffix in ('.strings', '.stringsdict'):
            files += 1
            table = strings(path)
            if path.parent.name in ('ru', 'ru.lproj'):
                ref = path.parent.with_name('zh-Hans') / path.name
                base = strings(ref) if ref.exists() and path.name != 'Localizable.strings' else {}
                for key, value in table.items():
                    check(key, base.get(key, key), value)

# Flag direct UI literals. Dynamic strings and indirect assignments require review.
literal = re.compile(r'(?:Text|Label|Button|navigationTitle|message:|title:)\s*\(?\s*"[^"]*[㐀-鿿][^"]*"')
for path in Path('LiveContainer').rglob('*.swift'):
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if literal.search(line) and '.loc' not in line and not line.strip().startswith('//'):
            print('Review UI literal', path, number)
            warnings += 1

print(f'{files} files, {checked} ru, {errors} errors, {warnings} warnings')
raise SystemExit(bool(errors))
