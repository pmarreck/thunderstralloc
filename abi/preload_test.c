/*
 * Test of the malloc interposer. `preload_test run` makes allocations with
 * sizes and alignments nothing else uses, on two threads; run it under
 * LD_PRELOAD with TSA_RECORD set. `preload_test check FILE` then reads the
 * export without the interposer and requires those events exactly. libc's
 * own allocations may add events of other sizes.
 */
#define _GNU_SOURCE
#include <thunderstralloc_analysis.h>

#include <malloc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void *shared;
/* Results pass through here so the compiler cannot elide allocations. */
static void *volatile sink;

static void *worker(void *arg) {
    (void)arg;
    free(shared); /* allocated by the main thread */
    void *mine[100];
    for (int i = 0; i < 100; i++) mine[i] = malloc(3333);
    for (int i = 0; i < 100; i++) free(mine[i]);
    return NULL;
}

static int run(void) {
    static void *blocks[1000];
    for (int i = 0; i < 1000; i++) blocks[i] = malloc(12345);
    for (int i = 999; i >= 0; i--) free(blocks[i]);
    void *p = malloc(100);
    for (int i = 0; i < 10; i++) p = realloc(p, 20001 + (size_t)i);
    if (realloc(p, 0) != NULL) return 1; /* frees it */
    sink = calloc(7, 1111);
    free(sink);
    void *q = NULL;
    if (posix_memalign(&q, 64, 5555) != 0) return 1;
    free(q);
    sink = memalign(128, 6666);
    free(sink);
    shared = malloc(4242);
    pthread_t t;
    if (pthread_create(&t, NULL, worker, NULL) != 0) return 1;
    pthread_join(t, NULL);
    return 0;
}

static uint32_t u32(const uint8_t *b) { return (uint32_t)b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 | (uint32_t)b[3] << 24; }
static uint64_t u64(const uint8_t *b) { return u32(b) | (uint64_t)u32(b + 4) << 32; }

static int failures;
#define CHECK(cond)                                                                       \
    do {                                                                                  \
        if (!(cond)) {                                                                    \
            fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #cond);      \
            failures++;                                                                   \
        }                                                                                 \
    } while (0)

static int check(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return perror(path), 1;
    static uint8_t buf[64 << 20];
    size_t len = fread(buf, 1, sizeof buf, f);
    fclose(f);
    CHECK(len >= 16 && memcmp(buf, "TSA1", 4) == 0);
    if (failures) return 1;
    uint32_t header = u32(buf + 8), event_size = u32(buf + 12);
    const uint8_t *s = buf + 16;          /* tsa_summary in declaration order */
    uint32_t flags = u32(s + 4);
    uint64_t transfers = u64(s + 8 + 10 * 8), threads = u64(s + 8 + 11 * 8), events = u64(s + 8 + 14 * 8);
    CHECK(len == header + events * event_size);
    CHECK((flags & (TSA_LOG_FULL | TSA_LIVE_FULL)) == 0);
    CHECK(threads >= 2);
    CHECK(transfers >= 1);
    int big_allocs = 0, big_frees = 0, grows = 0, zeroed = 0, aligned64 = 0, aligned128 = 0, moved = 0, worker_allocs = 0;
    for (uint64_t i = 0; i < events && failures == 0; i++) {
        const uint8_t *e = buf + header + i * event_size;
        uint8_t op = e[0], thread = e[1], align = e[2], owner = e[3];
        uint32_t size = u32(e + 8);
        if (op == 1 && size == 12345) big_allocs++;
        if (op == 2 && size == 12345) big_frees++;
        if (op == 3 && size >= 20001 && size <= 20010) grows++;
        if (op == 1 && size == 7777) zeroed++;
        if (op == 1 && size == 5555 && align == 6) aligned64++;
        if (op == 1 && size == 6666 && align == 7) aligned128++;
        if (op == 2 && size == 4242 && thread != owner) moved++;
        if (op == 1 && size == 3333 && thread != 0) worker_allocs++;
    }
    CHECK(big_allocs == 1000);
    CHECK(big_frees == 1000);
    CHECK(grows == 10);
    CHECK(zeroed == 1);
    CHECK(aligned64 == 1);
    CHECK(aligned128 == 1);
    CHECK(moved == 1);
    CHECK(worker_allocs == 100);
    if (failures) return 1;
    printf("preload: all checks passed (%llu events)\n", (unsigned long long)events);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "run") == 0) return run();
    if (argc == 3 && strcmp(argv[1], "check") == 0) return check(argv[2]);
    fprintf(stderr, "usage: preload_test run | check FILE\n");
    return 2;
}
