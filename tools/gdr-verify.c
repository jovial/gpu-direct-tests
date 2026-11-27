/*
 * gdr-verify.c - GPUDirect RDMA data-integrity test between two nodes/VMs.
 *
 * perftest only measures bandwidth: if a broken peer-to-peer path (typical in
 * VMs: host IOMMU / root complex dropping P2P TLPs) loses RDMA writes into GPU
 * memory, perftest still reports success. This program moves known patterns
 * between a buffer on each side (host or GPU memory) and checks every word:
 *
 *   WRITE phase: client fills its buffer, RDMA-WRITEs it into the server's
 *                buffer, server checks it   (NIC reads client mem, writes server mem)
 *   READ  phase: server fills its buffer, client RDMA-READs it into its own
 *                buffer, client checks it   (NIC reads server mem, writes client mem)
 *
 * The destination is poisoned before each transfer, so stale data can't pass.
 *
 * Build:  gcc -O2 -o gdr-verify gdr-verify.c -I$CUDA_HOME/include \
 *             -L$CUDA_HOME/lib64/stubs -lcuda -libverbs
 * Usage:  server:  gdr-verify -d mlx5_0 -m gpu [-g 0] [--dmabuf] [-x GID]
 *         client:  gdr-verify -d mlx5_0 -m gpu [-g 0] [--dmabuf] [-x GID] <server>
 * Output: a final line "RESULT write=OK|FAIL read=OK|FAIL ..." ; exit 0 only if all OK.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <getopt.h>
#include <inttypes.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <cuda.h>
#include <infiniband/verbs.h>

#define POISON 0xA5A5A5A5DEADBEEFull
#define ALIGN (2u << 20)

static struct {
    const char *dev;
    int ib_port, gid_idx, gpu, mem_gpu, dmabuf, iters, port, timeout_s;
    size_t size;
    const char *server;
} o = { NULL, 1, -1, 0, 0, 0, 3, 18700, 30, 64u << 20, NULL };

struct conn_info {
    uint64_t addr, size;
    uint32_t qpn, psn, rkey;
    uint16_t lid;
    uint8_t mtu, mem_gpu;
    uint8_t gid[16];
} __attribute__((packed));

static const char *role;

#define die(...) do { fprintf(stderr, "[%s] ERROR: ", role); fprintf(stderr, __VA_ARGS__); \
                      fprintf(stderr, "\n"); printf("RESULT write=ERROR read=ERROR\n"); exit(1); } while (0)
#define say(...) do { printf("[%s] ", role); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)

static void cu_check(CUresult r, const char *what)
{
    if (r != CUDA_SUCCESS) {
        const char *s = NULL;
        cuGetErrorString(r, &s);
        die("%s: %s", what, s ? s : "unknown CUDA error");
    }
}

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* ------------------------------------------------------------ pattern --- */
static inline uint64_t mix(uint64_t x)
{
    x += 0x9E3779B97F4A7C15ull;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ull;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBull;
    return x ^ (x >> 31);
}

static uint64_t *stage;           /* host staging buffer (or the buffer itself for host mem) */
static void *buf;                 /* registered buffer: host pointer or (void*)CUdeviceptr */
static CUdeviceptr dptr;

static void fill(uint64_t seed, int poison)
{
    size_t n = o.size / 8;
    for (size_t i = 0; i < n; i++)
        stage[i] = poison ? POISON : mix((seed << 40) ^ i);
    if (o.mem_gpu)
        cu_check(cuMemcpyHtoD(dptr, stage, o.size), "cuMemcpyHtoD");
}

