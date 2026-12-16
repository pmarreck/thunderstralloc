/*
 * Thunderstralloc allocation recorder, C interface version 1.
 *
 * An application opts in by creating a recorder in memory it supplies and
 * reporting its own allocation events. The recorder never allocates, so it
 * cannot recurse into the allocator it observes. Pointers are used only to
 * match releases with allocations; they are never stored in the event log
 * or exported, and no payload bytes are read.
 *
 * Every function is safe to call from any thread. Each thread records into
 * its own lane (up to max_threads; later threads share the last lane), and
 * the live table is split into independently locked shards, so threads
 * rarely wait for each other. The cost of recording is reported with every
 * profile; see docs/plan_context/analyzer.md for measurements.
 */
#ifndef THUNDERSTRALLOC_ANALYSIS_H
#define THUNDERSTRALLOC_ANALYSIS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define TSA_ABI_VERSION 1u

/* Result codes. */
#define TSA_OK 0
#define TSA_ERR_VERSION 1 /* abi_version is not TSA_ABI_VERSION */
#define TSA_ERR_CONFIG 2  /* a configuration value is out of range */
#define TSA_ERR_MEMORY 3  /* memory is too small or misaligned */
#define TSA_ERR_SPACE 4   /* an output buffer is too small */

/* Summary flags. */
#define TSA_LOG_FULL 1u  /* the event log filled; later events were counted only */
#define TSA_LIVE_FULL 2u /* a live-table shard filled; some blocks were not tracked */
#define TSA_THREADS_FULL 4u /* more threads than max_threads; extras share the last lane */

typedef struct tsa_recorder tsa_recorder;

typedef struct {
    uint32_t abi_version; /* TSA_ABI_VERSION */
    uint32_t max_threads; /* threads given their own lane: 1 to 255 */
    uint64_t max_events;  /* event log capacity: 1 to 2^31 */
    uint64_t max_live;    /* live blocks the table is sized for: 1 to 2^28; up to
                           * 512 exactly, beyond that per shard (see live_full) */
} tsa_config;

/* Memory a recorder needs for `config`, in bytes, or 0 if the config is
 * invalid. The memory must be aligned to tsa_recorder_align(). */
size_t tsa_recorder_bytes(const tsa_config *config);
size_t tsa_recorder_align(void);

/* Create a recorder in `memory`, which the caller owns and must keep alive
 * and unchanged until it stops recording. */
int tsa_recorder_init(const tsa_config *config, void *memory, size_t memory_len, tsa_recorder **out);

/* `thread` is any token the caller uses to tell threads apart. Sizes are in
 * bytes and alignments are powers of two. A release or reallocation of a
 * recorded block uses the size recorded for it, so callers that do not
 * know the size (an interposed free(), say) may pass 0.
 *
 * Ordering: record an allocation after the allocator returns the block,
 * and a release before handing the block back, so a live address is never
 * recorded for two blocks. A reallocation that moves a block frees the old
 * address before it can be recorded; if another thread allocates that
 * address first, both entries are live for a moment. Releases and
 * reallocations then match the oldest entry for the address, which is the
 * one the reallocation refers to. */
void tsa_record_alloc(tsa_recorder *r, uint64_t thread, const void *ptr, size_t size, size_t align);
void tsa_record_free(tsa_recorder *r, uint64_t thread, const void *ptr, size_t size, size_t align);
void tsa_record_realloc(tsa_recorder *r, uint64_t thread, const void *old_ptr, size_t old_size,
                        const void *new_ptr, size_t new_size, size_t align);
/* Mark the start of an application phase. */
void tsa_record_phase(tsa_recorder *r, uint64_t thread, uint32_t phase);

#define TSA_LIFETIME_BUCKETS 32
#define TSA_SIZE_BUCKETS 64

typedef struct {
    uint32_t abi_version;
    uint32_t flags;
    uint64_t allocs;
    uint64_t frees;
    uint64_t reallocs;
    uint64_t phases;
    uint64_t unknown_frees;     /* releases of blocks the recorder never saw */
    uint64_t untracked_allocs;  /* allocations missed because the live table was full */
    uint64_t live_blocks;
    uint64_t live_bytes;
    /* Exact while one thread records. With several, threads publish their
     * changes in batches, so a peak can be off by up to 64 blocks and 64 KiB
     * for each other recording thread. */
    uint64_t peak_live_blocks;
    uint64_t peak_live_bytes;
    uint64_t transfers;         /* releases on a thread other than the allocating one */
    uint64_t threads;           /* lanes in use: distinct thread tokens, up to max_threads */
    uint64_t overaligned;       /* allocations aligned to more than 16 bytes */
    uint64_t large;             /* allocations larger than 16 KiB */
    uint64_t events;            /* events in the log */
    uint64_t dropped_events;    /* events counted after the log filled */
    /* Releases by lifetime: bucket i counts lifetimes of [2^i, 2^(i+1))
     * later allocations by the thread that allocated the block; bucket 0
     * also counts zero. */
    uint64_t lifetimes[TSA_LIFETIME_BUCKETS];
    /* Allocations by size: bucket i counts sizes in [2^i, 2^(i+1)) bytes;
     * bucket 0 also counts zero. */
    uint64_t sizes[TSA_SIZE_BUCKETS];
} tsa_summary;

/* Copy the counters into `out`. `out_size` is sizeof(tsa_summary) as the
 * caller compiled it. */
int tsa_recorder_summary(tsa_recorder *r, tsa_summary *out, size_t out_size);

/* Serialize the summary and event log (format TSA1, docs/TRACE_FORMAT.md)
 * into `buf`. With buf NULL or too small, stores the needed size in
 * `written` and returns TSA_ERR_SPACE; that also happens if events arrive
 * while exporting, so retry with the new size. Stop recording first for an
 * export whose counters and events agree exactly. */
int tsa_recorder_export(tsa_recorder *r, uint8_t *buf, size_t buf_len, size_t *written);

#ifdef __cplusplus
}
#endif

#endif
