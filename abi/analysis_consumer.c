/*
 * External consumer of the allocation recorder. It sees only the packaged
 * header and static library, as an application would. Checks every summary
 * field by name, so a header whose layout drifts from the library's fails.
 */
#include <thunderstralloc_analysis.h>

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;

#define CHECK(cond)                                                          \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #cond); \
            failures++;                                                      \
        }                                                                    \
    } while (0)

static const void *addr(uintptr_t n) { return (const void *)(n * 64); }

static tsa_recorder *create(uint32_t threads, uint64_t events, uint64_t live, void **memory) {
    tsa_config c = {TSA_ABI_VERSION, threads, events, live};
    size_t n = tsa_recorder_bytes(&c);
    CHECK(n > 0);
    size_t a = tsa_recorder_align();
    *memory = aligned_alloc(a, (n + a - 1) / a * a);
    CHECK(*memory != NULL);
    tsa_recorder *r = NULL;
    CHECK(tsa_recorder_init(&c, *memory, n, &r) == TSA_OK);
    CHECK(r != NULL);
    return r;
}

static void configuration(void) {
    tsa_config c = {TSA_ABI_VERSION + 1, 4, 10, 10};
    CHECK(tsa_recorder_bytes(&c) == 0);
    CHECK(tsa_recorder_bytes(NULL) == 0);
    _Alignas(16) unsigned char small[64];
    tsa_recorder *r = NULL;
    CHECK(tsa_recorder_init(&c, small, sizeof small, &r) == TSA_ERR_VERSION);
    c.abi_version = TSA_ABI_VERSION;
    c.max_threads = 256;
    CHECK(tsa_recorder_init(&c, small, sizeof small, &r) == TSA_ERR_CONFIG);
    c.max_threads = 4;
    CHECK(tsa_recorder_init(&c, small, sizeof small, &r) == TSA_ERR_MEMORY);
    CHECK(r == NULL);
}

static void counters(void) {
    void *memory;
    tsa_recorder *r = create(8, 100, 100, &memory);
    /* Every block grows on thread 1, so the peaks are exact. */
    tsa_record_phase(r, 1, 7);
    tsa_record_alloc(r, 1, addr(1), 100, 16);
    tsa_record_alloc(r, 1, addr(2), 3000, 64);
    tsa_record_alloc(r, 1, addr(3), 20000, 16);
    tsa_record_realloc(r, 1, addr(3), 20000, addr(4), 30000, 16);
    tsa_record_free(r, 1, addr(1), 100, 16);
    tsa_record_free(r, 2, addr(2), 3000, 64);
    tsa_record_free(r, 2, addr(9), 10, 16);

    tsa_summary s;
    CHECK(tsa_recorder_summary(r, &s, sizeof s) == TSA_OK);
    CHECK(tsa_recorder_summary(r, &s, sizeof s - 8) == TSA_ERR_VERSION);
    CHECK(s.abi_version == TSA_ABI_VERSION);
    CHECK(s.flags == 0);
    CHECK(s.allocs == 3);
    CHECK(s.frees == 3);
    CHECK(s.reallocs == 1);
    CHECK(s.phases == 1);
    CHECK(s.unknown_frees == 1);
    CHECK(s.untracked_allocs == 0);
    CHECK(s.live_blocks == 1);
    CHECK(s.live_bytes == 30000);
    CHECK(s.peak_live_blocks == 3);
    CHECK(s.peak_live_bytes == 33100);
    CHECK(s.transfers == 1);
    CHECK(s.threads == 2);
    CHECK(s.overaligned == 1);
    CHECK(s.large == 1);
    CHECK(s.events == 7);
    CHECK(s.dropped_events == 0);
    CHECK(s.lifetimes[0] == 1 && s.lifetimes[1] == 1);
    CHECK(s.sizes[6] == 1 && s.sizes[11] == 1 && s.sizes[14] == 1);

    /* The export starts with a 16-byte prefix and then the summary in
     * declaration order, little-endian. */
    size_t need = 0;
    CHECK(tsa_recorder_export(r, NULL, 0, &need) == TSA_ERR_SPACE);
    CHECK(need == 16 + sizeof(tsa_summary) + 7 * 12);
    uint8_t *buf = malloc(need);
    size_t written = 0;
    CHECK(tsa_recorder_export(r, buf, need, &written) == TSA_OK);
    CHECK(written == need);
    CHECK(memcmp(buf, "TSA1", 4) == 0);
    uint32_t prefix[3];
    memcpy(prefix, buf + 4, sizeof prefix);
    const uint16_t probe = 1;
    if (*(const uint8_t *)&probe == 1) { /* the host is little-endian */
        CHECK(prefix[0] == 1);
        CHECK(prefix[1] == 16 + sizeof(tsa_summary));
        CHECK(prefix[2] == 12);
        CHECK(memcmp(buf + 16, &s, sizeof s) == 0);
    }
    free(buf);
    free(memory);
}

struct worker {
    tsa_recorder *r;
    uintptr_t id;
};

static void *work(void *arg) {
    struct worker *w = arg;
    for (uintptr_t i = 0; i < 2000; i++) {
        const void *a = addr(w->id * 100000 + i + 1);
        tsa_record_alloc(w->r, w->id, a, 64, 16);
        tsa_record_free(w->r, w->id, a, 64, 16);
    }
    return NULL;
}

static void threads(void) {
    void *memory;
    tsa_recorder *r = create(16, 1, 1 << 16, &memory);
    pthread_t t[8];
    struct worker w[8];
    for (int i = 0; i < 8; i++) {
        w[i] = (struct worker){r, (uintptr_t)i};
        CHECK(pthread_create(&t[i], NULL, work, &w[i]) == 0);
    }
    for (int i = 0; i < 8; i++) pthread_join(t[i], NULL);
    tsa_summary s;
    CHECK(tsa_recorder_summary(r, &s, sizeof s) == TSA_OK);
    CHECK(s.allocs == 16000 && s.frees == 16000);
    CHECK(s.unknown_frees == 0 && s.live_blocks == 0);
    CHECK(s.threads == 8);
    CHECK(s.flags == TSA_LOG_FULL);
    free(memory);
}

static void nulls(void) {
    tsa_record_alloc(NULL, 1, addr(1), 16, 16);
    tsa_record_free(NULL, 1, addr(1), 16, 16);
    tsa_record_realloc(NULL, 1, addr(1), 16, addr(2), 32, 16);
    tsa_record_phase(NULL, 1, 1);
    tsa_summary s;
    CHECK(tsa_recorder_summary(NULL, &s, sizeof s) == TSA_ERR_CONFIG);
    size_t n;
    CHECK(tsa_recorder_export(NULL, NULL, 0, &n) == TSA_ERR_CONFIG);
}

int main(void) {
    configuration();
    counters();
    threads();
    nulls();
    if (failures) {
        fprintf(stderr, "%d checks failed\n", failures);
        return 1;
    }
    puts("c abi: all checks passed");
    return 0;
}