/* returns number of bad 64-bit words; reports the first one and how many were never written */
static size_t verify(uint64_t seed, const char *phase)
{
    size_t n = o.size / 8, bad = 0, untouched = 0, first = (size_t)-1;
    if (o.mem_gpu) {
        /* Make writes from the NIC visible to CUDA before reading them back (GPUDirect RDMA
         * consistency rules). Not needed/supported on every platform: ignore NOT_SUPPORTED. */
        CUresult fr = cuFlushGPUDirectRDMAWrites(CU_FLUSH_GPU_DIRECT_RDMA_WRITES_TARGET_CURRENT_CTX,
                                                 CU_FLUSH_GPU_DIRECT_RDMA_WRITES_TO_OWNER);
        if (fr != CUDA_SUCCESS && fr != CUDA_ERROR_NOT_SUPPORTED)
            cu_check(fr, "cuFlushGPUDirectRDMAWrites");
        cu_check(cuMemcpyDtoH(stage, dptr, o.size), "cuMemcpyDtoH");
    }
    for (size_t i = 0; i < n; i++) {
        uint64_t want = mix((seed << 40) ^ i);
        if (stage[i] != want) {
            if (first == (size_t)-1)
                first = i;
            bad++;
            if (stage[i] == POISON)
                untouched++;
        }
    }
    if (bad) {
        uint64_t want = mix((seed << 40) ^ first);
        say("%s: %zu of %zu words wrong (%zu never written); first at byte offset %zu: got 0x%016" PRIx64
            " want 0x%016" PRIx64, phase, bad, n, untouched, first * 8, stage[first], want);
    }
    return bad;
}

/* -------------------------------------------------------------- socket --- */
static void xfer(int fd, void *p, size_t len, int send_)
{
    char *c = p;
    while (len) {
        ssize_t r = send_ ? send(fd, c, len, MSG_NOSIGNAL) : recv(fd, c, len, 0);
        if (r <= 0)
            die("control connection %s failed: %s", send_ ? "send" : "recv", r ? strerror(errno) : "peer closed");
        c += r;
        len -= (size_t)r;
    }
}
static void put32(int fd, uint32_t v) { xfer(fd, &v, 4, 1); }
static uint32_t get32(int fd) { uint32_t v; xfer(fd, &v, 4, 0); return v; }

static int tcp_connect(void)
{
    struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM }, *res, *ai;
    char port[16];
    snprintf(port, sizeof port, "%d", o.port);
    double deadline = now() + o.timeout_s;
    for (;;) {
        int rc = getaddrinfo(o.server, port, &hints, &res);
        if (rc)
            die("getaddrinfo(%s): %s", o.server, gai_strerror(rc));
        for (ai = res; ai; ai = ai->ai_next) {
            int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
            if (fd < 0)
                continue;
            if (connect(fd, ai->ai_addr, ai->ai_addrlen) == 0) {
                freeaddrinfo(res);
                return fd;
            }
            close(fd);
        }
        freeaddrinfo(res);
        if (now() > deadline)
            die("could not connect to %s:%d", o.server, o.port);
        usleep(250000);         /* server may still be starting */
    }
}

static int tcp_accept(void)
{
    int one = 1, lfd = socket(AF_INET6, SOCK_STREAM, 0), fd;
    struct sockaddr_in6 a = { .sin6_family = AF_INET6, .sin6_port = htons(o.port), .sin6_addr = in6addr_any };
    if (lfd < 0)
        die("socket: %s", strerror(errno));
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    if (bind(lfd, (struct sockaddr *)&a, sizeof a) || listen(lfd, 1))
        die("bind/listen on port %d: %s", o.port, strerror(errno));
    say("listening on port %d", o.port);
    struct pollfd pfd = { .fd = lfd, .events = POLLIN };
    int pr = poll(&pfd, 1, o.timeout_s * 1000);       /* don't wait forever if the client died */
    if (pr == 0)
        die("no client connected within %ds (client failed early, or TCP port %d blocked?)", o.timeout_s, o.port);
    if (pr < 0 || (fd = accept(lfd, NULL, NULL)) < 0)
        die("accept: %s", strerror(errno));
    close(lfd);
    return fd;
}

