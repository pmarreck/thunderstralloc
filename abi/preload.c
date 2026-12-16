/*
 * Allocation recording for unmodified programs on Linux with glibc:
 *
 *   LD_PRELOAD=.../libthunderstralloc_preload.so TSA_RECORD=run.%p.tsa program ...
 *
 * Interposes malloc and its relatives, forwards each call to glibc's own
 * entry points (__libc_malloc and so on, so no dlsym is needed), records it
 * through the analysis C interface, and writes the TSA1 export when the
 * process exits. The recorder lives in mmap'd memory and nothing here calls
 * malloc, so recording cannot recurse.
 *
 * Environment:
 *   TSA_RECORD       output path; every "%p" becomes the process ID. Without
 *                    it, nothing is recorded.
 *   TSA_MAX_EVENTS   event log capacity (default 16777216, 192 MiB of log,
 *                    reserved but touched only as it fills)
 *   TSA_MAX_LIVE     live blocks tracked (default 1048576)
 *   TSA_MAX_THREADS  threads given their own lane (default 64)
 *
 * An existing file is never replaced: the export then goes to PATH.PID.
 * Allocations made before this library's constructor runs, or by other
 * libraries' destructors after its own, are not recorded; releases of them
 * count as unknown. A forked child keeps recording into its own copy and
 * writes its own export, which includes the parent's history before fork.
 */
#define _GNU_SOURCE
#include <thunderstralloc_analysis.h>

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

extern void *__libc_malloc(size_t);
extern void __libc_free(void *);
extern void *__libc_calloc(size_t, size_t);
extern void *__libc_realloc(void *, size_t);
extern void *__libc_memalign(size_t, size_t);

#define MALLOC_ALIGN 16

static tsa_recorder *recorder;

static tsa_recorder *active(void) { return __atomic_load_n(&recorder, __ATOMIC_ACQUIRE); }
static uint64_t token(void) { return (uint64_t)pthread_self(); }

static void say(const char *a, const char *b) {
    ssize_t ignored = write(2, a, strlen(a));
    if (b) ignored = write(2, b, strlen(b));
    ignored = write(2, "\n", 1);
    (void)ignored;
}

static uint64_t env_u64(const char *name, uint64_t fallback) {
    const char *s = getenv(name);
    if (!s || !*s) return fallback;
    uint64_t v = 0;
    for (; *s; s++) {
        if (*s < '0' || *s > '9') return fallback;
        v = v * 10 + (uint64_t)(*s - '0');
    }
    return v;
}

static char *decimal(char *end, uint64_t v) {
    *--end = 0;
    do *--end = (char)('0' + v % 10); while (v /= 10);
    return end;
}

__attribute__((constructor)) static void start(void) {
    if (!getenv("TSA_RECORD")) return;
    tsa_config c = {TSA_ABI_VERSION, (uint32_t)env_u64("TSA_MAX_THREADS", 64), env_u64("TSA_MAX_EVENTS", 1u << 24),
                    env_u64("TSA_MAX_LIVE", 1u << 20)};
    size_t n = tsa_recorder_bytes(&c);
    if (n == 0) return say("thunderstralloc: invalid TSA_MAX_* configuration; not recording", NULL);
    /* mmap's page alignment exceeds tsa_recorder_align(). */
    void *m = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (m == MAP_FAILED) return say("thunderstralloc: cannot map recorder memory; not recording", NULL);
    tsa_recorder *r = NULL;
    if (tsa_recorder_init(&c, m, n, &r) != TSA_OK) return say("thunderstralloc: recorder refused its memory", NULL);
    __atomic_store_n(&recorder, r, __ATOMIC_RELEASE);
}

