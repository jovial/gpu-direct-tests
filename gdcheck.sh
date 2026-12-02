#!/usr/bin/env bash
#
# gdcheck.sh - GPUDirect RDMA and GPUDirect Storage (WekaFS) readiness checker.
#
# Runs a series of configuration and functional checks and prints a tick or a
# cross for each one, followed by an overall verdict for:
#   * GPUDirect RDMA      (GPU memory <-> RDMA NIC, no host bounce)
#   * GPUDirect Storage   (GPU memory <-> WekaFS via cuFile, no host bounce)
#
# Exit status: 0 = no failures, 1 = at least one FAIL, 2 = usage error,
#              3 = the support bundle (.tgz) couldn't be made (e.g. redaction failed).
# Run as root for full coverage (ACS / lspci capabilities, nvidia-fs stats).
#
# Single self-contained file so it can be scp'd to any node.
# Keep this script's commands out of shell history, even where the environment turns history
# on for non-interactive shells (BASH_ENV, exported SHELLOPTS), here and in child shells
set +o history; unset HISTFILE BASH_ENV ENV; trap - DEBUG

set -o pipefail
export LC_ALL=C
export CUDA_DEVICE_ORDER=PCI_BUS_ID   # CUDA device N = nvidia-smi GPU N (perftest, gdsio, NCCL)

PROG=${0##*/}
GDCHECK_ARGS="$*"
CUDA_HOME=${CUDA_HOME:-/usr/local/cuda}

# ---------------------------------------------------------------- options ---
WEKA_MOUNT=""
GPU_ID=""
RDMA_DEV=""
RUN_GDR=1
RUN_GDS=1
RUN_FUNC=1
GDSIO_SIZE=1G
GDSIO_IO=1M
GDSIO_THREADS=4
NCCL_TESTS=""
KEEP=0
REDACT=1
ASCII=0
VERBOSE=0
LOGDIR=""

usage() {
    cat <<EOF
Usage: $PROG [options]

Checks GPUDirect RDMA and GPUDirect Storage (WekaFS) readiness on this node.

Options:
  -m, --weka-mount DIR   Directory on a WekaFS mount to run GDS I/O tests in, or 'all'
                         to test every wekafs mount. Default: the only usable mount,
                         or ask which one if there are several (first one if no tty).
                         A new gdcheck-<host>-<time>-<pid> directory is always created
                         there for the test files and removed afterwards
  -g, --gpu N            GPU index to test (default: 0)
  -d, --rdma-dev DEV     RDMA device for perftest (default: closest active NIC to the GPU)
      --only gdr|gds     Only run GPUDirect RDMA or GPUDirect Storage checks
      --no-func          Skip functional tests (perftest / NCCL / gdsio)
      --size SIZE        gdsio file size per thread (default: $GDSIO_SIZE)
      --io-size SIZE     gdsio I/O size (default: $GDSIO_IO)
      --threads N        gdsio threads (default: $GDSIO_THREADS)
      --nccl-tests DIR   Directory containing nccl-tests binaries (all_reduce_perf)
      --logdir DIR       Where to write command logs (default: ./gdcheck-<host>-<time>)
      --keep             Keep the test directory and gdsio files on the Weka mount
      --no-redact        Don't redact the support bundle (.tgz). By default hostnames,
                         usernames in paths, IPs, MACs/GUIDs, serials and UUIDs are
                         replaced with placeholders; the log dir itself is never redacted
      --ascii            Use [PASS]/[FAIL] instead of tick/cross symbols
  -v, --verbose          Print extra detail
  -h, --help             This help

Environment: CUDA_HOME (default /usr/local/cuda), CUFILE_ENV_PATH_JSON (default /etc/cufile.json)
EOF
}

while [[ $# -gt 0 ]]; do
    case $1 in
        -m|--weka-mount) WEKA_MOUNT=$2; shift 2 ;;
        -g|--gpu)        GPU_ID=$2; shift 2 ;;
        -d|--rdma-dev)   RDMA_DEV=$2; shift 2 ;;
        --only)
            case $2 in
                gdr) RUN_GDS=0 ;;
                gds) RUN_GDR=0 ;;
                *) echo "--only takes gdr or gds" >&2; exit 2 ;;
            esac
            shift 2 ;;
        --no-func)       RUN_FUNC=0; shift ;;
        --size)          GDSIO_SIZE=$2; shift 2 ;;
        --io-size)       GDSIO_IO=$2; shift 2 ;;
        --threads)       GDSIO_THREADS=$2; shift 2 ;;
        --nccl-tests)    NCCL_TESTS=$2; shift 2 ;;
        --logdir)        LOGDIR=$2; shift 2 ;;
        --keep)          KEEP=1; shift ;;
        --no-redact)     REDACT=0; shift ;;
        --ascii)         ASCII=1; shift ;;
        -v|--verbose)    VERBOSE=1; shift ;;
        -h|--help)       usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

# ----------------------------------------------------------------- output ---
if [[ -t 1 ]]; then
    C_G=$'\e[32m' C_R=$'\e[31m' C_Y=$'\e[33m' C_D=$'\e[2m' C_B=$'\e[1m' C_0=$'\e[0m'
else
    C_G='' C_R='' C_Y='' C_D='' C_B='' C_0=''
fi
if [[ $ASCII -eq 1 ]]; then
    S_PASS='[PASS]' S_FAIL='[FAIL]' S_WARN='[WARN]' S_SKIP='[SKIP]' S_INFO='[INFO]'
else
    S_PASS='✔' S_FAIL='✘' S_WARN='!' S_SKIP='-' S_INFO='i'
fi

SECTION=""
RESULTS=()
N_PASS=0 N_FAIL=0 N_WARN=0 N_SKIP=0

record() {
    local st=$1 msg=$2 hint=${3:-} sym
    case $st in
        PASS) sym="${C_G}${S_PASS}${C_0}"; ((N_PASS++)) ;;
        FAIL) sym="${C_R}${S_FAIL}${C_0}"; ((N_FAIL++)) ;;
        WARN) sym="${C_Y}${S_WARN}${C_0}"; ((N_WARN++)) ;;
        SKIP) sym="${C_D}${S_SKIP}${C_0}"; ((N_SKIP++)) ;;
        INFO) sym="${C_D}${S_INFO}${C_0}" ;;
    esac
    printf '  %s %s\n' "$sym" "$msg"
    [[ -n $hint ]] && printf '      %s-> %s%s\n' "$C_D" "$hint" "$C_0"
    report "  [$st] $msg"
    [[ -n $hint ]] && report "      -> $hint"
    RESULTS+=("$st|$SECTION|$msg|$hint")
}
pass()   { record PASS "$@"; }
fail()   { record FAIL "$@"; }
warn()   { record WARN "$@"; }
skip()   { record SKIP "$@"; }
info()   { record INFO "$@"; }
detail() { printf '      %s%s%s\n' "$C_D" "$*" "$C_0"; report "      $*"; }
vdetail() { [[ $VERBOSE -eq 1 ]] && detail "$@"; return 0; }
section() { SECTION=$1; printf '\n%s== %s ==%s\n' "$C_B" "$1" "$C_0"; report "" "== $1 =="; }
# Plain-text copy of everything printed, kept in the log bundle
report() { [[ -n ${REPORT:-} ]] && printf '%s\n' "$@" >>"$REPORT"; return 0; }

have() { command -v "$1" >/dev/null 2>&1; }

# run NAME TIMEOUT CMD... : output to $LOGDIR/NAME.log, returns command rc
run() {
    local name=$1 t=$2
    shift 2
    {
        echo "\$ $*"
        timeout --kill-after=10 "$t" "$@"
    } >"$LOGDIR/$name.log" 2>&1
}

# Kernel messages since a point: kmsg_mark prints the timestamp of the newest line, kmsg_since
# MARK the lines after it. Timestamps, not line counts, so it works when the ring buffer is full.
kmsg_mark() { dmesg 2>/dev/null | tail -1 | sed -nE 's/^\[ *([0-9]+\.[0-9]+)\].*/\1/p'; }
kmsg_since() {
    dmesg 2>/dev/null | awk -v m="${1:-0}" 'match($0, /^\[ *[0-9]+\.[0-9]+\]/) {
        if (substr($0, 2, RLENGTH - 2) + 0 > m + 0) print }'
}

# Normalise nvidia-smi bus id 00000000:3B:00.0 -> 0000:3b:00.0
norm_bdf() { local b=${1,,}; echo "${b: -12}"; }

ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }

# ------------------------------------------------------------------ state ---
HAVE_GPU=0
GPU_IDX=()
declare -A GPU_BDF GPU_NAME BEST_NIC BEST_LVL RDMA_PORT RDMA_LL RDMA_BDF
ACTIVE_RDMA=()
OPEN_KMOD=0
PEERMEM=0
DMABUF=0
IS_VM=0
IS_VGPU=0
PEERMEM_TRIAL=0  # 1 = this run loaded nvidia_peermem itself; unloaded again on exit
GDR_FUNC=""      # PASS / FAIL / "" (not run)
GDS_FUNC=""
TESTDIRS=()      # dedicated test dirs for the GDS functional test (one per selected mount)
declare -A MOUNT_OPTS=() TESTDIR_OF=()
GDSIO=""
GDSCHECK=""
CUFILE_JSON=${CUFILE_ENV_PATH_JSON:-/etc/cufile.json}
RW_STATS_ORIG=""
COMPAT_JSON="" COMPAT_ORIG=""
PERF_PID=""
STAGE=""         # temporary directory make_bundle builds the .tgz in