/* --------------------------------------------------------------- verbs --- */
static struct ibv_context *ctx;
static struct ibv_pd *pd;
static struct ibv_cq *cq;
static struct ibv_qp *qp;
static struct ibv_mr *mr;
static struct ibv_port_attr pattr;

static void open_dev(void)
{
    int n;
    struct ibv_device **list = ibv_get_device_list(&n);
    if (!list || !n)
        die("no RDMA devices found");
    for (int i = 0; i < n; i++)
        if (!o.dev || !strcmp(ibv_get_device_name(list[i]), o.dev)) {
            ctx = ibv_open_device(list[i]);
            o.dev = ibv_get_device_name(list[i]);
            break;
        }
    if (!ctx)
        die("RDMA device %s not found or can't be opened", o.dev ? o.dev : "(any)");
    if (ibv_query_port(ctx, o.ib_port, &pattr))
        die("ibv_query_port(%s, %d) failed", o.dev, o.ib_port);
    if (pattr.state != IBV_PORT_ACTIVE)
        die("%s port %d is not ACTIVE", o.dev, o.ib_port);
    if (o.size > pattr.max_msg_sz)
        die("-s %zu MiB is larger than %s's max message size (%u MiB)", o.size >> 20, o.dev, pattr.max_msg_sz >> 20);
    if (pattr.link_layer == IBV_LINK_LAYER_ETHERNET && o.gid_idx < 0)
        die("%s is RoCE: pass a GID index with -x (RoCE v2 IPv4 GID, see show_gids)", o.dev);
    if (!(pd = ibv_alloc_pd(ctx)) || !(cq = ibv_create_cq(ctx, 16, NULL, NULL, 0)))
        die("ibv_alloc_pd/create_cq failed");
}

static void alloc_and_register(void)
{
    int acc = IBV_ACCESS_LOCAL_WRITE | IBV_ACCESS_REMOTE_WRITE | IBV_ACCESS_REMOTE_READ;
    if (posix_memalign((void **)&stage, 4096, o.size))
        die("out of host memory");
    if (!o.mem_gpu) {
        buf = stage;
        if (!(mr = ibv_reg_mr(pd, buf, o.size, acc)))
            die("ibv_reg_mr(host, %zu bytes): %s (memlock limit? ulimit -l)", o.size, strerror(errno));
        say("host memory, %zu MiB, registered on %s", o.size >> 20, o.dev);
        return;
    }

    CUdevice cdev;
    CUcontext cctx;
    char name[128], bus[32];
    setenv("CUDA_DEVICE_ORDER", "PCI_BUS_ID", 0);   /* GPU index = nvidia-smi index */
    cu_check(cuInit(0), "cuInit");
    cu_check(cuDeviceGet(&cdev, o.gpu), "cuDeviceGet");
    cu_check(cuDevicePrimaryCtxRetain(&cctx, cdev), "cuDevicePrimaryCtxRetain");
    cu_check(cuCtxSetCurrent(cctx), "cuCtxSetCurrent");
    cuDeviceGetName(name, sizeof name, cdev);
    cuDeviceGetPCIBusId(bus, sizeof bus, cdev);
    cu_check(cuMemAlloc(&dptr, o.size), "cuMemAlloc");
    unsigned int flag = 1;      /* recommended for GPUDirect RDMA: synchronous memops on this buffer */
    cu_check(cuPointerSetAttribute(&flag, CU_POINTER_ATTRIBUTE_SYNC_MEMOPS, dptr), "cuPointerSetAttribute");
    buf = (void *)(uintptr_t)dptr;

    if (o.dmabuf) {
        int ok = 0, fd = -1;
        cuDeviceGetAttribute(&ok, CU_DEVICE_ATTRIBUTE_DMA_BUF_SUPPORTED, cdev);
        if (!ok)
            die("GPU %d reports no DMA-BUF support (needs the open kernel modules, kernel >= 5.12)", o.gpu);
        cu_check(cuMemGetHandleForAddressRange(&fd, dptr, o.size, CU_MEM_RANGE_HANDLE_TYPE_DMA_BUF_FD, 0),
                 "cuMemGetHandleForAddressRange(DMA_BUF)");
        if (!(mr = ibv_reg_dmabuf_mr(pd, 0, o.size, (uint64_t)dptr, fd, acc)))
            die("ibv_reg_dmabuf_mr(GPU %d): %s (rdma-core/kernel without DMA-BUF MR support?)", o.gpu, strerror(errno));
    } else if (!(mr = ibv_reg_mr(pd, buf, o.size, acc))) {
        die("ibv_reg_mr(GPU %d memory): %s -- nvidia_peermem not loaded? (or try --dmabuf)", o.gpu, strerror(errno));
    }
    say("GPU %d (%s, %s) memory, %zu MiB, registered on %s via %s", o.gpu, name, bus, o.size >> 20, o.dev,
        o.dmabuf ? "DMA-BUF" : "nvidia_peermem");
}

