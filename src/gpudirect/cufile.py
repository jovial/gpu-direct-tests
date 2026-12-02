"""Read and edit cufile.json, which allows // and /* */ comments and trailing commas.

    python3 -m gpudirect.cufile show JSON                print the settings gdcheck checks, key=value
    python3 -m gpudirect.cufile strict JSON OUT LOGDIR   write a copy with compat mode off, INFO logs
    python3 -m gpudirect.cufile compat JSON OUT LOGDIR   the same with compat mode on
    python3 -m gpudirect.cufile set JSON [addrs=A,B] [weka_write=true|false]
                                                         print JSON with properties.rdma_dev_addr_list
                                                         and/or fs.weka.rdma_write_support changed,
                                                         keeping comments and layout

On a file that can't be parsed, prints ERROR=<reason> and exits 1.
"""

import json
import re
import sys
from typing import Any, Dict, List, Optional, Sequence, Tuple

STR = re.compile(r'"(?:[^"\\]|\\.)*"')


def strip_comments(src: str) -> str:
    """src without // and /* */ comments (outside strings) and without trailing commas."""
    out: List[str] = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c == '"':
            m = STR.match(src, i)
            j = m.end() if m else n
            out.append(src[i:j])
            i = j
        elif src.startswith("//", i):
            j = src.find("\n", i)
            i = n if j < 0 else j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            i = n if j < 0 else j + 2
        else:
            out.append(c)
            i += 1
    return re.sub(r",(\s*[}\]])", r"\1", "".join(out))


def loads(src: str) -> Dict[str, Any]:
    cfg = json.loads(strip_comments(src))
    if not isinstance(cfg, dict):
        raise ValueError("top level is not an object")
    return cfg


def load(path: str) -> Dict[str, Any]:
    with open(path) as f:
        return loads(f.read())


def get(d: Any, *keys: str) -> Any:
    for k in keys:
        if not isinstance(d, dict) or k not in d:
            return None
        d = d[k]
    return d


def _b(v: Any) -> str:
    return "" if v is None else str(v).lower()


def show(cfg: Dict[str, Any]) -> List[str]:
    """The settings gdcheck checks, as key=value lines (booleans lowercase, missing = empty)."""
    p = cfg.get("properties") or {}
    return [
        "allow_compat_mode=%s" % _b(p.get("allow_compat_mode")),
        "rdma_dev_addr_list=%s" % ",".join(p.get("rdma_dev_addr_list") or []),
        "use_poll_mode=%s" % _b(p.get("use_poll_mode")),
        "max_direct_io_size_kb=%s" % _b(p.get("max_direct_io_size_kb")),
        "weka_rdma_write_support=%s" % _b(get(cfg, "fs", "weka", "rdma_write_support")),
        "logging_level=%s" % _b(get(cfg, "logging", "level")),
        "gds_rdma_write_support=%s" % _b(get(cfg, "properties", "gds_rdma_write_support")),
    ]


def test_copy(cfg: Dict[str, Any], compat: bool, logdir: str) -> Dict[str, Any]:
    """A copy for a test run. compat=False: the POSIX bounce-buffer fallback is off, so a broken GDS
    path fails loudly instead of silently running at CPU speed; True: allowed, to measure what
    applications get when GDS doesn't work. Logs at INFO level go to logdir."""
    cfg = json.loads(json.dumps(cfg))
    props = cfg.get("properties")
    if not isinstance(props, dict):
        props = cfg["properties"] = {}
    props["allow_compat_mode"] = compat
    logging = cfg.get("logging")
    if not isinstance(logging, dict):
        logging = cfg["logging"] = {}
    logging["dir"] = logdir
    logging["level"] = "INFO"
    return cfg


# ------------------------------------------------------------ editing in place ---


def _code_mask(t: str) -> str:
    """t with comments blanked (same length, newlines kept), so searches only see JSON."""
    m, i, n = list(t), 0, len(t)
    while i < n:
        if t[i] == '"':
            ms = STR.match(t, i)
            i = ms.end() if ms else n
            continue
        if t.startswith("//", i) or t.startswith("/*", i):
            line = t[i + 1] == "/"
            j = t.find("\n", i) if line else t.find("*/", i + 2)
            j = n if j < 0 else (j if line else j + 2)
            m[i:j] = [c if c == "\n" else " " for c in t[i:j]]
            i = j
            continue
        i += 1
    return "".join(m)


