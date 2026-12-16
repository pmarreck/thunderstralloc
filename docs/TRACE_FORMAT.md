# TSA1 allocation trace format

`tsa_recorder_export` writes this format (C interface version 1, see
`include/thunderstralloc_analysis.h`). All integers are little-endian,
whatever the host's byte order.

## Layout

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | Magic `TSA1` |
| 4 | 4 | Format version, currently 1 |
| 8 | 4 | Header size H in bytes, including these 16 |
| 12 | 4 | Event size E in bytes, currently 12 |
| 16 | H − 16 | The summary: every field of `tsa_summary` in declaration order (two 32-bit fields, then 64-bit fields and arrays of 64-bit fields) |
| H | E × events | The event log, `summary.events` entries |

Readers use H and E rather than fixed offsets, so a later version can add
summary fields or event fields at the end without breaking them.

## Events

| Offset | Size | Field |
|---:|---:|---|
| 0 | 1 | Operation: 1 allocate, 2 release, 3 reallocate, 4 phase |
| 1 | 1 | Thread index: the order in which the recorder first saw each thread token, from 0 |
| 2 | 1 | Base-2 logarithm of the alignment |
| 3 | 1 | Owner: the thread index that allocated the object (0 for a phase event) |
| 4 | 4 | Object number within its owner's allocations, or the phase number for a phase event |
| 8 | 4 | Size in bytes (the new size for a reallocation), saturated at 2^32 − 1 |

An object is identified by its owner and its number: each thread numbers
its allocations from 0 in order, wrapping at 2^32. A reallocation keeps the
object's identity. Releases of blocks the recorder never saw are counted in
`unknown_frees` and not logged.

## Order

Each thread's events appear in the order that thread recorded them. Threads
log into chunks of up to 256 events claimed in turn, so events of different
threads interleave by chunk, not by time. A reader that needs one sequence
must merge the threads' sequences, keeping each object's events in order
(its allocation before its reallocations and release). Phase events mark
the recording thread's own sequence. With one recording thread, the log is
in recording order.

## What a trace never contains

- No addresses. Addresses are used only as keys into the live table in the
  recorder's memory, which is not exported.
- No thread tokens. Only their first-seen order is kept.
- No payload bytes. The recorder never reads the memory it is told about.

## Completeness

When the event log fills, later events update the counters but are not
logged: `flags` has `TSA_LOG_FULL` and `dropped_events` counts them. A
thread can find the log full while other threads still have room in their
current chunks. When
the live table fills, later allocations are logged but cannot be matched
to their releases: `flags` has `TSA_LIVE_FULL` and `untracked_allocs`
counts them. An analysis that depends on the full sequence must treat
either flag as truncation.