static void create_qp(void)
{
    struct ibv_qp_init_attr ia = {
        .send_cq = cq, .recv_cq = cq, .qp_type = IBV_QPT_RC,
        .cap = { .max_send_wr = 4, .max_recv_wr = 1, .max_send_sge = 1, .max_recv_sge = 1 },
    };
    if (!(qp = ibv_create_qp(pd, &ia)))
        die("ibv_create_qp: %s", strerror(errno));
    struct ibv_qp_attr a = { .qp_state = IBV_QPS_INIT, .pkey_index = 0, .port_num = (uint8_t)o.ib_port,
                             .qp_access_flags = IBV_ACCESS_REMOTE_WRITE | IBV_ACCESS_REMOTE_READ | IBV_ACCESS_LOCAL_WRITE };
    if (ibv_modify_qp(qp, &a, IBV_QP_STATE | IBV_QP_PKEY_INDEX | IBV_QP_PORT | IBV_QP_ACCESS_FLAGS))
        die("QP -> INIT: %s", strerror(errno));
}

static void connect_qp(const struct conn_info *me, const struct conn_info *peer)
{
    struct ibv_qp_attr a = {
        .qp_state = IBV_QPS_RTR,
        .path_mtu = peer->mtu < me->mtu ? peer->mtu : me->mtu,
        .dest_qp_num = peer->qpn, .rq_psn = peer->psn,
        .max_dest_rd_atomic = 1, .min_rnr_timer = 12,
        .ah_attr = { .dlid = peer->lid, .port_num = (uint8_t)o.ib_port },
    };
    if (o.gid_idx >= 0) {
        a.ah_attr.is_global = 1;
        a.ah_attr.grh.sgid_index = (uint8_t)o.gid_idx;
        a.ah_attr.grh.hop_limit = 64;
        memcpy(a.ah_attr.grh.dgid.raw, peer->gid, 16);
    }
    if (ibv_modify_qp(qp, &a, IBV_QP_STATE | IBV_QP_AV | IBV_QP_PATH_MTU | IBV_QP_DEST_QPN | IBV_QP_RQ_PSN |
                                  IBV_QP_MAX_DEST_RD_ATOMIC | IBV_QP_MIN_RNR_TIMER))
        die("QP -> RTR: %s (wrong GID index / peer unreachable on this fabric?)", strerror(errno));
    a.qp_state = IBV_QPS_RTS;
    a.timeout = 14;
    a.retry_cnt = 7;
    a.rnr_retry = 7;
    a.sq_psn = me->psn;
    a.max_rd_atomic = 1;
    if (ibv_modify_qp(qp, &a, IBV_QP_STATE | IBV_QP_TIMEOUT | IBV_QP_RETRY_CNT | IBV_QP_RNR_RETRY |
                                  IBV_QP_SQ_PSN | IBV_QP_MAX_QP_RD_ATOMIC))
        die("QP -> RTS: %s", strerror(errno));
}

