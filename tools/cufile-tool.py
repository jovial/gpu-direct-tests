#!/usr/bin/env python3
# cufile-tool.py show|strict <cufile.json> [out.json logdir]  - parse cufile.json (with // comments)
import json, re, sys

def load(path):
    src = open(path).read()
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