/* Write all of buf to a new file at the configured path (or PATH.PID). */
static void save(const uint8_t *buf, size_t len) {
    char path[4096], pid[24];
    const char *p = decimal(pid + sizeof pid, (uint64_t)getpid());
    size_t at = 0;
    for (const char *s = getenv("TSA_RECORD"); s && *s && at + 24 < sizeof path; s++) {
        if (s[0] == '%' && s[1] == 'p') {
            for (const char *d = p; *d; d++) path[at++] = *d;
            s++;
        } else {
            path[at++] = *s;
        }
    }
    path[at] = 0;
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0 && errno == EEXIST) {
        path[at++] = '.';
        for (const char *d = p; *d; d++) path[at++] = *d;
        path[at] = 0;
        fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    }
    if (fd < 0) return say("thunderstralloc: cannot create ", path);
    for (size_t done = 0; done < len;) {
        ssize_t w = write(fd, buf + done, len - done);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) {
            close(fd);
            return say("thunderstralloc: write failed for ", path);
        }
        done += (size_t)w;
    }
    close(fd);
}

__attribute__((destructor)) static void finish(void) {
    tsa_recorder *r = active();
    if (!r) return;
    /* Stop recording; the recorder's memory stays mapped for any thread
     * still inside a record call. */
    __atomic_store_n(&recorder, NULL, __ATOMIC_RELEASE);
    size_t need = 0;
    tsa_recorder_export(r, NULL, 0, &need);
    for (int attempt = 0; attempt < 8; attempt++) {
        size_t cap = need + 65536;
        void *buf = mmap(NULL, cap, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (buf == MAP_FAILED) return say("thunderstralloc: cannot map the export buffer", NULL);
        size_t written = 0;
        int status = tsa_recorder_export(r, buf, cap, &written);
        if (status == TSA_OK) save(buf, written);
        munmap(buf, cap);
        if (status != TSA_ERR_SPACE) return;
        need = written;
    }
    say("thunderstralloc: the export kept growing; not written", NULL);
}

void *malloc(size_t n) {
    void *p = __libc_malloc(n);
    tsa_recorder *r = active();
    if (r && p) tsa_record_alloc(r, token(), p, n, MALLOC_ALIGN);
    return p;
}

void free(void *p) {
    tsa_recorder *r = active();
    if (r && p) tsa_record_free(r, token(), p, 0, MALLOC_ALIGN);
    __libc_free(p);
}

void *calloc(size_t count, size_t size) {
    void *p = __libc_calloc(count, size);
    tsa_recorder *r = active();
    /* The product cannot overflow: calloc succeeded. */
    if (r && p) tsa_record_alloc(r, token(), p, count * size, MALLOC_ALIGN);
    return p;
}

void *realloc(void *p, size_t n) {
    if (!p) return malloc(n);
    if (n == 0) {
        /* glibc frees the block and returns NULL. */
        free(p);
        return NULL;
    }
    void *q = __libc_realloc(p, n);
    tsa_recorder *r = active();
    if (r && q) tsa_record_realloc(r, token(), p, 0, q, n, MALLOC_ALIGN);
    return q;
}

void *reallocarray(void *p, size_t count, size_t size) {
    size_t n;
    if (__builtin_mul_overflow(count, size, &n)) {
        errno = ENOMEM;
        return NULL;
    }
    return realloc(p, n);
}

static void *aligned(size_t alignment, size_t n) {
    void *p = __libc_memalign(alignment, n);
    tsa_recorder *r = active();
    if (r && p) tsa_record_alloc(r, token(), p, n, alignment < MALLOC_ALIGN ? MALLOC_ALIGN : alignment);
    return p;
}

int posix_memalign(void **out, size_t alignment, size_t n) {
    if (alignment < sizeof(void *) || (alignment & (alignment - 1)) != 0) return EINVAL;
    void *p = aligned(alignment, n);
    if (!p) return ENOMEM;
    *out = p;
    return 0;
}

void *aligned_alloc(size_t alignment, size_t n) { return aligned(alignment, n); }
void *memalign(size_t alignment, size_t n) { return aligned(alignment, n); }
void *valloc(size_t n) { return aligned((size_t)sysconf(_SC_PAGESIZE), n); }

void *pvalloc(size_t n) {
    size_t page = (size_t)sysconf(_SC_PAGESIZE);
    return aligned(page, (n + page - 1) / page * page);
}