/* one RDMA op covering the whole buffer; returns seconds taken, dies on error */
static double rdma_op(enum ibv_wr_opcode op, const struct conn_info *peer, const char *what)
{
    struct ibv_sge sge = { .addr = (uint64_t)(uintptr_t)buf, .length = (uint32_t)o.size, .lkey = mr->lkey };
    struct ibv_send_wr wr = { .wr_id = 1, .sg_list = &sge, .num_sge = 1, .opcode = op,
                              .send_flags = IBV_SEND_SIGNALED,
                              .wr.rdma = { .remote_addr = peer->addr, .rkey = peer->rkey } }, *bad;
    struct ibv_wc wc;
    double t0 = now(), deadline = t0 + o.timeout_s;
    if (ibv_post_send(qp, &wr, &bad))
        die("%s: ibv_post_send: %s", what, strerror(errno));
    int n;
    while ((n = ibv_poll_cq(cq, 1, &wc)) == 0)
        if (now() > deadline)
            die("%s: no completion after %ds (traffic lost on the P2P/RDMA path?)", what, o.timeout_s);
    if (n < 0)
        die("%s: ibv_poll_cq failed", what);
    if (wc.status != IBV_WC_SUCCESS)
        die("%s: completion error: %s (vendor_err 0x%x)", what, ibv_wc_status_str(wc.status), wc.vendor_err);
    return now() - t0;
}

/* --------------------------------------------------------------- main --- */
static void usage(const char *p)
{
    fprintf(stderr,
            "Usage: %s [options] [server-address]   (no address = server)\n"
            "  -d DEV        RDMA device (default: first)\n"
            "  -i PORT       RDMA port number (default 1)\n"
            "  -x IDX        GID index (required for RoCE)\n"
            "  -m host|gpu   memory to use on this side (default host)\n"
            "  -g N          GPU index (default 0)\n"
            "  --dmabuf      register GPU memory via DMA-BUF instead of nvidia_peermem\n"
            "  -s MiB        buffer size in MiB (default 64; rounded up to 2 MiB)\n"
            "  -n N          iterations (default 3)\n"
            "  -p PORT       TCP port for setup (default 18700)\n"
            "  -t SEC        timeout for connect / accept / completions (default 30)\n", p);
    exit(2);
}