def _obj_span(t: str, key: str, lo: int, hi: int) -> Optional[Tuple[int, int]]:
    """(index after '{', index of its matching '}') of the object value of "key" in t[lo:hi]."""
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
        if t[i] == "{":
            depth += 1
        elif t[i] == "}":
            depth -= 1
            if depth == 0:
                return mt.end(), i
        i += 1
    return None


def _set_key(t: str, parents: Sequence[str], key: str, value: str) -> str:
    """Set key (to JSON text value) in the object at the path parents, creating missing objects."""
    mk = _code_mask(t)
    lo, hi, made = 0, len(mk), []  # type: int, int, List[str]
    for k, p in enumerate(parents):
        sp = _obj_span(mk, p, lo, hi)
        if not sp:
            made = list(parents[k:])
            break
        lo, hi = sp
    if not made:
        mv = re.compile(
            r'"%s"\s*:\s*(\[[^\]]*\]|true|false|null|"(?:[^"\\]|\\.)*"|[-0-9.eE+]+)' % re.escape(key)
        ).search(mk, lo, hi)
        if mv:
            return t[: mv.start(1)] + value + t[mv.end(1) :]
    ins = '"%s": %s' % (key, value)
    for p in reversed(made):
        ins = '"%s": { %s }' % (p, ins)
    if lo == 0:  # no parent object found: insert at the top level
        lo = mk.index("{") + 1
    sep = "" if mk[lo:].lstrip().startswith("}") else ","
    return t[:lo] + "\n    " + ins + sep + t[lo:]


def edit(src: str, addrs: Optional[List[str]] = None, weka_write: Optional[bool] = None) -> Tuple[str, bool]:
    """src with properties.rdma_dev_addr_list and/or fs.weka.rdma_write_support set. Edits the
    text in place, keeping comments and layout, and checks the result parses to exactly the wanted
    settings; if not, returns the whole config as plain JSON (comments lost). Returns (text,
    edited_in_place)."""
    want = loads(src)
    out = src
    if addrs is not None:
        props = want.setdefault("properties", {})
        props["rdma_dev_addr_list"] = list(addrs)
        out = _set_key(
            out, ["properties"], "rdma_dev_addr_list", "[ " + ", ".join(json.dumps(a) for a in addrs) + " ]"
        )
    if weka_write is not None:
        want.setdefault("fs", {}).setdefault("weka", {})["rdma_write_support"] = weka_write
        out = _set_key(out, ["fs", "weka"], "rdma_write_support", "true" if weka_write else "false")
    try:
        ok = loads(out) == want
    except ValueError:
        ok = False
    if ok:
        return out, True
    return json.dumps(want, indent=4) + "\n", False


def main(argv: List[str]) -> int:
    if len(argv) < 2 or argv[0] not in ("show", "strict", "compat", "set"):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    cmd, path = argv[0], argv[1]
    try:
        with open(path) as f:
            src = f.read()
        cfg = loads(src)
    except (OSError, ValueError) as e:
        print("ERROR=%s" % str(e).replace("\n", " "))
        return 1
    if cmd == "show":
        print("\n".join(show(cfg)))
    elif cmd in ("strict", "compat"):
        if len(argv) != 4:
            print("usage: %s JSON OUT LOGDIR" % cmd, file=sys.stderr)
            return 2
        with open(argv[2], "w") as f:
            json.dump(test_copy(cfg, cmd == "compat", argv[3]), f, indent=2)
    else:
        opts = dict(a.split("=", 1) for a in argv[2:] if "=" in a)
        unknown = set(opts) - {"addrs", "weka_write"}
        if unknown or len(opts) != len(argv[2:]):
            print("set: options are addrs=A,B and weka_write=true|false", file=sys.stderr)
            return 2
        addrs = [a for a in opts["addrs"].split(",") if a] if "addrs" in opts else None
        ww = opts["weka_write"] == "true" if "weka_write" in opts else None
        out, in_place = edit(src, addrs, ww)
        if not in_place:
            print("note: couldn't edit in place; rewriting as plain JSON (comments dropped)", file=sys.stderr)
        sys.stdout.write(out)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
