#!/usr/bin/env python3
# cufile-tool.py show|strict|set <cufile.json> [...]  - parse / edit cufile.json (with // comments)
#   show <json>                          print the settings gdcheck checks, as key=value lines
#   strict <json> <out> <logdir>         write a copy with compat mode off and INFO logging to <logdir>
#   set <json> [addrs=a,b] [weka_write=true]   print <json> with properties.rdma_dev_addr_list and/or
#                                        fs.weka.rdma_write_support changed, keeping comments and layout
import json, re, sys

def load(path):
    return load_text(open(path).read())

def load_text(src):
    out, i, n, in_str = [], 0, len(src), False
    while i < n:
        c = src[i]
        if in_str:
            out.append(c)
            if c == '\\' and i + 1 < n:
                out.append(src[i + 1]); i += 1
            elif c == '"':
                in_str = False
        elif c == '"':
            in_str = True; out.append(c)
        elif src.startswith('//', i):
            while i < n and src[i] != '\n':
                i += 1
            continue
        elif src.startswith('/*', i):
            j = src.find('*/', i + 2)
            i = n if j < 0 else j + 2
            continue
        else:
            out.append(c)
        i += 1
    txt = re.sub(r',(\s*[}\]])', r'\1', ''.join(out))
    return json.loads(txt)

def get(d, *keys, default=None):
    for k in keys:
        if not isinstance(d, dict) or k not in d:
            return default
        d = d[k]
    return d

def b(v):
    return '' if v is None else str(v).lower()

cmd, path = sys.argv[1], sys.argv[2]
try:
    cfg = load(path)
except Exception as e:
    print("ERROR=%s" % str(e).replace('\n', ' '))
    sys.exit(1)

if cmd == 'show':
    p = cfg.get('properties', {})
    print("allow_compat_mode=%s" % b(p.get('allow_compat_mode')))
    print("rdma_dev_addr_list=%s" % ','.join(p.get('rdma_dev_addr_list') or []))
    print("use_poll_mode=%s" % b(p.get('use_poll_mode')))
    print("max_direct_io_size_kb=%s" % b(p.get('max_direct_io_size_kb')))
    print("weka_rdma_write_support=%s" % b(get(cfg, 'fs', 'weka', 'rdma_write_support')))
    print("logging_level=%s" % b(get(cfg, 'logging', 'level')))
    print("gds_rdma_write_support=%s" % b(get(cfg, 'properties', 'gds_rdma_write_support')))
elif cmd == 'strict':
    # Copy with compat (POSIX bounce-buffer) fallback disabled so that a broken
    # GDS path fails loudly instead of silently running at CPU speed.
    out, logdir = sys.argv[3], sys.argv[4]
    cfg.setdefault('properties', {})['allow_compat_mode'] = False
    cfg.setdefault('logging', {})
    cfg['logging']['dir'] = logdir
    cfg['logging']['level'] = 'INFO'
    json.dump(cfg, open(out, 'w'), indent=2)
elif cmd == 'set':
    # Edit the text in place so the file keeps its comments and layout; check the result parses to
    # exactly the wanted settings, else rewrite the whole file as plain JSON (comments lost).
    want = dict(a.split('=', 1) for a in sys.argv[3:])
    src = open(path).read()

    STR = re.compile(r'"(?:[^"\\]|\\.)*"')

    def code_mask(t):
        # t with comments blanked (same length, newlines kept), so searches only see JSON
        m, i, n = list(t), 0, len(t)
        while i < n:
            if t[i] == '"':
                i = STR.match(t, i).end() if STR.match(t, i) else n
                continue
            if t.startswith('//', i) or t.startswith('/*', i):
                j = t.find('\n', i) if t[i + 1] == '/' else t.find('*/', i + 2)
                j = n if j < 0 else (j if t[i + 1] == '/' else j + 2)
                m[i:j] = [c if c == '\n' else ' ' for c in t[i:j]]
                i = j
                continue
            i += 1
        return ''.join(m)

    def obj_span(t, key, lo, hi):
        # (index after '{', index of its matching '}') for the object value of "key" in t[lo:hi]
        mt = re.compile(r'"%s"\s*:\s*\{' % re.escape(key)).search(t, lo, hi)
        if not mt:
            return None
        depth, i = 1, mt.end()
        while i < hi:
            if t[i] == '"':
                ms = STR.match(t, i)
                if not ms:
                    return None
                i = ms.end()
                continue
            if t[i] == '{':
                depth += 1
            elif t[i] == '}':
                depth -= 1
                if depth == 0:
                    return mt.end(), i
            i += 1
        return None

    def set_key(t, parents, key, value):
        # set key (JSON text value) in the object at path parents, creating missing objects
        mk = code_mask(t)
        lo, hi, made = 0, len(mk), []
        for k, p in enumerate(parents):
            sp = obj_span(mk, p, lo, hi)
            if not sp:
                made = parents[k:]
                break
            lo, hi = sp
        if not made:
            mv = re.compile(r'"%s"\s*:\s*(\[[^\]]*\]|true|false|null|"(?:[^"\\]|\\.)*"|[-0-9.eE+]+)' % re.escape(key)).search(mk, lo, hi)
            if mv:
                return t[:mv.start(1)] + value + t[mv.end(1):]
        ins = '"%s": %s' % (key, value)
        for p in reversed(made):
            ins = '"%s": { %s }' % (p, ins)
        if lo == 0:  # no parent object found: insert at the top level
            lo = mk.index('{') + 1
        sep = '' if mk[lo:].lstrip().startswith('}') else ','
        return t[:lo] + '\n    ' + ins + sep + t[lo:]

    exp, out = load(path), src
    if 'addrs' in want:
        addrs = [a for a in want['addrs'].split(',') if a]
        exp.setdefault('properties', {})['rdma_dev_addr_list'] = addrs
        out = set_key(out, ['properties'], 'rdma_dev_addr_list', '[ ' + ', '.join('"%s"' % a for a in addrs) + ' ]')
    if 'weka_write' in want:
        v = want['weka_write'] == 'true'
        exp.setdefault('fs', {}).setdefault('weka', {})['rdma_write_support'] = v
        out = set_key(out, ['fs', 'weka'], 'rdma_write_support', 'true' if v else 'false')
    try:
        ok = load_text(out) == exp
    except Exception:
        ok = False
    if not ok:
        sys.stderr.write("note: couldn't edit in place; rewriting as plain JSON (comments dropped)\n")
        out = json.dumps(exp, indent=4) + '\n'
    sys.stdout.write(out)