cleanup() {
    if [[ -n $PERF_PID ]]; then
        # PERF_PID is the subshell running 'timeout ib_write_bw': stop timeout (which stops
        # ib_write_bw) too, so nothing keeps nvidia_peermem busy
        pkill -P "$PERF_PID" 2>/dev/null
        kill "$PERF_PID" 2>/dev/null
        wait "$PERF_PID" 2>/dev/null
    fi
    [[ -n $STAGE ]] && rm -rf -- "$STAGE"   # bundle staging dir, if interrupted
    # Leave the node as we found it: unload nvidia_peermem if this run loaded it. rmmod, not
    # modprobe -r, which would also unload nvidia if nothing else uses it.
    if [[ $PEERMEM_TRIAL -eq 1 && -d /sys/module/nvidia_peermem ]]; then
        local i
        for i in 1 2 3 4 5; do rmmod nvidia_peermem 2>/dev/null && break; sleep 1; done
        [[ -d /sys/module/nvidia_peermem ]] && \
            echo "$PROG: couldn't unload nvidia_peermem, which this run loaded for testing: run 'rmmod nvidia_peermem'" >&2
    fi
    if [[ -n $RW_STATS_ORIG && -w /sys/module/nvidia_fs/parameters/rw_stats_enabled ]]; then
        echo "$RW_STATS_ORIG" >/sys/module/nvidia_fs/parameters/rw_stats_enabled 2>/dev/null
    fi
    # Remove only the directories this run created (listed by make_testdir). --keep keeps
    # the ones the GDS test used; the per-mount probe directories always go.
    local d t used
    if [[ -n ${LOGDIR:-} && -f $LOGDIR/.created-dirs ]]; then
        while IFS= read -r d; do
            [[ -n $d && -d $d ]] || continue
            used=0
            for t in "${TESTDIRS[@]}"; do [[ $t == "$d" ]] && used=1; done
            [[ $KEEP -eq 1 && $used -eq 1 ]] && continue
            rm -rf -- "$d"
        done <"$LOGDIR/.created-dirs"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

[[ -z $LOGDIR ]] && LOGDIR="./gdcheck-$(hostname -s)-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOGDIR" || { echo "Cannot create log dir $LOGDIR" >&2; exit 2; }
LOGDIR=$(cd "$LOGDIR" && pwd)
: >"$LOGDIR/.created-dirs"   # this run's test dirs only: never delete dirs kept by an earlier run
REPORT="$LOGDIR/gdcheck-report.txt"

# Helper for cufile.json: it allows // comments, so strip them before parsing.
CUFILE_PY="$LOGDIR/cufile_tool.py"
cat >"$CUFILE_PY" <<'PYEOF'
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
elif cmd in ('strict', 'compat'):
    # strict: compat (POSIX bounce-buffer) fallback disabled, so that a broken GDS path
    # fails loudly instead of silently running at CPU speed. compat: fallback allowed,
    # to measure what applications get when GDS doesn't work.
    out, logdir = sys.argv[3], sys.argv[4]
    cfg.setdefault('properties', {})['allow_compat_mode'] = (cmd == 'compat')
    cfg.setdefault('logging', {})
    cfg['logging']['dir'] = logdir
    cfg['logging']['level'] = 'INFO'
    json.dump(cfg, open(out, 'w'), indent=2)
PYEOF

# Redaction helper for the support bundle: copies the log dir, replacing identifying
# values with consistent placeholders, and writes placeholder -> original to a map file.
REDACT_PY="$LOGDIR/redact.py"
cat >"$REDACT_PY" <<'PYEOF'
import ipaddress, os, re, sys

# Usage: redact.py SRC DSTPARENT MAPFILE BASENAME [self=H] [host=H] [domain=D] [user=U]...
# Writes a redacted copy of SRC to DSTPARENT/<redacted BASENAME> and prints that name.
src, dstparent, mapfile, base = sys.argv[1:5]

# Generic names that are never redacted: as a host/user name they identify nothing, and
# replacing them would mangle unrelated text (os-release, library paths, product names).
GENERIC = {'localhost', 'localdomain', 'localhost.localdomain', 'ubuntu', 'debian', 'rocky',
           'rhel', 'centos', 'fedora', 'almalinux', 'linux', 'weka', 'storage', 'nvidia', 'cuda',
           'gpu', 'node', 'host', 'admin', 'user', 'test', 'root', 'nobody', 'daemon', 'local',
           'lib', 'share', 'bin', 'opt', 'data', 'home', 'mnt', 'tmp', 'var', 'usr', 'etc',
           'cloud-user', 'ec2-user', 'centos', 'rocky', 'none', 'unknown', 'example', 'mellanox'}

words = {'self': [], 'host': [], 'domain': [], 'user': []}
def add(kind, val):
    val = val.strip()
    if len(val) >= 3 and val.lower() not in GENERIC and not val.startswith(('localhost', 'ip6-')) \
            and val not in words[kind]:
        words[kind].append(val)

for a in sys.argv[5:]:
    kind, _, val = a.partition('=')
    if kind in words:
        add(kind, val)

# Extra names: the Weka cluster name and anything in /etc/hosts
try:
    m = re.search(r'^\s*cluster:\s*(\S+)', open(os.path.join(src, 'diag/weka-status.log')).read(), re.M)
    if m:
        add('host', m.group(1))
except OSError:
    pass
try:
    for line in open('/etc/hosts'):
        for n in line.split('#')[0].split()[1:]:
            add('host', n)
except OSError:
    pass

maps = {}           # kind -> {original: placeholder}
def ph(kind, orig, fmt):
    d = maps.setdefault(kind, {})
    if orig not in d:
        d[orig] = fmt(len(d) + 1)
    return d[orig]

host_fmt = lambda n: 'host%d' % n
for h in words['self']:          # this node is always host1, whatever order names turn up in
    ph('host', h, host_fmt)

# ------------------------------------------------------------------- IPv4 ---
# Placeholders that contain an IPv4 (e.g. '::ffff:10.99.1.5') are wrapped in these
# until the end of redact(), so the IPv4 rule doesn't redact them a second time.
P0, P1 = '\ue000', '\ue001'

nets = {}
def map_v4(s):
    """Placeholder for dotted-quad s, or None if it isn't an address worth hiding."""
    try:
        ip = ipaddress.IPv4Address(s)
    except ValueError:
        return None
    if ip.is_loopback or ip.is_unspecified or ip.is_multicast or s.startswith(('255.', '0.')):
        return None
    net, last = s.rsplit('.', 1)     # keep /24 grouping and the host octet
    if net not in nets:
        nets[net] = len(nets) + 1
    new = '10.99.%d.%s' % (nets[net], last)
    maps.setdefault('ipv4', {})[s] = new
    return P0 + new + P1

# A dotted quad right after one of these words is a version, not an address
# ('GDS release version: 1.9.1.3', 'weka CLI: 4.4.10.183', 'v4.2.10.29').
VERSION_BEFORE = re.compile(r'(?i)\b(?:version|release|ver|rev|cli|firmware|fw|driver|v)\W{0,3}$')

TABLE_HEADER = re.compile(r'[A-Z][A-Z0-9_ /().#-]*')
def in_version_column(s, start):
    """True if start is under a 'VERSION' column of an all-caps table header (weka local ps)."""
    ls = s.rfind('\n', 0, start) + 1
    col = start - ls
    for line in reversed(s[max(0, ls - 4000):ls].splitlines()[-20:]):
        if not TABLE_HEADER.fullmatch(line.strip()):
            continue
        m = re.search(r'(?<![A-Z])VERSION(?![A-Z])', line)
        if m and abs(m.start() - col) <= 2:
            return True
    return False

def v4(m):
    s, start = m.group(0), m.start()
    if VERSION_BEFORE.search(m.string[max(0, start - 30):start]) or in_version_column(m.string, start):
        return s
    return map_v4(s) or s

V4 = r'\d{1,3}(?:\.\d{1,3}){3}'
def v4_range(m):
    return '%s-%s' % (map_v4(m.group(1)) or m.group(1), map_v4(m.group(2)) or m.group(2))

# ------------------------------------------------------------------- IPv6 ---
def v6(m):
    s = m.group(0)
    if s.count(':') < 2:
        return s
    try:
        ip = ipaddress.IPv6Address(s)
    except ValueError:
        return s
    if ip.is_loopback or ip.is_unspecified or int(ip) == 0:
        return s
    if ip.ipv4_mapped:               # ::ffff:a.b.c.d (RoCE v2 GIDs): same placeholder as the IPv4
        v = map_v4(str(ip.ipv4_mapped))
        return '::ffff:' + v if v else s
    return ph('ipv6', s, lambda n: '2001:db8::%x' % n)

# perftest prints GIDs as 16 decimal bytes: 'GID: 00:00:...:255:255:192:168:01:05'
def perftest_gid(m):
    b = [int(x) for x in m.group(2).split(':')]
    if any(x > 255 for x in b):
        return m.group(0)
    if b[:10] == [0] * 10 and b[10:12] == [255, 255]:      # RoCE v2: IPv4-mapped
        v = map_v4('.'.join(map(str, b[12:])))
        if not v:
            return m.group(0)
        v = v.strip(P0 + P1)
        return m.group(1) + ':'.join('%02d' % x for x in b[:12] + [int(x) for x in v.split('.')])
    if not any(b):
        return m.group(0)
    return m.group(1) + ph('gid', m.group(2), lambda n: 'GID-%d' % n)

NOT_A_SERIAL = re.compile(r'(?i)^(?:\[?n/?a\]?|not|none|unknown|0+|to)$')

def serial(m):
    if NOT_A_SERIAL.match(m.group(2)):
        return m.group(0)
    return m.group(1) + ph('serial', m.group(2), lambda n: 'SERIAL-%d' % n)

RULES = [
    # UUIDs (GPU/MIG UUIDs, Weka cluster GUID, filesystem UUIDs on the kernel command line)
    (re.compile(r'(?i)(?<![0-9a-f])[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?![0-9a-f])'),
     lambda m: ph('uuid', m.group(0), lambda n: '00000000-0000-0000-0000-%012d' % n)),
    # 'Serial Number : X', '[SN] Serial number: X' (but not 'N/A')
    (re.compile(r'(?i)(serial[ _]?(?:number|no)?\s*[:=]\s*)([^\s,;]+)'), serial),
    # node_guid / sys_image_guid / port_guid values
    (re.compile(r'(?i)(guid\S*\s*[:=]?\s*)((?:0x)?[0-9a-f]{4}(?::?[0-9a-f]{4}){3})(?![\w:])'),
     lambda m: m.group(1) + ph('guid', m.group(2), lambda n: 'GUID-%d' % n)),
    # perftest GIDs (decimal bytes)
    (re.compile(r'(?i)(GID:\s*)((?:\d{1,3}:){15}\d{1,3})(?![\d:])'), perftest_gid),
    # MACs, IPoIB hardware addresses, PCIe Device Serial Numbers (xx-xx-..)
    (re.compile(r'(?i)(?<![\w:-])(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}(?:[:-][0-9a-f]{2})*(?![\w:-])'),
     lambda m: m.group(0) if len(set(re.sub('[:-]', '', m.group(0).lower()))) == 1   # ff:ff.., 00:00..
     else ph('mac', m.group(0), lambda n: '02:00:00:00:%02x:%02x' % (n >> 8, n & 255))),
    # IPv6, including IPv4-mapped '::ffff:192.168.1.5'
    (re.compile(r'(?i)(?<![\w:.])(?:[0-9a-f]{0,4}:){2,7}(?:' + V4 + r'|[0-9a-f]{0,4})(?![\w:])(?!\.\d)'), v6),
    # IPv4 ranges 'a.b.c.d-e.f.g.h'
    (re.compile(r'(?<![\w.\-])(' + V4 + r')-(' + V4 + r')(?![\w\-])(?!\.\d)'), v4_range),
    # IPv4: a trailing '.' (end of sentence) is fine; a '-' either side means a version
    # string like MLNX_OFED_LINUX-24.10-4.1.4.0
    (re.compile(r'(?<![\w.\-])' + V4 + r'(?![\w\-])(?!\.\d)'), v4),
]

word_rules = []
for kind, fmt, path_only in (('domain', lambda n: 'domain%d.example' % n, False),
                             ('host', host_fmt, False),
                             ('user', lambda n: 'user%d' % n, True)):
    names = words[kind] + (words['self'] if kind == 'host' else [])
    for w in sorted(set(names), key=len, reverse=True):
        if path_only:   # usernames only as path components ('will' is also an English word)
            rx = re.compile(r'(?<=/)' + re.escape(w) + r'(?=/|\s|$|[\'"])', re.M)
        else:           # as given or lowercase (DNS), not any case: hostname 'h100' mustn't eat 'NVIDIA H100'
            alts = '|'.join(re.escape(x) for x in sorted({w, w.lower()}))
            rx = re.compile(r'(?<![A-Za-z0-9])(?:' + alts + r')(?![A-Za-z0-9])')
        word_rules.append((rx, (lambda k, o, f: lambda m: ph(k, o, f))(kind, w, fmt)))

def redact(text):
    for rx, fn in word_rules + RULES:
        text = rx.sub(fn, text)
    return text.replace(P0, '').replace(P1, '')

rbase = redact(base)
dst = os.path.join(dstparent, rbase)
skip = {'.created-dirs', 'cufile_tool.py', 'redact.py', 'redaction-map.txt', 'redact-errors.log'}
for root, dirs, files in os.walk(src):
    rel = os.path.relpath(root, src)
    os.makedirs(os.path.join(dst, rel), exist_ok=True)
    for f in files:
        if rel == '.' and f in skip:
            continue
        data = open(os.path.join(root, f), 'rb').read()
        out = redact(data.decode('utf-8', 'surrogateescape')).encode('utf-8', 'surrogateescape')
        open(os.path.join(dst, rel, redact(f)), 'wb').write(out)

with open(mapfile, 'w') as fh:
    fh.write('# gdcheck redaction map: placeholder -> original. Keep this file; do not share it.\n')
    for kind, d in maps.items():
        for orig, new in d.items():
            fh.write('%-8s %-40s %s\n' % (kind, new, orig))
print(rbase)
PYEOF

# ================================================================ checks ===

check_platform() {
    section "Platform"
    local os
    os=$( (. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown OS}") )
    info "$(hostname -s): $os, kernel $(uname -r)"

    if [[ $EUID -eq 0 ]]; then
        pass "Running as root"
    else
        warn "Not running as root" "ACS/PCIe capability, nvidia-fs counters and some GDS checks are limited; re-run with sudo"
    fi

    local virt
    virt=$(systemd-detect-virt --vm 2>/dev/null)   # containers aren't VMs
    if [[ -z $virt || $virt == none ]]; then
        pass "Bare metal (no hypervisor detected)"
    else
        IS_VM=1
        warn "Running under virtualisation ($virt)" "GPUDirect in a VM needs GPU and NIC passed through with peer-to-peer allowed by the host; see docs/blockers.md#virtual-machines"
    fi

    if have mokutil; then
        if mokutil --sb-state 2>&1 | grep -q 'SecureBoot enabled'; then
            warn "Secure Boot enabled" "DKMS-built modules (nvidia-fs, nvidia_peermem, DOCA-OFED) must be signed with an enrolled MOK key or they will not load"
        else
            pass "Secure Boot disabled"
        fi
    fi

    local ml
    ml=$(ulimit -l)
    if [[ $ml == unlimited ]]; then
        pass "Locked memory limit (ulimit -l) is unlimited"
    elif [[ $EUID -eq 0 ]]; then
        # root has CAP_IPC_LOCK, so this run's tests aren't limited; other users and services are
        warn "Locked memory limit (ulimit -l) is ${ml} KiB" "Doesn't affect these root tests, but non-root RDMA/cuFile apps need it: add '* - memlock unlimited' in /etc/security/limits.d/, LimitMEMLOCK=infinity for systemd units, --ulimit memlock=-1 for containers"
    else
        fail "Locked memory limit (ulimit -l) is ${ml} KiB" "RDMA memory registration needs it: add '* - memlock unlimited' in /etc/security/limits.d/, LimitMEMLOCK=infinity for systemd units, --ulimit memlock=-1 for containers"
    fi
}

check_gpu() {
    section "GPU"
    if ! have nvidia-smi; then
        fail "nvidia-smi not found" "Install the NVIDIA driver, e.g. apt install nvidia-driver-<ver>-server-open (open modules needed for DMA-BUF)"
        return
    fi
    local q
    if ! q=$(nvidia-smi --query-gpu=index,pci.bus_id,name,driver_version,persistence_mode --format=csv,noheader 2>&1); then
        fail "nvidia-smi failed: $(head -1 <<<"$q")" "Check 'dmesg | grep -i nvrm'; the driver may not be loaded or doesn't match the kernel"
        return
    fi
    if [[ -z $q ]]; then
        fail "No NVIDIA GPUs visible"
        return
    fi
    local idx bus name drv pm driver="" pm_off=()
    while IFS=, read -r idx bus name drv pm; do
        idx=${idx// /}
        GPU_IDX+=("$idx")
        GPU_BDF[$idx]=$(norm_bdf "${bus// /}")
        GPU_NAME[$idx]=${name# }
        driver=${drv// /}
        [[ ${pm// /} == Enabled ]] || pm_off+=("$idx")
    done <<<"$q"
    HAVE_GPU=1
    pass "${#GPU_IDX[@]} GPU(s) visible, driver $driver"
    for idx in "${GPU_IDX[@]}"; do detail "GPU$idx ${GPU_NAME[$idx]} @ ${GPU_BDF[$idx]}"; done

    if [[ -z $GPU_ID ]]; then
        GPU_ID=${GPU_IDX[0]}
    elif [[ -z ${GPU_BDF[$GPU_ID]:-} ]]; then
        fail "Requested GPU $GPU_ID does not exist"
        GPU_ID=${GPU_IDX[0]}
    fi
    info "Functional tests will use GPU$GPU_ID"

    if grep -qi 'open kernel module' /proc/driver/nvidia/version 2>/dev/null ||
        grep -q '^license:.*Dual MIT/GPL' <<<"$(modinfo nvidia 2>/dev/null)"; then
        OPEN_KMOD=1
        pass "NVIDIA open kernel modules in use"
    else
        warn "NVIDIA proprietary kernel modules in use" "DMA-BUF based GPUDirect RDMA needs the open kernel modules (nvidia_peermem still works)"
    fi

    # NVIDIA vGPU (a slice of the GPU, e.g. 'L40S-48Q'), as opposed to a passed-through GPU
    local smiq vmode vprod
    smiq=$(nvidia-smi -q -i "$GPU_ID" 2>/dev/null)
    vmode=$(awk -F' *: *' '/^ *Virtualization Mode/ {print $2; exit}' <<<"$smiq")
    vdetail "GPU$GPU_ID virtualization mode: ${vmode:-unknown}"
    if [[ $vmode == VGPU ]]; then
        IS_VGPU=1
        vprod=$(awk -F' *: *' '/vGPU Software Licensed Product/ {f=1} f && /^ *Product Name/ {print $2; exit}' <<<"$smiq")
        warn "GPU$GPU_ID is an NVIDIA vGPU (${GPU_NAME[$GPU_ID]}${vprod:+, $vprod}), not a passed-through GPU" \
            "GPUDirect RDMA/GDS on a vGPU depend on the vGPU release, profile and hypervisor allowing P2P; DMA-BUF is usually unavailable. See docs/blockers.md#nvidia-vgpu"
    fi

    if [[ ${#pm_off[@]} -gt 0 ]]; then
        warn "Persistence mode disabled on GPU(s): ${pm_off[*]}" "Enable nvidia-persistenced (or nvidia-smi -pm 1) so driver state isn't torn down between jobs"
    else
        pass "Persistence mode enabled"
    fi

    local small=() bar1
    for idx in "${GPU_IDX[@]}"; do
        bar1=$(nvidia-smi -q -d MEMORY -i "$idx" 2>/dev/null | awk '/BAR1 Memory Usage/{f=1} f&&/Total/{print $3; exit}')
        vdetail "GPU$idx BAR1 total: ${bar1:-?} MiB"
        [[ -n $bar1 && $bar1 -lt 1024 ]] && small+=("GPU$idx=${bar1}MiB")
    done
    if [[ ${#small[@]} -gt 0 ]]; then
        warn "Small BAR1 aperture: ${small[*]}" "GPUDirect maps GPU memory through BAR1; enable 'Above 4G decoding'/'Resizable BAR' in BIOS, or keep GDS/GDR buffers small"
    else
        pass "BAR1 aperture size OK"
    fi

    if [[ -x $CUDA_HOME/bin/nvcc ]]; then
        info "CUDA toolkit: $("$CUDA_HOME"/bin/nvcc --version | awk -F', ' '/release/{print $2}') at $CUDA_HOME"
    else
        info "CUDA toolkit not found at $CUDA_HOME (set CUDA_HOME if installed elsewhere)"
    fi
}

check_rdma() {
    section "RDMA"
    if ! compgen -G '/sys/class/infiniband/*' >/dev/null; then
        fail "No RDMA devices (/sys/class/infiniband is empty)" "Load mlx5_ib and install rdma-core, or DOCA-OFED"
        return
    fi
    local d dev p port st ll rate nd bdf
    for d in /sys/class/infiniband/*; do
        dev=${d##*/}
        bdf=$(basename "$(readlink -f "$d/device")")
        RDMA_BDF[$dev]=$bdf
        for p in "$d"/ports/*; do
            port=${p##*/}
            st=$(cat "$p/state" 2>/dev/null)
            ll=$(cat "$p/link_layer" 2>/dev/null)
            rate=$(cat "$p/rate" 2>/dev/null)
            nd=$(ls "$d/device/net" 2>/dev/null | tr '\n' ' ')
            if [[ $st == *ACTIVE* ]]; then
                ACTIVE_RDMA+=("$dev")
                RDMA_PORT[$dev]=$port
                RDMA_LL[$dev]=$ll
                detail "$dev/$port ACTIVE  $ll  $rate  ${nd:+netdev: $nd} ($bdf)"
            else
                vdetail "$dev/$port ${st#*: }  $ll ($bdf)"
            fi
        done
    done
    if [[ ${#ACTIVE_RDMA[@]} -gt 0 ]]; then
        pass "${#ACTIVE_RDMA[@]} active RDMA port(s)"
    else
        fail "No RDMA port is ACTIVE" "Check cabling, subnet manager (IB: 'sminfo') or link state ('rdma link')"
    fi

    # DOCA >= 3.x may not ship ofed_info: fall back to the packages / OFED kernel sources
    local ofed=""
    if have ofed_info; then
        ofed=$(ofed_info -s 2>/dev/null | tr -d ':')
    elif have dpkg-query && dpkg-query -W -f='${Version}' doca-ofed >/dev/null 2>&1; then
        ofed="doca-ofed $(dpkg-query -W -f='${Version}' doca-ofed)"
    elif have dpkg-query && dpkg-query -W -f='${Version}' mlnx-ofed-kernel-dkms >/dev/null 2>&1; then
        ofed="mlnx-ofed-kernel-dkms $(dpkg-query -W -f='${Version}' mlnx-ofed-kernel-dkms)"
    elif [[ -d /usr/src/ofa_kernel ]]; then
        ofed="OFED kernel sources in /usr/src/ofa_kernel"
    fi
    if [[ -n $ofed ]]; then
        pass "Mellanox/NVIDIA OFED stack: $ofed"
    else
        info "No MLNX_OFED/DOCA-OFED detected (inbox rdma-core)" "nvidia_peermem needs OFED's peer-memory API; with inbox drivers use DMA-BUF"
    fi

    if have ibv_devinfo; then
        pass "libibverbs user-space tools installed"
    else
        warn "ibv_devinfo not found" "apt install ibverbs-utils rdma-core"
    fi
}

nic_rank() {
    case $1 in X) echo 0 ;; PIX) echo 1 ;; PXB) echo 2 ;; PHB) echo 3 ;; NODE) echo 4 ;; SYS) echo 5 ;; *) echo 9 ;; esac
}

check_topology() {
    section "PCIe topology"
    if [[ $HAVE_GPU -eq 0 ]]; then skip "No GPU - topology checks skipped"; return; fi

    # --- GPU <-> NIC affinity from nvidia-smi topo -m
    nvidia-smi topo -m 2>&1 | sed 's/\x1b\[[0-9;]*m//g' >"$LOGDIR/topo.log"
    local parsed
    parsed=$(awk '
        NR==1 { for (i=1; i<=NF; i++) { if ($i=="CPU") break; h[i]=$i; n=i }; next }
        /^GPU[0-9]+[ \t]/ { for (i=2; i<=n+1; i++) { c=h[i-1]; if (c !~ /^GPU[0-9]+$/) print "LINK", $1, c, $i } }
        /^[ \t]*NIC[0-9]+:/ { s=$0; gsub(/[ \t]/, "", s); split(s, a, ":"); print "LEGEND", a[1], a[2] }
    ' "$LOGDIR/topo.log")
    declare -A legend
    local kind a b c
    while read -r kind a b c; do
        [[ $kind == LEGEND ]] && legend[$a]=$b
    done <<<"$parsed"
    local g nic lvl best_r r
    for g in "${GPU_IDX[@]}"; do
        best_r=99
        while read -r kind a b c; do
            [[ $kind == LINK && $a == "GPU$g" ]] || continue
            nic=${legend[$b]:-$b}
            [[ " ${ACTIVE_RDMA[*]} " == *" $nic "* ]] || continue
            r=$(nic_rank "$c")
            if ((r < best_r)); then best_r=$r; BEST_NIC[$g]=$nic; BEST_LVL[$g]=$c; fi
        done <<<"$parsed"
    done
    for g in "${GPU_IDX[@]}"; do
        nic=${BEST_NIC[$g]:-}
        lvl=${BEST_LVL[$g]:-}
        if [[ -z $nic ]]; then
            warn "GPU$g: no active RDMA NIC found in 'nvidia-smi topo -m'" "See $LOGDIR/topo.log"
        elif [[ $lvl == PIX || $lvl == PXB ]]; then
            pass "GPU$g -> $nic is $lvl (same PCIe switch)"
        elif [[ $lvl == PHB ]]; then
            warn "GPU$g -> $nic is PHB (via CPU host bridge)" "Works, but peer-to-peer goes through the root complex; bandwidth depends on the CPU"
        else
            warn "GPU$g -> nearest active NIC $nic is $lvl" "Cross-NUMA/socket path: NCCL won't use GDR by default (NCCL_NET_GDR_LEVEL) and bandwidth suffers; prefer a NIC under the same switch"
        fi
    done
    if [[ -z $RDMA_DEV ]]; then
        RDMA_DEV=${BEST_NIC[$GPU_ID]:-${ACTIVE_RDMA[0]:-}}
    fi

    # --- IOMMU mode for GPUs and RDMA NICs
    local bdf type devs=() bad=()
    for g in "${GPU_IDX[@]}"; do devs+=("GPU$g=${GPU_BDF[$g]}"); done
    for nic in "${ACTIVE_RDMA[@]}"; do devs+=("$nic=${RDMA_BDF[$nic]}"); done
    local item modes=""
    for item in "${devs[@]}"; do
        bdf=${item#*=}
        if [[ -e /sys/bus/pci/devices/$bdf/iommu_group ]]; then
            type=$(cat "/sys/bus/pci/devices/$bdf/iommu_group/type" 2>/dev/null || echo unknown)
        else
            type=off
        fi
        modes+="${item%%=*}:$type "
        [[ $type == DMA* ]] && bad+=("${item%%=*}")
    done
    vdetail "IOMMU: $modes"
    if [[ ${#bad[@]} -gt 0 ]]; then
        fail "IOMMU is translating DMA for: ${bad[*]}" "GDS/GDR need the IOMMU off or in passthrough: add 'iommu=pt' (plus intel_iommu=on / amd_iommu=on if needed) to the kernel cmdline and reboot"
    else
        pass "IOMMU off or passthrough for GPUs and NICs ($(tr ' ' '\n' <<<"$modes" | cut -d: -f2 | sort -u | xargs))"
    fi

    # --- ACS on PCIe switch downstream ports above GPUs/NICs
    if [[ $IS_VM -eq 1 ]]; then
        info "ACS check skipped in a VM (must be checked on the hypervisor)"
    elif [[ $EUID -ne 0 ]]; then
        skip "ACS check needs root (lspci capabilities)"
    elif ! have lspci; then
        skip "lspci not installed (pciutils)"
    else
        local bridges=() br acs_on=()
        for item in "${devs[@]}"; do
            bdf=${item#*=}
            mapfile -t -O "${#bridges[@]}" bridges < <(readlink -f "/sys/bus/pci/devices/$bdf" |
                grep -oE '[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]' | head -n -1)
        done
        for br in $(printf '%s\n' "${bridges[@]}" | sort -u); do
            local out
            out=$(lspci -vvv -s "$br" 2>/dev/null)
            grep -q 'Downstream Port' <<<"$out" || continue
            grep -q 'ACSCtl:.*SrcValid+' <<<"$out" && acs_on+=("$br")
        done
        if [[ ${#acs_on[@]} -gt 0 ]]; then
            warn "ACS enabled on PCIe switch port(s): ${acs_on[*]}" "ACS forces peer-to-peer traffic up to the root complex (slow or broken GPUDirect). Disable ACS in BIOS or with setpci at boot; see docs/blockers.md#acs"
        else
            pass "ACS not redirecting P2P on PCIe switch ports above GPUs/NICs"
        fi
    fi

    # --- Link width
    local cw mw narrow=()
    for item in "${devs[@]}"; do
        bdf=${item#*=}
        cw=$(cat "/sys/bus/pci/devices/$bdf/current_link_width" 2>/dev/null)
        mw=$(cat "/sys/bus/pci/devices/$bdf/max_link_width" 2>/dev/null)
        [[ -n $cw && -n $mw && $cw =~ ^[0-9]+$ && $mw =~ ^[0-9]+$ && $cw -lt $mw ]] && narrow+=("${item%%=*}:x$cw/x$mw")
    done
    if [[ ${#narrow[@]} -gt 0 ]]; then
        warn "PCIe link trained below max width: ${narrow[*]}" "Reseat the card / check riser and slot wiring"
    else
        pass "PCIe links at full width"
    fi
}

check_gdr() {
    section "GPUDirect RDMA"
    if [[ -d /sys/module/nvidia_peermem ]]; then
        PEERMEM=1
        pass "nvidia_peermem module loaded"
    elif [[ -d /sys/module/nv_peer_mem ]]; then
        PEERMEM=1
        pass "Legacy nv_peer_mem module loaded"
    elif modinfo nvidia_peermem >/dev/null 2>&1; then
        warn "nvidia_peermem installed but not loaded" "modprobe nvidia_peermem; persist it in /etc/modules-load.d/gpudirect.conf (install-deps.sh does). 'Invalid argument' means the driver wasn't built against MLNX/DOCA-OFED"
        # Trial load: shows whether it *can* load (and why not). If it does, keep it for this
        # run so the GPUDirect RDMA and GDS tests use it, and unload it on exit (cleanup).
        if [[ $EUID -eq 0 ]]; then
            local err kmsg hint mark
            mark=$(kmsg_mark)
            PEERMEM_TRIAL=1   # before loading: a Ctrl-C during modprobe must still unload it
            if run peermem-trial-load 30 modprobe nvidia_peermem; then
                PEERMEM=1
                info "Loaded nvidia_peermem for this run's tests (unloaded again at exit)" "It loads fine, so it only needs loading at boot: /etc/modules-load.d/gpudirect.conf"
            else
                PEERMEM_TRIAL=0
                err=$(grep -v '^\$' "$LOGDIR/peermem-trial-load.log" | head -1)
                # only what this load attempt logged, not older failures
                kmsg=$(kmsg_since "$mark" | grep 'nvidia_peermem:')
                printf '%s\n' "--- dmesg from this load attempt:" "$kmsg" >>"$LOGDIR/peermem-trial-load.log"
                if grep -qE 'disagrees about version of symbol ib_(un)?register_peer_memory_client' <<<"$kmsg"; then
                    local nvv
                    nvv=$(timeout 30 dkms status nvidia -k "$(uname -r)" 2>/dev/null | grep -E ': installed' | sed -nE 's|^nvidia/([^,:]+)[,:].*|\1|p' | head -1)
                    hint="It was built against a different version of the OFED module that exports ib_register_peer_memory_client (ib_core or ib_uverbs). Rebuild the NVIDIA DKMS module now OFED is installed: install-deps.sh does this, or dkms build --force nvidia/${nvv:-<version>} -k $(uname -r) then dkms install --force nvidia/${nvv:-<version>} -k $(uname -r) ('dkms install --force' alone only reinstalls the old build). Then modprobe nvidia_peermem. (If OFED was upgraded since boot, reboot first: the old ib_core may still be loaded.) If a rebuild doesn't change this, the build isn't using the installed OFED's symbols or a different ib_core is loaded: see $LOGDIR/diag/peermem-build.log"
                elif grep -q 'disagrees about version of symbol' <<<"$kmsg"; then
                    hint="It doesn't match a loaded module ($(sed -n 's/.*disagrees about version of symbol \([^ ]*\).*/\1/p' <<<"$kmsg" | head -1)): rebuild the NVIDIA driver DKMS modules for $(uname -r), or reboot if the driver was updated since boot"
                elif grep -q 'Unknown symbol ib_' <<<"$kmsg"; then
                    hint="The loaded ib_core doesn't export the peer-memory API: the inbox RDMA stack is loaded rather than OFED's, or there is no OFED. install-deps.sh diagnoses which (often: update-initramfs -u, then reboot)"
                else
                    hint="Usually means it wasn't built against the running MLNX/DOCA-OFED: rebuild the NVIDIA driver DKMS after OFED (install-deps.sh does)"
                fi
                fail "nvidia_peermem fails to load: ${err:-see log}" "$hint. Log: $LOGDIR/peermem-trial-load.log"
            fi
        fi
    else
        info "nvidia_peermem not installed"
    fi

    # DMA-BUF: kernel >= 5.12, open GPU kernel modules, rdma-core with ibv_reg_dmabuf_mr
    local kv libv dmabuf_lib=0
    kv=$(uname -r | cut -d- -f1)
    libv=$(ldconfig -p 2>/dev/null | awk '/libibverbs\.so\.1 /{print $NF; exit}')
    [[ -n $libv ]] && grep -qa ibv_reg_dmabuf_mr "$libv" && dmabuf_lib=1
    if ver_ge "$kv" 5.12 && [[ $OPEN_KMOD -eq 1 && $dmabuf_lib -eq 1 ]]; then
        DMABUF=1
        if [[ $IS_VGPU -eq 1 ]]; then
            info "DMA-BUF prerequisites present (kernel $kv, open modules, rdma-core), but vGPUs usually don't support it" "The functional test below decides"
        else
            pass "DMA-BUF GPUDirect RDMA supported (kernel $kv, open modules, rdma-core)"
        fi
    else
        local why=()
        ver_ge "$kv" 5.12 || why+=("kernel < 5.12")
        [[ $OPEN_KMOD -eq 1 ]] || why+=("not using open GPU kernel modules")
        [[ $dmabuf_lib -eq 1 ]] || why+=("libibverbs lacks ibv_reg_dmabuf_mr")
        info "DMA-BUF path unavailable: ${why[*]}"
    fi

    if [[ $PEERMEM -eq 1 || $DMABUF -eq 1 ]]; then
        local m=()
        [[ $PEERMEM -eq 1 ]] && m+=(peermem)
        [[ $DMABUF -eq 1 ]] && m+=(dmabuf)
        if [[ $IS_VGPU -eq 1 && $PEERMEM -eq 0 ]]; then
            warn "GPUDirect RDMA mechanism: only DMA-BUF, which vGPUs usually don't support" "Get nvidia_peermem loading; the functional test below shows whether DMA-BUF works"
        else
            pass "GPUDirect RDMA mechanism available: ${m[*]}$([[ $PEERMEM_TRIAL -eq 1 ]] && echo ' (nvidia_peermem loaded for this run only)')"
        fi
    else
        fail "No GPUDirect RDMA mechanism (neither nvidia_peermem nor DMA-BUF)" "Load nvidia_peermem (needs DOCA/MLNX-OFED) or switch to the open GPU kernel modules for DMA-BUF; see docs/blockers.md"
    fi

    if [[ $RUN_FUNC -eq 0 ]]; then skip "Functional GDR tests skipped (--no-func)"; return; fi
    if [[ $HAVE_GPU -eq 0 || -z $RDMA_DEV ]]; then skip "Functional GDR test needs a GPU and an active RDMA device"; return; fi
    gdr_perftest
    gdr_nccl
}

# Pick a RoCE v2 IPv4 GID index for Ethernet link layer
roce_gid_index() {
    local dev=$1 port=$2 t i gid
    for t in /sys/class/infiniband/"$dev"/ports/"$port"/gid_attrs/types/*; do
        i=${t##*/}
        [[ $(cat "$t" 2>/dev/null) == "RoCE v2" ]] || continue
        gid=$(cat "/sys/class/infiniband/$dev/ports/$port/gids/$i" 2>/dev/null)
        [[ $gid == 0000:0000:0000:0000:0000:ffff:* ]] && { echo "$i"; return; }
    done
}

gdr_perftest() {
    if ! have ib_write_bw; then
        warn "perftest (ib_write_bw) not installed - functional GDR test skipped" "Install perftest built with CUDA support; see docs/blockers.md#perftest"
        return
    fi
    local helptxt
    helptxt=$(ib_write_bw --help 2>&1)
    if ! grep -q -- '--use_cuda' <<<"$helptxt"; then
        warn "ib_write_bw was built without CUDA support - functional GDR test skipped" "Rebuild perftest: ./configure CUDA_H_PATH=$CUDA_HOME/include/cuda.h && make"
        return
    fi
    local port=${RDMA_PORT[$RDMA_DEV]:-1} extra=() modes=() mode
    if [[ ${RDMA_LL[$RDMA_DEV]:-} == Ethernet ]]; then
        local gi
        gi=$(roce_gid_index "$RDMA_DEV" "$port")
        [[ -n $gi ]] && extra+=(-x "$gi")
    fi
    [[ $PEERMEM -eq 1 ]] && modes+=(peermem)
    [[ $DMABUF -eq 1 ]] && grep -q -- '--use_cuda_dmabuf' <<<"$helptxt" && modes+=(dmabuf)
    [[ ${#modes[@]} -eq 0 ]] && modes=(peermem)   # try anyway to show the failure

    for mode in "${modes[@]}"; do
        local cuda=(--use_cuda="$GPU_ID") tcp=$((18515 + RANDOM % 2000)) bw
        [[ $mode == dmabuf ]] && cuda+=(--use_cuda_dmabuf)
        local args=(-d "$RDMA_DEV" -i "$port" "${cuda[@]}" -s 1048576 -n 5000 --report_gbits -F -p "$tcp" "${extra[@]}")
        run "perftest-$mode-server" 90 ib_write_bw "${args[@]}" &
        PERF_PID=$!
        sleep 2
        run "perftest-$mode-client" 60 ib_write_bw "${args[@]}" 127.0.0.1
        local rc=$?
        wait "$PERF_PID" 2>/dev/null
        PERF_PID=""
        bw=$(awk '$1=="1048576" {print $4}' "$LOGDIR/perftest-$mode-client.log" | tail -1)
        if [[ $rc -eq 0 && -n $bw ]]; then
            GDR_FUNC=PASS
            pass "ib_write_bw GPU$GPU_ID<->GPU$GPU_ID loopback via $RDMA_DEV ($mode): $bw Gb/s" "Loopback stays inside the HCA; use tools/gdr-perftest-2node.sh for a real link test"
        else
            [[ $GDR_FUNC == PASS ]] || GDR_FUNC=FAIL
            local plogs=("$LOGDIR/perftest-$mode-server.log" "$LOGDIR/perftest-$mode-client.log")
            local pwhy="" hint="" vg=""
            [[ $IS_VGPU -eq 1 ]] && vg=" (on a vGPU this needs P2P enabled/supported for the vGPU: docs/blockers.md#nvidia-vgpu)"
            if grep -qs 'DMA-BUF is not supported on this GPU' "${plogs[@]}"; then
                pwhy=": CUDA says DMA-BUF is not supported on this GPU"
                hint="GPUDirect RDMA has to use nvidia_peermem here."
            elif grep -qsE "Couldn't allocate MR|ibv_reg_mr failed|Failed to register" "${plogs[@]}"; then
                pwhy=": GPU memory can't be registered with the NIC"
                if [[ $mode == peermem && $PEERMEM -eq 1 ]]; then
                    hint="nvidia_peermem is loaded, so the driver refused to pin GPU memory for P2P$vg. Check dmesg."
                elif [[ $mode == peermem ]]; then
                    hint="nvidia_peermem isn't loaded: fix that first."
                else
                    hint="The NIC couldn't import the GPU's DMA-BUF$vg. Check dmesg."
                fi
            fi
            hint+="${hint:+ }See $LOGDIR/perftest-$mode-{server,client}.log"
            fail "ib_write_bw with GPU memory ($mode) failed on $RDMA_DEV${pwhy:-}" "$hint"
            vdetail "$(tail -3 "$LOGDIR/perftest-$mode-client.log")"
        fi
    done
}

gdr_nccl() {
    local bin=""
    if [[ -n $NCCL_TESTS && -x $NCCL_TESTS/all_reduce_perf ]]; then
        bin=$NCCL_TESTS/all_reduce_perf
    elif have all_reduce_perf; then
        bin=$(command -v all_reduce_perf)
    fi
    if [[ -z $bin ]]; then
        vdetail "nccl-tests not found; NCCL GDR check skipped (use --nccl-tests DIR)"
        return
    fi
    if [[ ${#GPU_IDX[@]} -lt 2 ]]; then
        skip "NCCL GDR check needs >= 2 GPUs"
        return
    fi
    # Disable P2P and SHM so the two local GPUs must talk through the NIC.
    run nccl 180 env NCCL_DEBUG=INFO NCCL_DEBUG_SUBSYS=INIT,NET NCCL_P2P_DISABLE=1 NCCL_SHM_DISABLE=1 \
        "$bin" -b 64M -e 64M -g 2
    local rc=$?
    if [[ $rc -ne 0 ]]; then
        fail "NCCL all_reduce over the NIC failed" "See $LOGDIR/nccl.log"
    elif grep -qE 'via NET/IB/[0-9]+(\([0-9]+\))?/GDRDMA' "$LOGDIR/nccl.log"; then
        GDR_FUNC=PASS
        pass "NCCL uses GPUDirect RDMA (NET/IB/.../GDRDMA)"
    elif grep -q 'via NET/' "$LOGDIR/nccl.log"; then
        warn "NCCL uses the network but not GDRDMA" "Check 'GPU Direct RDMA' lines in $LOGDIR/nccl.log; often GPU-NIC distance exceeds NCCL_NET_GDR_LEVEL"
    else
        warn "Could not tell which NCCL transport was used" "See $LOGDIR/nccl.log"
    fi
}

check_gds() {
    section "GPUDirect Storage"
    local d
    for d in "$CUDA_HOME/gds/tools" /usr/local/cuda/gds/tools /usr/local/cuda-*/gds/tools; do
        [[ -z $GDSIO && -x $d/gdsio ]] && GDSIO=$d/gdsio
        if [[ -z $GDSCHECK ]]; then
            [[ -x $d/gdscheck ]] && GDSCHECK=$d/gdscheck
            [[ -z $GDSCHECK && -x $d/gdscheck.py ]] && GDSCHECK=$d/gdscheck.py
        fi
    done
    [[ -z $GDSIO ]] && have gdsio && GDSIO=$(command -v gdsio)
    [[ -z $GDSCHECK ]] && have gdscheck && GDSCHECK=$(command -v gdscheck)

    if grep -q 'libcufile\.so' <<<"$(ldconfig -p 2>/dev/null)"; then
        pass "libcufile installed"
    else
        fail "libcufile not found" "Install GDS from the NVIDIA CUDA apt repo: apt install nvidia-gds (or nvidia-gds-<cuda-ver>)"
    fi
    [[ -n $GDSIO ]] && pass "gdsio found: $GDSIO" || warn "gdsio not found" "Part of the nvidia-gds package ($CUDA_HOME/gds/tools/gdsio)"

    if [[ -d /sys/module/nvidia_fs ]]; then
        pass "nvidia-fs module loaded ($(awk '{print $NF; exit}' /proc/driver/nvidia-fs/version 2>/dev/null))"
        if grep -q 'Mellanox PeerDirect Supported: False' /proc/driver/nvidia-fs/stats 2>/dev/null; then
            fail "nvidia-fs reports 'Mellanox PeerDirect Supported: False'" "Install DOCA/MLNX-OFED first, then rebuild nvidia-fs (dkms autoinstall or reinstall nvidia-fs-dkms) and load nvidia_peermem"
        fi
        ls /dev/nvidia-fs* >/dev/null 2>&1 || fail "/dev/nvidia-fs* device nodes missing" "Reload nvidia-fs; in containers pass /dev/nvidia-fs* through"
    elif modinfo nvidia-fs >/dev/null 2>&1; then
        fail "nvidia-fs installed but not loaded" "modprobe nvidia-fs; then restart the Weka client (weka local restart) so it registers with nvidia-fs"
    else
        fail "nvidia-fs kernel module not installed" "apt install nvidia-fs-dkms (from the CUDA repo); WekaFS GDS needs it"
    fi

    # cufile.json
    if [[ ! -r $CUFILE_JSON ]]; then
        fail "cufile.json not found at $CUFILE_JSON" "Installed by libcufile; set CUFILE_ENV_PATH_JSON if it lives elsewhere"
    else
        local cfg
        cfg=$(python3 "$CUFILE_PY" show "$CUFILE_JSON" 2>&1)
        if grep -q '^ERROR=' <<<"$cfg" || [[ -z $cfg ]]; then
            fail "Cannot parse $CUFILE_JSON: ${cfg#ERROR=}"
        else
            pass "cufile.json parsed: $CUFILE_JSON"
            local compat addrs wekaw
            compat=$(sed -n 's/^allow_compat_mode=//p' <<<"$cfg")
            addrs=$(sed -n 's/^rdma_dev_addr_list=//p' <<<"$cfg")
            wekaw=$(sed -n 's/^weka_rdma_write_support=//p' <<<"$cfg")
            vdetail "$(tr '\n' ' ' <<<"$cfg")"

            if [[ -z $addrs ]]; then
                fail "rdma_dev_addr_list is empty in cufile.json" "WekaFS GDS uses cuFile userspace RDMA: list the IPv4 addresses of this client's RDMA NICs (see docs/weka-gds-setup.md)"
            else
                local ip ifc rl
                for ip in ${addrs//,/ }; do
                    ifc=$(ip -o -4 addr show 2>/dev/null | awk -v ip="$ip" '{split($4, a, "/"); if (a[1]==ip) {print $2; exit}}')
                    if [[ -z $ifc ]]; then
                        fail "rdma_dev_addr_list: $ip is not configured on this host" "Each node needs its own cufile.json listing its own NIC IPs"
                        continue
                    fi
                    rl=$(rdma link show 2>/dev/null | awk -v n="$ifc" '{for (i=1;i<NF;i++) if ($i=="netdev" && $(i+1)==n) print $2, $4}' | head -1)
                    if [[ -z $rl ]]; then
                        fail "rdma_dev_addr_list: $ip ($ifc) is not on an RDMA device"
                    elif [[ $rl == *ACTIVE* ]]; then
                        pass "rdma_dev_addr_list: $ip -> $ifc -> ${rl%% *} (ACTIVE)"
                    else
                        fail "rdma_dev_addr_list: $ip -> $ifc -> ${rl%% *} is not ACTIVE"
                    fi
                done
            fi
            if [[ $compat == true ]]; then
                warn "allow_compat_mode=true" "If GDS fails cuFile silently falls back to slow CPU bounce-buffer I/O; this tool disables it during the functional test"
            fi
            if [[ $wekaw != true ]]; then
                warn "fs.weka.rdma_write_support is not true" "GDS writes to WekaFS will go via the compat path; set it to true for GPU-direct writes"
            else
                pass "fs.weka.rdma_write_support=true"
            fi
        fi
    fi

    # gdscheck -p
    if [[ -z $GDSCHECK ]]; then
        warn "gdscheck not found" "Part of nvidia-gds ($CUDA_HOME/gds/tools/gdscheck)"
    else
        run gdscheck 120 "$GDSCHECK" -p
        local g=$LOGDIR/gdscheck.log line
        line=$(grep -iE '^\s*WekaFS\s*:' "$g" | head -1 | sed 's/^ *//')
        if [[ $line == *": Supported"* ]]; then
            pass "gdscheck: $line"
        elif [[ -n $line ]]; then
            fail "gdscheck: $line" "Usual causes: nvidia-fs loaded after the Weka client started (weka local restart), empty rdma_dev_addr_list, client in UDP mode, missing peer-memory"
        else
            warn "gdscheck output has no WekaFS line" "See $g"
        fi
        line=$(grep -iE '^\s*Userspace RDMA\s*:' "$g" | head -1 | sed 's/^ *//')
        if [[ $line == *": Supported"* ]]; then pass "gdscheck: $line"
        elif [[ -n $line ]]; then fail "gdscheck: $line" "Needs rdma_dev_addr_list, active RDMA NICs and nvidia_peermem/PeerDirect"
        fi
        line=$(grep -iE 'Mellanox PeerDirect\s*:' "$g" | head -1 | sed 's/^[ -]*//')
        if [[ $line == *Enabled* ]]; then pass "gdscheck: $line"
        elif [[ -n $line ]]; then fail "gdscheck: $line" "Load nvidia_peermem (requires DOCA/MLNX-OFED)"
        fi
        if grep -q 'Platform verification succeeded' "$g"; then
            pass "gdscheck: platform verification succeeded"
        elif grep -qi 'Platform verification error' "$g"; then
            fail "gdscheck: platform verification error" "See $g"
        fi
    fi
}

check_weka() {
    section "WekaFS"
    if ! have weka; then
        fail "weka CLI not found" "Install/mount the Weka client (see docs/weka-gds-setup.md)"
    else
        pass "weka CLI: $(weka version 2>/dev/null | awk '/^\*/{print $2; exit}')"
        run weka-local-ps 30 weka local ps
        if grep -q 'Running' "$LOGDIR/weka-local-ps.log"; then
            pass "Weka client container(s) running"
            [[ $VERBOSE -eq 1 ]] && sed 's/^/      /' "$LOGDIR/weka-local-ps.log"
        else
            fail "No running Weka container (weka local ps)" "weka local start; see $LOGDIR/weka-local-ps.log"
        fi
        run weka-local-resources 30 weka local resources
        if grep -qi 'udp' "$LOGDIR/weka-local-resources.log"; then
            fail "Weka client appears to be in UDP mode" "GDS needs the client in DPDK mode with RDMA-capable NICs: remount with -o net=<iface>"
        else
            info "Weka client network config saved to $LOGDIR/weka-local-resources.log (should list dedicated NIC(s), i.e. DPDK mode)"
        fi
    fi

    if grep -qE '^wekafs(io|gw) ' /proc/modules; then
        pass "Weka kernel driver loaded ($(lsmod | awk '/^wekafs/{printf "%s ", $1}'))"
    else
        fail "Weka kernel driver (wekafsio) not loaded"
    fi

    # --- every wekafs mount: mode, writability (via a dedicated directory), space
    local mnts=() srcs=() m src opts i
    while read -r src m opts; do
        m=${m//\\040/ }; m=${m//\\011/$'\t'}; m=${m//\\134/\\}   # /proc/mounts octal escapes
        srcs+=("$src") mnts+=("$m")
        MOUNT_OPTS[$m]=$opts
    done < <(awk '$3=="wekafs" {print $1, $2, $4}' "${GDCHECK_PROC_MOUNTS:-/proc/mounts}" | sort -k2 -u)   # env: test hook
    if [[ ${#mnts[@]} -eq 0 ]]; then
        fail "No wekafs filesystems mounted" "mount -t wekafs -o net=<iface> <backend>/<fs> /mnt/weka (docs/weka-gds-setup.md)"
        return
    fi
    pass "${#mnts[@]} wekafs mount(s) found"

    local usable=() need
    need=$(numfmt --from=iec "$GDSIO_SIZE" 2>/dev/null || echo 1073741824)
    need=$(( (need / 1048576) * (GDSIO_THREADS + 1) + 64 ))
    for i in "${!mnts[@]}"; do
        m=${mnts[$i]}
        opts=${MOUNT_OPTS[$m]}
        local label="$m (fs ${srcs[$i]##*/})" mbad=0 dir avail
        vdetail "$m mount options: $opts"
        if [[ $opts == *net=udp* ]]; then
            fail "$label mounted with net=udp" "UDP mode cannot do GDS; remount with -o net=<rdma-capable-iface>"
            mbad=1
        fi
        if [[ ,$opts, == *,ro,* ]]; then
            fail "$label is mounted read-only"
            continue
        fi
        if dir=$(make_testdir "$m"); then
            avail=$(df -B1M --output=avail "$dir" 2>/dev/null | tail -1 | tr -d ' ')
            if [[ -n $avail && $avail -lt $need ]]; then
                warn "$label: only ${avail} MiB free; gdsio needs ~${need} MiB" "Use --size / --threads to shrink the test"
            else
                pass "$label writable, ${avail:-?} MiB free"
            fi
            TESTDIR_OF[$m]=$dir
            [[ $mbad -eq 0 ]] && usable+=("$m")
        else
            fail "$label: cannot create a test directory" "Check permissions / quota, or pass --weka-mount <writable dir on Weka>"
        fi
    done

    # --- pick where the GDS functional test runs
    if [[ $WEKA_MOUNT == all ]]; then
        for m in "${usable[@]}"; do TESTDIRS+=("${TESTDIR_OF[$m]}"); done
    elif [[ -n $WEKA_MOUNT ]]; then
        if [[ $(findmnt -n -o FSTYPE -T "$WEKA_MOUNT" 2>/dev/null) != wekafs ]]; then
            fail "--weka-mount $WEKA_MOUNT is not on a wekafs mount"
            return
        fi
        m=$(findmnt -n -o TARGET -T "$WEKA_MOUNT")
        if [[ $(cd "$WEKA_MOUNT" 2>/dev/null && pwd) == "$m" && -n ${TESTDIR_OF[$m]:-} ]]; then
            TESTDIRS+=("${TESTDIR_OF[$m]}")
        elif dir=$(make_testdir "$WEKA_MOUNT"); then
            TESTDIRS+=("$dir")
        else
            fail "Cannot create a test directory under $WEKA_MOUNT"
        fi
    elif [[ ${#usable[@]} -eq 1 ]]; then
        TESTDIRS+=("${TESTDIR_OF[${usable[0]}]}")
    elif [[ ${#usable[@]} -gt 1 ]]; then
        local chosen
        mapfile -t chosen < <(choose_mount "${usable[@]}")
        for m in "${chosen[@]}"; do TESTDIRS+=("${TESTDIR_OF[$m]}"); done
    fi
    for dir in "${TESTDIRS[@]}"; do info "GDS I/O test directory: $dir"; done
}

# Create a new, uniquely named directory for test files and remember it for cleanup.
make_testdir() {
    local d
    d="${1%/}/gdcheck-$(hostname -s)-$(date +%Y%m%d-%H%M%S)-$$"
    mkdir -- "$d" 2>/dev/null || return 1
    printf '%s\n' "$d" >>"$LOGDIR/.created-dirs"     # runs in $(...): record for cleanup via a file
    touch -- "$d/.w" 2>/dev/null || return 1
    echo "$d"
}

# Ask which mount to use (stdin is a terminal), else take the first. Prints the choice.
choose_mount() {
    local i ans
    if [[ ! -t 0 ]]; then
        printf '      %s\n' "Several usable wekafs mounts; no terminal to ask, using $1 (use --weka-mount DIR or 'all')" >&2
        echo "$1"
        return
    fi
    {
        echo "      Several wekafs mounts can be used for the GDS I/O test:"
        for i in $(seq 1 $#); do echo "        $i) ${!i}"; done
        echo "        a) all of them"
    } >&2
    while :; do
        read -r -p "      Use which one? [1] " ans </dev/tty
        ans=${ans:-1}
        if [[ $ans == a ]]; then printf '%s\n' "$@"; return; fi
        [[ $ans =~ ^[0-9]+$ && $ans -ge 1 && $ans -le $# ]] && { echo "${!ans}"; return; }
    done
}

nvfs_count() { # nvfs_count Reads|Writes
    awk -v k="$1" '$1==k {for (i=1;i<=NF;i++) if ($i ~ /^n=/) {sub("n=", "", $i); print $i; exit}}' \
        /proc/driver/nvidia-fs/stats 2>/dev/null
}

gdsio_tp() { grep -oE 'Throughput: [0-9.]+ [A-Za-z/]+' "$1" | tail -1 | cut -d' ' -f2-; }
# tp_ratio "A" "B" -> A/B to 1 decimal place, for gdsio throughputs like "3.2 GiB/sec"
tp_ratio() {
    awk -v a="$1" -v b="$2" 'function gib(s,  n, u) {
            n = s + 0; u = s; sub(/^[0-9.]+ */, "", u)
            if (u ~ /^K/) n /= 1048576; else if (u ~ /^M/) n /= 1024; else if (u ~ /^T/) n *= 1024
            return n }
        BEGIN { x = gib(a); y = gib(b); if (x > 0 && y > 0) printf "%.1f\n", x / y }'
}

check_gds_functional() {
    section "GDS functional test"
    if [[ $RUN_FUNC -eq 0 ]]; then skip "Skipped (--no-func)"; return; fi
    if [[ $HAVE_GPU -eq 0 ]]; then skip "No GPU"; return; fi
    if [[ -z $GDSIO ]]; then skip "gdsio not available"; return; fi
    if [[ ${#TESTDIRS[@]} -eq 0 ]]; then skip "No writable WekaFS directory"; return; fi
    if [[ ! -r $CUFILE_JSON ]] || ! python3 "$CUFILE_PY" strict "$CUFILE_JSON" "$LOGDIR/cufile-strict.json" "$LOGDIR" >/dev/null 2>&1; then
        skip "Could not build a strict cufile.json from $CUFILE_JSON"
        return
    fi
    export CUFILE_ENV_PATH_JSON="$LOGDIR/cufile-strict.json"
    info "Using $CUFILE_ENV_PATH_JSON (allow_compat_mode=false, so any fallback to CPU I/O is an error)"
    # A copy with compat mode on, for measuring what applications get if GDS fails here.
    # Its cuFile log goes in a subdirectory: compat-mode messages there are expected.
    COMPAT_JSON="" COMPAT_ORIG=$(python3 "$CUFILE_PY" show "$CUFILE_JSON" 2>/dev/null | sed -n 's/^allow_compat_mode=//p')
    if mkdir -p "$LOGDIR/compat-run" && python3 "$CUFILE_PY" compat "$CUFILE_JSON" "$LOGDIR/cufile-compat.json" "$LOGDIR/compat-run" >/dev/null 2>&1; then
        COMPAT_JSON="$LOGDIR/cufile-compat.json"
    fi

    local ctl=/sys/module/nvidia_fs/parameters/rw_stats_enabled
    if [[ -w $ctl ]]; then
        RW_STATS_ORIG=$(cat "$ctl")
        echo 1 >"$ctl"
    fi

    local dir i ok=1 sfx="" mark pin
    mark=$(kmsg_mark)
    for i in "${!TESTDIRS[@]}"; do
        dir=${TESTDIRS[$i]}
        [[ ${#TESTDIRS[@]} -gt 1 ]] && sfx="-$((i + 1))"
        gds_functional_one "$dir" "$sfx" || ok=0
    done

    # Ignore the properties dump (e.g. 'properties.use_compat_mode : false'), which is
    # always logged; only lines about I/O actually falling back to compat mode count.
    local compat
    compat=$(grep -hiE 'compat' "$LOGDIR"/cufile*.log 2>/dev/null | grep -viE 'properties\.|_compat_mode *:' | head -1 | cut -c1-160)
    [[ -n $compat ]] && warn "cufile log mentions compat mode" "$compat"
    # Kernel messages logged during the GDS I/O (nvidia-fs pinning errors explain cuFile's
    # 'cuFileBufRegister ... nvfs internal driver error')
    kmsg_since "$mark" >"$LOGDIR/gds-dmesg.log"
    pin=$(grep -m1 -oE 'nvfs_pin_gpu_pages[: 0-9]*Error ret -?[0-9]+ invoking [a-z0-9_]+' "$LOGDIR/gds-dmesg.log")
    if [[ -n $pin ]]; then
        local vg="Check BAR1 size and that nvidia-fs was built for this driver (nvidia-fs-dkms)"
        [[ $IS_VGPU -eq 1 ]] && vg="This GPU is a vGPU: it needs P2P enabled/supported for the vGPU on the host (docs/blockers.md#nvidia-vgpu)"
        fail "nvidia-fs can't pin GPU memory: the NVIDIA driver refused (${pin#*Error })" "So cuFile can't register GPU buffers and every GDS I/O fails. $vg. Log: $LOGDIR/gds-dmesg.log"
    fi
    [[ $ok -eq 1 ]] && GDS_FUNC=PASS || GDS_FUNC=FAIL
    unset CUFILE_ENV_PATH_JSON
}

# Drop the page cache (root only) so a read after a write measures storage, not memory
DROPPED_CACHES=0
drop_caches() {   # drop_caches DIR: syncs only DIR's filesystem, bounded, so a hung mount elsewhere can't block
    DROPPED_CACHES=0
    [[ $EUID -eq 0 ]] || return 0
    timeout 60 sync -f "$1" 2>/dev/null && { echo 3 >/proc/sys/vm/drop_caches; } 2>/dev/null && DROPPED_CACHES=1
    return 0
}
# gds_functional_one DIR LOG_SUFFIX -> 0 if all GDS I/O passed in DIR
gds_functional_one() {
    local dir=$1 sfx=$2 where="" r0 w0 r1 w1 rc tp ok=1 gw="" gr="" op g c rt
    local base=(-d "$GPU_ID" -x 0)
    [[ ${#TESTDIRS[@]} -gt 1 ]] && where=" [$(findmnt -n -o TARGET -T "$dir")]"
    [[ -n $where ]] && detail "Testing in $dir"
    r0=$(nvfs_count Reads)
    w0=$(nvfs_count Writes)

    # 1. write with read-back verification
    run "gdsio-verify$sfx" 300 "$GDSIO" -f "$dir/verify.dat" "${base[@]}" -w 1 -s 64M -i 1M -I 1 -V
    rc=$?
    if [[ $rc -eq 0 ]] && ! grep -qiE 'error|mismatch|fail' "$LOGDIR/gdsio-verify$sfx.log"; then
        pass "GDS write + read-back verify (64 MiB) on GPU$GPU_ID$where"
    else
        ok=0
        fail "GDS write/verify failed (rc=$rc)$where" "See $LOGDIR/gdsio-verify$sfx.log and $LOGDIR/cufile*.log"
    fi
    # 2. throughput, write then read (same file layout)
    run "gdsio-write$sfx" 600 "$GDSIO" -D "$dir" "${base[@]}" -w "$GDSIO_THREADS" -s "$GDSIO_SIZE" -i "$GDSIO_IO" -I 1
    rc=$?
    tp=$(gdsio_tp "$LOGDIR/gdsio-write$sfx.log")
    if [[ $rc -eq 0 && -n $tp ]]; then
        pass "GDS write: $tp ($GDSIO_THREADS threads x $GDSIO_SIZE, io $GDSIO_IO)$where"
        gw=$tp
    else
        ok=0
        fail "GDS write throughput test failed (rc=$rc)$where" "See $LOGDIR/gdsio-write$sfx.log"
    fi
    drop_caches "$dir"
    run "gdsio-read$sfx" 600 "$GDSIO" -D "$dir" "${base[@]}" -w "$GDSIO_THREADS" -s "$GDSIO_SIZE" -i "$GDSIO_IO" -I 0
    rc=$?
    tp=$(gdsio_tp "$LOGDIR/gdsio-read$sfx.log")
    if [[ $rc -eq 0 && -n $tp ]]; then
        pass "GDS read:  $tp$where"
        gr=$tp
    else
        ok=0
        fail "GDS read throughput test failed (rc=$rc)$where" "See $LOGDIR/gdsio-read$sfx.log"
    fi
    r1=$(nvfs_count Reads)       # before the non-GDS runs below
    w1=$(nvfs_count Writes)

    # 3. CPU bounce-buffer baseline (-x 2: POSIX I/O into host memory + cudaMemcpy, no cuFile):
    # the speed GDS should beat. Write first, so the read has files even if GDS writes failed.
    local cw="" cr="" mw="" mr="" x
    run "gdsio-write-cpu$sfx" 600 "$GDSIO" -D "$dir" -d "$GPU_ID" -x 2 -w "$GDSIO_THREADS" -s "$GDSIO_SIZE" -i "$GDSIO_IO" -I 1
    cw=$(gdsio_tp "$LOGDIR/gdsio-write-cpu$sfx.log")
    # The read must come from Weka, not the page cache the write just filled: drop the cache first
    drop_caches "$dir"
    local otrace="$LOGDIR/gdsio-read-cpu$sfx.openat" cache=""
    run "gdsio-read-cpu$sfx" 600 "$GDSIO" -D "$dir" -d "$GPU_ID" -x 2 -w "$GDSIO_THREADS" -s "$GDSIO_SIZE" -i "$GDSIO_IO" -I 0
    cr=$(gdsio_tp "$LOGDIR/gdsio-read-cpu$sfx.log")
    # Which open() flags gdsio uses (O_DIRECT bypasses the cache): a separate short traced run, so
    # ptrace doesn't slow the measured one
    if command -v strace >/dev/null 2>&1; then
        run "gdsio-read-cpu-probe$sfx" 60 strace --seccomp-bpf -f -qq -e trace=openat -o "$otrace" \
            "$GDSIO" -D "$dir" -d "$GPU_ID" -x 2 -w 1 -s 64M -i "$GDSIO_IO" -I 0
        if [[ -s $otrace ]]; then
            case $(awk -v d="$dir/" 'index($0, d) {n++; if (/O_DIRECT/) o++} END {print (o ? "d" : n ? "b" : "")}' "$otrace") in
                d) cache="O_DIRECT" ;;
                b) cache="buffered I/O" ;;
            esac
        fi
    fi
    [[ $DROPPED_CACHES -eq 1 ]] && cache="${cache:+$cache, }page cache dropped first"
    if [[ -n $cw || -n $cr ]]; then
        info "CPU bounce-buffer baseline (gdsio -x 2): write ${cw:-failed}, read ${cr:-failed}$where${cache:+ (read: $cache)}"
        [[ -z $cache ]] && detail "Couldn't drop the page cache (needs root) or check gdsio's open flags (needs strace): the CPU read may have been served from the page cache"
    else
        warn "CPU bounce-buffer baseline failed too$where" "Plain I/O to this Weka directory from the GPU's host buffers doesn't work either. See $LOGDIR/gdsio-*-cpu$sfx.log"
    fi
    # GDS vs baseline
    for x in "write|$gw|$cw" "read|$gr|$cr"; do
        IFS='|' read -r op g c <<<"$x"
        [[ -n $g && -n $c ]] || continue
        rt=$(tp_ratio "$g" "$c")
        [[ -n $rt ]] || continue
        if awk -v r="$rt" 'BEGIN { exit !(r < 0.9) }'; then
            warn "GDS $op is slower than the CPU bounce-buffer path (${rt}x: $g vs $c)$where" \
                "GDS should be at least as fast. Check GPU<->NIC PCIe distance (nvidia-smi topo -m), that cufile.json's rdma_dev_addr_list uses the NIC closest to GPU$GPU_ID, and try a larger --io-size/--threads"
        else
            info "GDS $op is ${rt}x the CPU bounce-buffer path ($g vs $c)$where"
        fi
    done

    # 4. If GDS failed: the same I/O with allow_compat_mode=true, i.e. what cuFile applications
    # get on this node now (assuming cufile.json allows the fallback)
    if [[ ( -z $gw || -z $gr ) && -n $COMPAT_JSON ]]; then
        CUFILE_ENV_PATH_JSON=$COMPAT_JSON run "gdsio-write-compat$sfx" 600 "$GDSIO" -D "$dir" "${base[@]}" -w "$GDSIO_THREADS" -s "$GDSIO_SIZE" -i "$GDSIO_IO" -I 1
        mw=$(gdsio_tp "$LOGDIR/gdsio-write-compat$sfx.log")
        CUFILE_ENV_PATH_JSON=$COMPAT_JSON run "gdsio-read-compat$sfx" 600 "$GDSIO" -D "$dir" "${base[@]}" -w "$GDSIO_THREADS" -s "$GDSIO_SIZE" -i "$GDSIO_IO" -I 0
        mr=$(gdsio_tp "$LOGDIR/gdsio-read-compat$sfx.log")
        local now="This is what cuFile applications get on this node now"
        [[ $COMPAT_ORIG == false ]] && now="This node's cufile.json has allow_compat_mode=false, so applications get errors instead"
        if [[ -n $mw || -n $mr ]]; then
            info "cuFile with compat mode on (GDS falling back to CPU I/O): write ${mw:-failed}, read ${mr:-failed}$where" \
                "$now. Logs: $LOGDIR/gdsio-*-compat$sfx.log, $LOGDIR/compat-run/"
        else
            warn "cuFile I/O fails even with compat mode on$where" \
                "So applications using cuFile fail here rather than falling back to CPU I/O. See $LOGDIR/gdsio-*-compat$sfx.log and $LOGDIR/compat-run/"
        fi
    fi

    if [[ -n $r0 && -n $r1 ]]; then
        if ((r1 > r0 || w1 > w0)); then
            pass "nvidia-fs counters moved (reads +$((r1 - r0)), writes +$((w1 - w0))): I/O took the GDS kernel path$where"
        else
            warn "nvidia-fs read/write counters did not change$where" "Either stats are disabled (rw_stats_enabled=0, run as root) or I/O bypassed nvidia-fs"
        fi
    fi
    return $((1 - ok))
}

# ================================================================ summary ===

sections_fail() { # sections_fail "sec1|sec2|..." -> count of FAILs in those sections
    local r n=0 sec
    for r in "${RESULTS[@]}"; do
        IFS='|' read -r st sec _ <<<"$r"
        [[ $st == FAIL && "|$1|" == *"|$sec|"* ]] && ((n++))
    done
    echo "$n"
}

verdict() { # verdict NAME FAILS FUNC
    local name=$1 f=$2 func=$3
    if [[ $f -gt 0 || $func == FAIL ]]; then
        printf '  %s%s %-22s NOT WORKING%s (%d failing check(s))\n' "$C_R" "$S_FAIL" "$name" "$C_0" "$f"
    elif [[ $func == PASS ]]; then
        printf '  %s%s %-22s WORKING%s (functional test passed)\n' "$C_G" "$S_PASS" "$name" "$C_0"
    else
        printf '  %s%s %-22s UNVERIFIED%s (no failures, but no functional test ran)\n' "$C_Y" "$S_WARN" "$name" "$C_0"
    fi
}

summary() {
    section "Summary"
    printf '  %s%d passed%s, %s%d failed%s, %s%d warnings%s, %d skipped\n' \
        "$C_G" "$N_PASS" "$C_0" "$C_R" "$N_FAIL" "$C_0" "$C_Y" "$N_WARN" "$C_0" "$N_SKIP"
    local r st sec msg hint
    if [[ $N_FAIL -gt 0 || $N_WARN -gt 0 ]]; then
        echo
        for r in "${RESULTS[@]}"; do
            IFS='|' read -r st sec msg hint <<<"$r"
            [[ $st == FAIL ]] && printf '  %s%s%s [%s] %s\n' "$C_R" "$S_FAIL" "$C_0" "$sec" "$msg"
        done
        for r in "${RESULTS[@]}"; do
            IFS='|' read -r st sec msg hint <<<"$r"
            [[ $st == WARN ]] && printf '  %s%s%s [%s] %s\n' "$C_Y" "$S_WARN" "$C_0" "$sec" "$msg"
        done
    fi
    echo
    local common="Platform|GPU|RDMA|PCIe topology"
    [[ $RUN_GDR -eq 1 ]] && verdict "GPUDirect RDMA" "$(sections_fail "$common|GPUDirect RDMA")" "$GDR_FUNC"
    [[ $RUN_GDS -eq 1 ]] && verdict "GPUDirect Storage/Weka" "$(sections_fail "$common|GPUDirect Storage|WekaFS|GDS functional test")" "$GDS_FUNC"
    echo
    echo "  Logs: $LOGDIR"
}

# Extra diagnostics that the checks don't save themselves, so the log bundle has
# everything needed to diagnose a failure from another machine.
# Module-file helpers for peermem_build_diag. Compressed modules are decompressed first:
# kmod may lack zstd/xz support and binutils can't read them at all.
ko_plain() {
    local ko=$1 tmp rc=0
    shift
    case $ko in
        *.zst|*.xz|*.gz)
            tmp=$(mktemp) || return 1
            case $ko in
                *.zst) zstd -qdc "$ko" ;;
                *.xz)  xz -dc "$ko" ;;
                *.gz)  gzip -dc "$ko" ;;
            esac >"$tmp" 2>/dev/null && "$@" "$tmp" || rc=1
            rm -f "$tmp"
            return $rc ;;
        *) "$@" "$ko" ;;
    esac
}
# Section "NAME" of ELF file $2: prints "offset size" (decimal), or nothing
_elf_section() {
    readelf -SW "$2" 2>/dev/null | awk -v n="$1" '{sub(/^ *\[ *[0-9]+\] */, "")} $1 == n {print $4, $5; exit}' \
        | { read -r o z && [[ -n $o ]] && echo "$(( 0x$o )) $(( 0x$z ))"; }
}
# Symbol versions (CRCs) module file $1 expects, read from its __versions section, as
# "0x<crc> <symbol>" lines. Handles the classic fixed 64-byte entries (u64 crc, name) and the
# variable-length ones some kernels use (u32 entry length, u32 crc, name, padded to 4 bytes),
# which kmod 31 (Ubuntu 24.04) can't read.
_elf_import_crcs() {
    local o z
    read -r o z < <(_elf_section __versions "$1") || return 1
    [[ -n $z && $z -gt 8 ]] || return 1
    od -An -v -tu1 -j "$o" -N "$z" "$1" | awk -v size="$z" '
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        function le32(p) { return b[p] + 256 * (b[p+1] + 256 * (b[p+2] + 256 * b[p+3])) }
        function hex(p) { return sprintf("0x%02x%02x%02x%02x", b[p+3], b[p+2], b[p+1], b[p]) }
        END {
            classic = (size % 64 == 0 && b[4] + b[5] + b[6] + b[7] == 0)
            p = 0
            while (p + 8 < size) {
                if (classic) { c = hex(p); step = 64 }
                else { step = le32(p); c = hex(p + 4); if (step < 12 || step % 4 || p + step > size) exit 1 }
                name = ""
                for (q = p + 8; q < p + step && q < size && b[q] != 0; q++) name = name sprintf("%c", b[q])
                print c, name
                p += step
            }
        }'
}
# CRC module file $2 exports for symbol $1, as 0x%08x. Via the __crc_<sym> symbol (into __kcrctab*,
# or absolute before kernel 5.19); else via the export table: __kcrctab* is parallel to __ksymtab*,
# and __ksymtab*'s relocations name the exported (global) symbol of each entry.
_elf_export_crc() {
    local sym=$1 f=$2 val ndx off sec roff ko kz sz esz
    read -r val ndx < <(readelf -sW "$f" | awk -v s="__crc_$sym" '$8 == s {print $2, $7; exit}')
    if [[ -n ${val:-} && -n ${ndx:-} ]]; then
        if [[ $ndx == ABS ]]; then printf '0x%08x\n' $(( 0x$val & 0xffffffff )); return 0; fi
        off=$(readelf -SW "$f" | awk -v n="$ndx" '{sub(/^ *\[ */, ""); sub(/\]/, "")} $1 == n {print $5; exit}')
        [[ -n $off ]] || return 1
        printf '0x%s\n' "$(od -An -tx4 -j $(( 0x$off + 0x$val )) -N4 "$f" | tr -d ' \n')"
        return 0
    fi
    read -r sec roff < <(readelf -rW "$f" 2>/dev/null | awk -v s="$sym" '
        /^Relocation section/ { sec = $3; gsub(/\047/, "", sec) }
        sec ~ /^\.rela__ksymtab(_gpl)?$/ && $5 == s && $6 == "+" && $7 == "0" { print sec, $1; exit }')
    [[ -n ${sec:-} ]] || return 1
    sec=${sec#.rela}
    read -r _ sz < <(_elf_section "$sec" "$f")
    read -r ko kz < <(_elf_section "${sec/ksymtab/kcrctab}" "$f")
    [[ -n ${sz:-} && -n ${kz:-} && $kz -gt 0 ]] || return 1
    esz=$(( sz / (kz / 4) ))
    [[ $esz -gt 0 && $(( 0x$roff % esz )) -eq 0 ]] || return 1
    printf '0x%s\n' "$(od -An -tx4 -j $(( ko + 0x$roff / esz * 4 )) -N4 "$f" | tr -d ' \n')"
}
# Why nvidia_peermem won't load after a rebuild: which module file modprobe picks, the
# ib_register_peer_memory_client version each copy expects, what ib_core exports (on disk and
# loaded), and the OFED Module.symvers / packages / DKMS build log the NVIDIA build used
peermem_build_diag() {
    local k sym=ib_register_peer_memory_client f d ibc
    k=$(uname -r)
    echo "== modprobe resolves nvidia_peermem to: $(modinfo -F filename nvidia_peermem 2>&1)"
    echo "== every nvidia-peermem module for $k (mtime, ${sym} version it expects):"
    while IFS= read -r f; do
        printf '%s  %s  expects %s\n' "$(stat -c %y "$f" | cut -d. -f1)" "$f" \
            "$( { ko_plain "$f" _elf_import_crcs 2>/dev/null || modprobe --dump-modversions "$f" 2>/dev/null; } | awk -v s="$sym" '$2 == s {print $1; f=1} END {if (!f) print "(none: built without OFED)"}')"
    done < <(find /lib/modules/"$k" -name 'nvidia-peermem.ko*' 2>/dev/null)
    ibc=$(modinfo -F filename ib_core 2>/dev/null)
    echo "== ib_core on disk: $ibc"
    echo "   exports $sym version: $(ko_plain "$ibc" _elf_export_crc "$sym" 2>/dev/null || echo "(not found, or unreadable: zstd/xz installed? $(command -v zstd xz | paste -sd' '))")"
    echo "   srcversion on disk: $(modinfo -F srcversion ib_core 2>/dev/null)  loaded: $(cat /sys/module/ib_core/srcversion 2>/dev/null || echo '(not loaded)')"
    echo "   (if these differ, the loaded ib_core is an older copy, e.g. from the initramfs: update-initramfs -u and reboot)"
    echo "== other ib_core modules for $k:"
    find /lib/modules/"$k" -name 'ib_core.ko*' 2>/dev/null
    echo "== initramfs RDMA modules:"
    timeout 60 lsinitramfs /boot/initrd.img-"$k" 2>/dev/null | grep -E '/(ib_core|mlx5_core|mlx_compat)\.ko' || echo "(none, or lsinitramfs unavailable)"
    echo "== OFED Module.symvers ($sym), in the order NVIDIA's build looks:"
    for d in /usr/src/ofa_kernel/"$(uname -m)"/"$k" /usr/src/ofa_kernel/"$k" /usr/src/ofa_kernel/default /var/lib/dkms/mlnx-ofed-kernel; do
        [[ -e $d ]] || { echo "$d: absent"; continue; }
        echo "$d: $(grep -sw "$sym" "$d/Module.symvers" | cut -f1 || true) $(stat -c '%y' "$d/Module.symvers" 2>/dev/null | cut -d. -f1)"
    done
    ls -la /usr/src/ofa_kernel /usr/src/ofa_kernel/"$(uname -m)" 2>/dev/null
    echo "== packages:"
    dpkg -l 2>/dev/null | awk '$1 ~ /^.i/ && $2 ~ /^(mlnx-ofed-kernel|doca-ofed|nvidia-dkms|nvidia-kernel|linux-modules-nvidia|nvidia-driver|nvidia-fs|mlnx-nvidia-peermem)/ {print $1, $2, $3}'
    rpm -qa 2>/dev/null | grep -E '^(mlnx-ofed-kernel|kmod-mlnx|nvidia-driver|kmod-nvidia)' || true
    echo "== dkms status:"
    timeout 60 dkms status 2>&1
    echo "== NVIDIA DKMS build log lines about peermem/OFED:"
    for f in /var/lib/dkms/nvidia/*/build/make.log /var/lib/dkms/nvidia/*/"$k"/*/log/make.log; do
        [[ -r $f ]] || continue
        echo "-- $f ($(stat -c %y "$f" | cut -d. -f1))"
        grep -iE 'peermem|ofa_kernel|KBUILD_EXTRA_SYMBOLS|Module\.symvers' "$f" | head -20
    done
    echo "== kernel messages from nvidia_peermem:"
    dmesg 2>/dev/null | grep -E 'nvidia_peermem' | tail -5
}

collect_diag() {
    local d=diag m
    mkdir -p "$LOGDIR/$d"
    {
        echo "date: $(date -Is)"; echo "args: $GDCHECK_ARGS"
        uname -a; cat /etc/os-release 2>/dev/null; echo; echo "cmdline: $(cat /proc/cmdline)"
        echo "virt: $(systemd-detect-virt 2>/dev/null)"
    } >"$LOGDIR/$d/system.log" 2>&1
    run $d/dmesg 30 dmesg -T
    run $d/lsmod 30 lsmod
    for m in nvidia nvidia_peermem nvidia_fs ib_core mlx5_core; do
        run $d/modinfo-$m 30 modinfo $m
    done
    peermem_build_diag >"$LOGDIR/$d/peermem-build.log" 2>&1
    run $d/nvidia-smi-q 60 nvidia-smi -q
    run $d/nvidia-smi-topo 60 nvidia-smi topo -m
    run $d/lspci-tree 30 lspci -tvnn
    run $d/lspci-vvv 60 lspci -vvvnn
    run $d/ibv_devinfo 30 ibv_devinfo -v
    have ofed_info && run $d/ofed_info 30 ofed_info -s
    run $d/ip-addr 30 ip -br addr
    run $d/limits 30 bash -c 'ulimit -a'
    [[ -f $CUFILE_JSON ]] && cp "$CUFILE_JSON" "$LOGDIR/$d/" 2>/dev/null
    ls /etc/modules-load.d/ /etc/modprobe.d/ >"$LOGDIR/$d/modprobe-dirs.log" 2>&1
    if have weka; then
        run $d/weka-status 60 weka status
        run $d/weka-local-status 60 weka local status
        run $d/weka-local-ps 60 weka local ps
    fi
    if [[ -r /proc/driver/nvidia-fs/stats ]]; then
        cp /proc/driver/nvidia-fs/stats "$LOGDIR/$d/nvidia-fs-stats.log" 2>/dev/null
    fi
    return 0
}

# Tar up a copy of the log directory (next to it) so it's one file to copy off the
# node. Redacted by default; the log directory itself keeps the real values.
make_bundle() {
    local parent base tgz u users=() args=() comps=()
    parent=$(dirname "$LOGDIR") base=$(basename "$LOGDIR")
    STAGE=$(mktemp -d) || { STAGE=""; bundle_error "couldn't create a temporary directory"; return 1; }
    if [[ $REDACT -eq 1 ]]; then
        # self= is this node (always host1). hostname -f can stall on DNS, hence the timeout.
        args=("self=$(hostname -s)" "host=$(timeout 5 hostname -f 2>/dev/null)"
              "domain=$(timeout 5 hostname -d 2>/dev/null)")
        users=("${SUDO_USER:-}" "$(logname 2>/dev/null)")
        mapfile -t -O "${#users[@]}" users < <(awk -F: '$3 >= 1000 && $3 < 65534 {print $1}' /etc/passwd 2>/dev/null)
        # The directories between the Weka mount and the GDS test dir (e.g. 'will' in
        # /userdata/will/gdcheck-...) are usually a username, and their owner often has no
        # local account, so redact the path components themselves (as path components only).
        local d mnt rel
        for d in "${TESTDIRS[@]}"; do
            d=$(dirname "$d")
            mnt=$(stat -c %m "$d" 2>/dev/null) || continue
            rel=${d#"${mnt%/}"/}
            [[ $rel == "$d" ]] && continue
            IFS=/ read -ra comps <<<"$rel"
            users+=("${comps[@]}" "$(stat -c %U "$d" 2>/dev/null)")
        done
        for u in "${users[@]}"; do
            [[ -n $u && $u != root ]] && args+=("user=$u")
        done
        # Never fall back to an unredacted bundle: no redaction, no bundle. -I so Python
        # doesn't import modules from the log dir, which may be writable by others.
        # The redactor prints the (redacted) directory name it wrote under $STAGE.
        if ! base=$(python3 -I "$REDACT_PY" "$LOGDIR" "$STAGE" "$LOGDIR/redaction-map.txt" "$base" "${args[@]}" \
                    2>"$LOGDIR/redact-errors.log") || [[ -z $base || ! -d $STAGE/$base ]]; then
            rm -rf "$STAGE"; STAGE=""
            bundle_error "redaction failed (see $LOGDIR/redact-errors.log)" \
                "Fix that, or re-run with --no-redact to bundle the logs unredacted"
            return 1
        fi
    else
        if ! cp -a "$LOGDIR" "$STAGE/$base"; then
            rm -rf "$STAGE"; STAGE=""
            bundle_error "couldn't copy $LOGDIR"
            return 1
        fi
        rm -f "$STAGE/$base"/{.created-dirs,cufile_tool.py,redact.py,redaction-map.txt,redact-errors.log}
    fi
    tgz="$parent/$base.tgz"
    if tar czf "$tgz" -C "$STAGE" "$base" 2>/dev/null; then
        printf '  %sTo get help, send this file: %s%s\n' "$C_B" "$tgz" "$C_0"
        if [[ $REDACT -eq 1 ]]; then
            echo "  (Redacted: hostnames, usernames in paths, IPs, MACs/GUIDs, serials and UUIDs are"
            echo "   placeholders. $LOGDIR/redaction-map.txt maps them back; keep that file to yourself)"
        else
            echo "  (NOT redacted: it contains hostnames, IPs, hardware serials/GUIDs and paths; no passwords or keys)"
        fi
    else
        rm -f "$tgz"
        rm -rf "$STAGE"; STAGE=""
        bundle_error "tar couldn't write $tgz"
        return 1
    fi
    rm -rf "$STAGE"; STAGE=""
}

bundle_error() { # bundle_error WHY [HINT]
    printf '  %s%s No support bundle made: %s%s\n' "$C_R" "$S_FAIL" "$1" "$C_0" >&2
    [[ -n ${2:-} ]] && printf '      -> %s\n' "$2" >&2
    return 0
}

# =================================================================== main ===
printf '%sgdcheck - GPUDirect RDMA / Storage readiness%s  (%s)\n' "$C_B" "$C_0" "$(date -Is)"
check_platform
check_gpu
check_rdma
check_topology
[[ $RUN_GDR -eq 1 ]] && check_gdr
if [[ $RUN_GDS -eq 1 ]]; then
    check_gds
    check_weka
    check_gds_functional
fi
collect_diag
# The summary is plain printf output, so copy it (minus colours) into the report too
SUMMARY_OUT=$(REPORT="" summary)   # REPORT="": the lines are added below, once
printf '%s\n' "$SUMMARY_OUT"
printf '%s\n' "$SUMMARY_OUT" | sed 's/\x1b\[[0-9;]*m//g' >>"$REPORT"
make_bundle || exit 3

[[ $N_FAIL -gt 0 ]] && exit 1
exit 0
