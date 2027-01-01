"""Localization helper for the iOS app. Tokenize Swift sources, find CJK string literals, wrap String-typed ones in
String(localized:), and emit the localization keys (with format specifiers)."""
import re, glob, json, sys, os
LSK = re.compile(r'(?:\bText|\bLabel|\bButton|\bToggle|\bSection|\bStepper|\bPicker|\bLabeledContent|\.navigationTitle|\.confirmationDialog|\.alert|\bTextField|\bSecureField|\bLink|\bMenu|\bProgressView|\bDisclosureGroup|\bContentUnavailableView|String\(localized:|\btitle:|\btext:)\(?\s*$')
CJK = re.compile(r'[\u3000-\u9fff\uff00-\uffef]')
INT_HINT = re.compile(r'(count|^r$|^e$|^rem$|^n \+ 1$|checked|refreshed|^code$|added|updated|cookies|repeatCount|maxParallel|minRemainingPercent|cooldownMinutes|jobTimeoutMinutes|^done$|^failed$|^running$|Minutes|Count|Percent|Interval|^i$|^n$|^index$|Warm|total)', re.I)

def scan(src):
    """Yield (start, end, parts, depth) for every single-line string literal; parts is a list of
    ('lit', text) / ('expr', text). Handles comments, multi-line literals and nested interpolation."""
    res = []
    i, n = 0, len(src)
    def read_string(i, depth):
        # src[i] == '"'
        start = i; i += 1; parts = []; buf = ''
        while i < n:
            c = src[i]
            if c == '\\':
                if src[i+1] == '(':
                    if buf: parts.append(('lit', buf)); buf = ''
                    j = i + 2; lvl = 1; expr_start = j
                    while lvl:
                        ch = src[j]
                        if ch == '"':
                            j = read_string(j, depth + 1); continue
                        if ch == '(': lvl += 1
                        elif ch == ')': lvl -= 1
                        j += 1
                    parts.append(('expr', src[expr_start:j-1])); i = j; continue
                buf += src[i:i+2]; i += 2; continue
            if c == '"':
                if buf: parts.append(('lit', buf))
                res.append((start, i + 1, parts, depth)); return i + 1
            buf += c; i += 1
        raise ValueError('unterminated')
    while i < n:
        if src.startswith('//', i):
            i = src.find('\n', i); i = n if i < 0 else i; continue
        if src.startswith('/*', i):
            i = src.find('*/', i) + 2; continue
        if src.startswith('"""', i):
            i = src.find('"""', i + 3) + 3; continue
        if src.startswith('#"', i):
            i = src.find('"#', i + 2) + 2; continue
        if src[i] == '"':
            i = read_string(i, 0); continue
        i += 1
    return res

ESC = {'n': '\n', 't': '\t', '"': '"', '\\': '\\', "'": "'", '0': '\0'}
def unescape(s):
    return re.sub(r'\\(.)', lambda m: ESC.get(m.group(1), m.group(0)), s)

def spec(expr):
    e = expr.strip()
    if INT_HINT.search(e) and not re.search(r'alias|description|joined|host|Text|label|why|name', e, re.I): return '%lld'
    return '%@'

def key_of(parts):
    k = ''
    for kind, t in parts:
        k += unescape(t).replace('%', '%%') if kind == 'lit' else spec(t)
    return k

EXCLUDE_LINES = ('replacingOccurrences(of: "簡體中文"',)

def process(path, write):
    src = open(path).read()
    lits = scan(src)
    inserts = []; keys = []
    for (s, e, parts, depth) in lits:
        text = src[s:e]
        if not CJK.search(''.join(t for k, t in parts if k == 'lit')): continue
        line = src[src.rfind('\n', 0, s) + 1: src.find('\n', e)]
        if any(x in line for x in EXCLUDE_LINES): continue
        pre = src[max(0, s - 80):s]
        k = key_of(parts)
        keys.append(dict(file=os.path.basename(path), key=k, src=text, wrap=not LSK.search(pre)))
        if not LSK.search(pre):
            inserts.append((e, ')')); inserts.append((s, 'String(localized: '))
    if write and inserts:
        for pos, txt in sorted(inserts, key=lambda x: -x[0]):
            src = src[:pos] + txt + src[pos:]
        open(path, 'w').write(src)
    return keys

def table_keys(path):
    t = open(path, encoding='utf-8').read()
    return {unescape(m.group(1)) for m in re.finditer(r'^"((?:[^"\\]|\\.)*)" = ', t, re.M)}

if __name__ == '__main__':
    # Usage: loc_keys.py SOURCES_DIR [--write]   wrap String-typed literals in String(localized:)
    #        loc_keys.py SOURCES_DIR --check RESOURCES_DIR   list keys missing from each table
    write = '--write' in sys.argv
    allk = []
    for f in sorted(glob.glob(sys.argv[1] + '/*.swift')):
        allk += process(f, write)
    # Literals left outside String(localized:) on purpose (language names, separators) are verbatim.
    uniq = sorted({k['key'] for k in allk if not k['wrap']})
    print(len(allk), 'literals,', len(uniq), 'localized keys')
    if '--check' in sys.argv:
        res = sys.argv[sys.argv.index('--check') + 1]
        bad = 0
        for lang in ('zh-Hant', 'zh-Hans', 'en'):
            have = table_keys(f'{res}/{lang}.lproj/Localizable.strings')
            missing = [k for k in uniq if k not in have]
            bad += len(missing)
            print(lang, 'missing', len(missing), json.dumps(missing, ensure_ascii=False)[:2000])
        sys.exit(1 if bad else 0)