int main(int argc, char **argv)
{
    static struct option lo[] = { { "dmabuf", no_argument, 0, 'D' }, { "help", no_argument, 0, 'h' }, { 0, 0, 0, 0 } };
    int c;
    while ((c = getopt_long(argc, argv, "d:i:x:m:g:s:n:p:t:h", lo, NULL)) != -1) {
        switch (c) {
        case 'd': o.dev = optarg; break;
        case 'i': o.ib_port = atoi(optarg); break;
        case 'x': o.gid_idx = atoi(optarg); break;
        case 'm':
            if (!strcmp(optarg, "gpu")) o.mem_gpu = 1;
            else if (!strcmp(optarg, "host")) o.mem_gpu = 0;
            else usage(argv[0]);
            break;
        case 'g': o.gpu = atoi(optarg); break;
        case 'D': o.dmabuf = 1; break;
        case 's': o.size = (size_t)strtoull(optarg, NULL, 10) << 20; break;
        case 'n': o.iters = atoi(optarg); break;
        case 'p': o.port = atoi(optarg); break;
        case 't': o.timeout_s = atoi(optarg); break;
        default: usage(argv[0]);
        }
    }
    if (optind < argc)
        o.server = argv[optind];
    role = o.server ? "client" : "server";
    o.size = (o.size + ALIGN - 1) / ALIGN * ALIGN;
    if (!o.size || o.size > (1ull << 31) || o.iters < 1)
        die("bad size/iterations");
    setvbuf(stdout, NULL, _IOLBF, 0);

    open_dev();
    alloc_and_register();
    create_qp();

    struct conn_info me = { .addr = (uint64_t)(uintptr_t)buf, .size = o.size, .qpn = qp->qp_num,
                            .rkey = mr->rkey, .lid = pattr.lid, .mtu = (uint8_t)pattr.active_mtu,
                            .mem_gpu = (uint8_t)o.mem_gpu }, peer;
    srand48(getpid() ^ (long)time(NULL));
    me.psn = (uint32_t)lrand48() & 0xffffff;
    if (o.gid_idx >= 0) {
        union ibv_gid g;
        if (ibv_query_gid(ctx, o.ib_port, o.gid_idx, &g))
            die("ibv_query_gid(index %d) failed", o.gid_idx);
        memcpy(me.gid, g.raw, 16);
    }

    int fd = o.server ? tcp_connect() : tcp_accept();
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    xfer(fd, &me, sizeof me, 1);
    xfer(fd, &peer, sizeof peer, 0);
    if (peer.size != me.size)
        die("buffer size mismatch with peer (%" PRIu64 " vs %" PRIu64 " bytes): use the same -s on both sides",
            peer.size, me.size);
    connect_qp(&me, &peer);
    say("connected: local %s mem <-> remote %s mem, %d x %zu MiB", o.mem_gpu ? "GPU" : "host",
        peer.mem_gpu ? "GPU" : "host", o.iters, o.size >> 20);

    size_t wbad = 0, rbad = 0;
    double wt = 0, rt = 0;
    for (uint32_t k = 0; k < (uint32_t)o.iters; k++) {
        uint64_t wseed = 2 * k + 1, rseed = 2 * k + 2;
        /* WRITE: client -> server */
        if (o.server) {
            fill(wseed, 0);
            get32(fd);                              /* server poisoned its buffer */
            wt += rdma_op(IBV_WR_RDMA_WRITE, &peer, "RDMA WRITE");
            put32(fd, k);
            size_t b = get32(fd);
            wbad += b;
        } else {
            fill(0, 1);
            put32(fd, k);
            get32(fd);                              /* client's write completed */
            size_t b = verify(wseed, "WRITE into this side");
            if (b) {                                /* late arrival or lost? */
                usleep(200000);
                size_t b2 = verify(wseed, "WRITE re-check after 200ms");
                if (b2 < b) say("some data arrived late: memory ordering issue on the P2P path");
                b = b2;
            }
            wbad += b;
            put32(fd, (uint32_t)(b > UINT32_MAX ? UINT32_MAX : b));
        }
        /* READ: client <- server */
        if (o.server) {
            fill(0, 1);
            get32(fd);                              /* server filled its buffer */
            rt += rdma_op(IBV_WR_RDMA_READ, &peer, "RDMA READ");
            size_t b = verify(rseed, "READ into this side");
            rbad += b;
            put32(fd, (uint32_t)(b > UINT32_MAX ? UINT32_MAX : b));
        } else {
            fill(rseed, 0);
            put32(fd, k);
            rbad += get32(fd);
        }
    }

    double gb = (double)o.size * o.iters / 1e9;
    say("RDMA WRITE client->server: %s, RDMA READ server->client: %s",
        wbad ? "DATA MISMATCH" : "data OK", rbad ? "DATA MISMATCH" : "data OK");
    if (o.server)
        printf("RESULT write=%s read=%s write_GBps=%.2f read_GBps=%.2f\n", wbad ? "FAIL" : "OK",
               rbad ? "FAIL" : "OK", wt > 0 ? gb / wt : 0, rt > 0 ? gb / rt : 0);
    else
        printf("RESULT write=%s read=%s\n", wbad ? "FAIL" : "OK", rbad ? "FAIL" : "OK");

    ibv_destroy_qp(qp);
    ibv_dereg_mr(mr);
    ibv_destroy_cq(cq);
    ibv_dealloc_pd(pd);
    ibv_close_device(ctx);
    if (o.mem_gpu)
        cuMemFree(dptr);
    close(fd);
    return (wbad || rbad) ? 1 : 0;
}
