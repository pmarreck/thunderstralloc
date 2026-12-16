//! Allocation recorder behind include/thunderstralloc_analysis.h.
//!
//! All state lives in memory the host supplies. Nothing here allocates.
//! Addresses serve only as keys into the live table and never reach the
//! event log or the export.
//!
//! Concurrency: each thread records into its own lane: counters, a chunk of
//! the event log, and a lock only that thread normally takes. Lanes claim
//! log chunks from one atomic cursor: up to `chunk_events` events, and at
//! most a quarter of each thread's share of a small log. A lane moves to a
//! new chunk only when its chunk is full, so every claimed chunk is full
//! except the lanes' current ones, whose fill the lanes keep; recording
//! writes nothing shared per event. The
//! live table is split into shards by address, each with its own lock
//! (table.zig). Lanes publish their change in live totals in batches, so
//! the peaks are exact for one thread and can read low by at most
//! `publish_bytes` (and `publish_blocks`) for each other recording thread.
//! Lock order: a lane, then a shard.

const std = @import("std");
const table = @import("table.zig");

pub const abi_version: u32 = 1;

pub const ok: c_int = 0;
pub const err_version: c_int = 1;
pub const err_config: c_int = 2;
pub const err_memory: c_int = 3;
pub const err_space: c_int = 4;

pub const log_full: u32 = 1;
pub const live_full: u32 = 2;
pub const threads_full: u32 = 4;

pub const Config = extern struct {
    abi_version: u32,
    max_threads: u32,
    max_events: u64,
    max_live: u64,
};

pub const lifetime_buckets = 32;
pub const size_buckets = 64;

/// Mirrors tsa_summary field for field.
pub const Summary = extern struct {
    abi_version: u32 = abi_version,
    flags: u32 = 0,
    allocs: u64 = 0,
    frees: u64 = 0,
    reallocs: u64 = 0,
    phases: u64 = 0,
    unknown_frees: u64 = 0,
    untracked_allocs: u64 = 0,
    live_blocks: u64 = 0,
    live_bytes: u64 = 0,
    peak_live_blocks: u64 = 0,
    peak_live_bytes: u64 = 0,
    transfers: u64 = 0,
    threads: u64 = 0,
    overaligned: u64 = 0,
    large: u64 = 0,
    events: u64 = 0,
    dropped_events: u64 = 0,
    lifetimes: [lifetime_buckets]u64 = @splat(0),
    sizes: [size_buckets]u64 = @splat(0),
};

pub const Op = enum(u8) { alloc = 1, free = 2, realloc = 3, phase = 4 };

/// One log entry, 12 bytes. An object is identified by its owner (the
/// thread index that allocated it) and its number within that thread. For
/// `phase`, `object` holds the phase number and `owner` is 0.
pub const Event = extern struct {
    op: u8,
    thread: u8,
    align_log2: u8,
    owner: u8,
    object: u32,
    size: u32,
};

/// Lanes are aligned to this, so threads never share a cache line.
pub const memory_align = 128;
/// The most events a lane claims from the log at a time.
pub const chunk_events = 256;
/// Change in live totals a lane accumulates before publishing it.
pub const publish_bytes = 64 * 1024;
pub const publish_blocks = 64;

const no_chunk = std.math.maxInt(u32);

const Lane = struct {
    lock: std.atomic.Mutex align(memory_align) = .unlocked,
    /// Allocations recorded in this lane; other lanes read it for lifetimes.
    seq: std.atomic.Value(u64) = .init(0),
    next_object: u32 = 0,
    chunk: u32 = no_chunk,
    fill: u32 = 0,
    log_closed: bool = false,
    /// Net change in live totals from this lane's operations.
    live_blocks: i64 = 0,
    live_bytes: i64 = 0,
    /// The part of that change not yet published.
    pending_blocks: i64 = 0,
    pending_bytes: i64 = 0,
    counts: Summary = .{},

    fn acquire(self: *Lane) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }
};

/// Thread token to lane. Tokens are only ever added.
const Slot = struct {
    token: std.atomic.Value(u64) = .init(0),
    lane: std.atomic.Value(u16) = .init(unassigned),
    const unassigned = std.math.maxInt(u16);
};

const Plan = struct {
    chunk: u32,
    tokens: usize,
    token_slots: usize,
    lanes: usize,
    chunk_count: usize,
    events: usize,
    shards: usize,
    entries: usize,
    table: table.Plan,
    total: usize,
};

fn plan(c: Config) ?Plan {
    if (c.max_threads < 1 or c.max_threads > 255) return null;
    if (c.max_events < 1 or c.max_events > 1 << 31) return null;
    if (c.max_live < 1 or c.max_live > 1 << 28) return null;
    const t = table.plan(c.max_live) orelse return null;
    const token_slots = std.math.ceilPowerOfTwo(usize, c.max_threads * 4) catch unreachable;
    const chunk: u32 = @intCast(std.math.clamp(c.max_events / (4 * @as(u64, c.max_threads)), 1, chunk_events));
    const chunk_count: usize = @intCast(std.math.divCeil(u64, c.max_events, chunk) catch unreachable);
    var p: Plan = undefined;
    p.chunk = chunk;
    var off: usize = @sizeOf(Recorder);
    p.tokens = std.mem.alignForward(usize, off, @alignOf(Slot));
    off = std.mem.alignForward(usize, p.tokens + token_slots * @sizeOf(Slot), @alignOf(Lane));
    p.lanes = off;
    off = std.mem.alignForward(usize, off + c.max_threads * @sizeOf(Lane), memory_align);
    p.events = off;
    off = std.mem.alignForward(usize, off + @as(usize, @intCast(c.max_events)) * @sizeOf(Event), @alignOf(table.Shard));
    p.shards = off;
    off = std.mem.alignForward(usize, off + t.shards * @sizeOf(table.Shard), @alignOf(table.Entry));
    p.entries = off;
    p.total = off + t.slots * @sizeOf(table.Entry);
    p.token_slots = token_slots;
    p.chunk_count = chunk_count;
    p.table = t;
    return p;
}

/// Bytes needed for `c`, or 0 when it is invalid.
pub fn bytesFor(c: Config) usize {
    if (c.abi_version != abi_version) return 0;
    const p = plan(c) orelse return 0;
    return p.total;
}

fn bucket(x: u64, n: usize) usize {
    if (x == 0) return 0;
    return @min(63 - @clz(x), n - 1);
}

fn sizeField(size: usize) u32 {
    return @intCast(@min(size, std.math.maxInt(u32)));
}

fn alignLog2(alignment: usize) u8 {
    return if (alignment <= 1) 0 else @intCast(std.math.log2_int(usize, alignment));
}

fn slice(comptime T: type, memory: []align(memory_align) u8, offset: usize, n: usize) []T {
    return @as([*]T, @ptrCast(@alignCast(memory.ptr + offset)))[0..n];
}

pub const Recorder = struct {
    // Read on every operation and written only at creation.
    tokens: []Slot,
    lanes: []Lane,
    chunk: u32,
    chunk_count: u32,
    events: []Event,
    shards: []table.Shard,
    // Written now and then by any thread: kept off the line above, which
    // every operation reads.
    next_chunk: std.atomic.Value(u32) align(memory_align) = .init(0),
    lane_claims: std.atomic.Value(u32) = .init(0),
    flags: std.atomic.Value(u32) = .init(0),
    published_blocks: std.atomic.Value(i64) align(memory_align) = .init(0),
    published_bytes: std.atomic.Value(i64) = .init(0),
    peak_blocks: std.atomic.Value(i64) align(memory_align) = .init(0),
    peak_bytes: std.atomic.Value(i64) = .init(0),

    pub fn init(c: Config, memory: []align(memory_align) u8) error{ Version, Config, Memory }!*Recorder {
        if (c.abi_version != abi_version) return error.Version;
        const p = plan(c) orelse return error.Config;
        if (memory.len < p.total) return error.Memory;
        const r: *Recorder = @ptrCast(memory.ptr);
        r.* = .{
            .tokens = slice(Slot, memory, p.tokens, p.token_slots),
            .lanes = slice(Lane, memory, p.lanes, c.max_threads),
            .chunk = p.chunk,
            .chunk_count = @intCast(p.chunk_count),
            .events = slice(Event, memory, p.events, @intCast(c.max_events)),
            .shards = slice(table.Shard, memory, p.shards, p.table.shards),
        };
        @memset(r.tokens, .{});
        @memset(r.lanes, .{});
        // An entry is empty when its key is 0. Write only keys that are not,
        // so fresh zeroed memory (an mmap, say) is read but never faulted in.
        const entries = slice(table.Entry, memory, p.entries, p.table.slots);
        for (entries) |*e| if (e.key != 0) {
            e.key = 0;
        };
        const per = p.table.slots / p.table.shards;
        for (r.shards, 0..) |*s, i| s.* = .{ .limit = p.table.limit, .entries = entries[i * per ..][0..per] };
        return r;
    }

    /// The calling thread's lane, claiming one on first use.
    fn laneFor(self: *Recorder, thread: u64) u8 {
        const token = if (thread == 0) 0x9E3779B97F4A7C15 else thread; // 0 marks an empty slot
        const mask = self.tokens.len - 1;
        var i: usize = @intCast(table.hash(token) & mask);
        for (0..self.tokens.len) |_| {
            const slot = &self.tokens[i];
            var seen = slot.token.load(.acquire);
            if (seen == 0) seen = slot.token.cmpxchgStrong(0, token, .acq_rel, .acquire) orelse {
                // Claimed: assign the next lane, or share the last one.
                const n = self.lane_claims.fetchAdd(1, .monotonic);
                const lane = if (n < self.lanes.len) n else blk: {
                    _ = self.flags.fetchOr(threads_full, .monotonic);
                    break :blk self.lanes.len - 1;
                };
                slot.lane.store(@intCast(lane), .release);
                return @intCast(lane);
            };
            if (seen == token) {
                // Another thread with the same token may still be assigning it.
                while (true) {
                    const lane = slot.lane.load(.acquire);
                    if (lane != Slot.unassigned) return @intCast(lane);
                    std.atomic.spinLoopHint();
                }
            }
            i = (i + 1) & mask;
        }
        _ = self.flags.fetchOr(threads_full, .monotonic);
        return @intCast(self.lanes.len - 1);
    }

    fn log(self: *Recorder, lane: *Lane, e: Event) void {
        if (lane.log_closed) {
            lane.counts.dropped_events += 1;
            return;
        }
        if (lane.chunk == no_chunk or lane.fill == self.chunkLen(lane.chunk)) {
            const c = self.next_chunk.fetchAdd(1, .monotonic);
            if (c >= self.chunk_count) {
                lane.log_closed = true;
                lane.counts.dropped_events += 1;
                _ = self.flags.fetchOr(log_full, .monotonic);
                return;
            }
            lane.chunk = c;
            lane.fill = 0;
        }
        self.events[@as(usize, lane.chunk) * self.chunk + lane.fill] = e;
        lane.fill += 1;
    }

    fn chunkLen(self: *const Recorder, c: u32) u32 {
        return @intCast(@min(self.chunk, self.events.len - @as(usize, c) * self.chunk));
    }

    /// Apply a change in live totals, publish it in batches, and raise the
    /// peaks to the published totals plus this lane's pending change.
    fn grow(self: *Recorder, lane: *Lane, blocks: i64, bytes: i64) void {
        lane.live_blocks += blocks;
        lane.live_bytes += bytes;
        lane.pending_blocks += blocks;
        lane.pending_bytes += bytes;
        if (@abs(lane.pending_bytes) >= publish_bytes or @abs(lane.pending_blocks) >= publish_blocks) {
            _ = self.published_blocks.fetchAdd(lane.pending_blocks, .monotonic);
            _ = self.published_bytes.fetchAdd(lane.pending_bytes, .monotonic);
            lane.pending_blocks = 0;
            lane.pending_bytes = 0;
        }
        if (blocks > 0) raise(&self.peak_blocks, self.published_blocks.load(.monotonic) + lane.pending_blocks);
        if (bytes > 0) raise(&self.peak_bytes, self.published_bytes.load(.monotonic) + lane.pending_bytes);
    }

    fn raise(peak: *std.atomic.Value(i64), candidate: i64) void {
        if (candidate > peak.load(.monotonic)) _ = peak.fetchMax(candidate, .monotonic);
    }

    fn newObject(self: *Recorder, li: u8, lane: *Lane, ptr: usize, size: usize, alignment: usize) void {
        const object = lane.next_object;
        lane.next_object +%= 1;
        const birth = lane.seq.load(.monotonic) + 1;
        lane.seq.store(birth, .monotonic);
        const tracked = ptr != 0 and blk: {
            const shard = &self.shards[table.shardOf(ptr, self.shards.len)];
            shard.acquire();
            defer shard.release();
            break :blk shard.insert(.{ .key = ptr, .object = object, .lane = li, .birth = birth, .size = size });
        };
        if (tracked) {
            self.grow(lane, 1, @intCast(size));
        } else {
            lane.counts.untracked_allocs += 1;
            _ = self.flags.fetchOr(live_full, .monotonic);
        }
        self.log(lane, .{ .op = @intFromEnum(Op.alloc), .thread = li, .align_log2 = alignLog2(alignment), .owner = li, .object = object, .size = sizeField(size) });
    }

    /// Remove and return the oldest live entry for `ptr`.
    fn take(self: *Recorder, ptr: usize) ?table.Entry {
        const shard = &self.shards[table.shardOf(ptr, self.shards.len)];
        shard.acquire();
        defer shard.release();
        const i = shard.find(ptr) orelse return null;
        const e = shard.entries[i];
        shard.remove(i);
        return e;
    }

    pub fn alloc(self: *Recorder, thread: u64, ptr: usize, size: usize, alignment: usize) void {
        const li = self.laneFor(thread);
        const lane = &self.lanes[li];
        lane.acquire();
        defer lane.lock.unlock();
        lane.counts.allocs += 1;
        lane.counts.sizes[bucket(size, size_buckets)] += 1;
        if (alignment > 16) lane.counts.overaligned += 1;
        if (size > 16 * 1024) lane.counts.large += 1;
        self.newObject(li, lane, ptr, size, alignment);
    }

    pub fn free(self: *Recorder, thread: u64, ptr: usize, size: usize, alignment: usize) void {
        const li = self.laneFor(thread);
        const lane = &self.lanes[li];
        lane.acquire();
        defer lane.lock.unlock();
        lane.counts.frees += 1;
        _ = size; // the size recorded at allocation is used; free() knows none
        const e = self.take(ptr) orelse {
            lane.counts.unknown_frees += 1;
            return;
        };
        self.grow(lane, -1, -@as(i64, @intCast(e.size)));
        const owner_seq = self.lanes[e.lane].seq.load(.monotonic);
        lane.counts.lifetimes[bucket(owner_seq -| e.birth, lifetime_buckets)] += 1;
        if (e.lane != li) lane.counts.transfers += 1;
        self.log(lane, .{ .op = @intFromEnum(Op.free), .thread = li, .align_log2 = alignLog2(alignment), .owner = e.lane, .object = e.object, .size = sizeField(e.size) });
    }

    pub fn realloc(self: *Recorder, thread: u64, old: usize, old_size: usize, new: usize, new_size: usize, alignment: usize) void {
        const li = self.laneFor(thread);
        const lane = &self.lanes[li];
        lane.acquire();
        defer lane.lock.unlock();
        lane.counts.reallocs += 1;
        var e = self.take(old) orelse {
            // An unknown block: record its replacement as a new object.
            lane.counts.unknown_frees += 1;
            return self.newObject(li, lane, new, new_size, alignment);
        };
        _ = old_size; // the size recorded for the block is used
        const recorded_size = e.size;
        e.key = new;
        e.size = new_size;
        const kept = new != 0 and blk: {
            const shard = &self.shards[table.shardOf(new, self.shards.len)];
            shard.acquire();
            defer shard.release();
            break :blk shard.insert(e);
        };
        if (kept) {
            self.grow(lane, 0, @as(i64, @intCast(new_size)) - @as(i64, @intCast(recorded_size)));
        } else {
            // The new address found no room: the object is no longer tracked.
            self.grow(lane, -1, -@as(i64, @intCast(recorded_size)));
            lane.counts.untracked_allocs += 1;
            _ = self.flags.fetchOr(live_full, .monotonic);
        }
        self.log(lane, .{ .op = @intFromEnum(Op.realloc), .thread = li, .align_log2 = alignLog2(alignment), .owner = e.lane, .object = e.object, .size = sizeField(new_size) });
    }

    pub fn phase(self: *Recorder, thread: u64, number: u32) void {
        const li = self.laneFor(thread);
        const lane = &self.lanes[li];
        lane.acquire();
        defer lane.lock.unlock();
        lane.counts.phases += 1;
        self.log(lane, .{ .op = @intFromEnum(Op.phase), .thread = li, .align_log2 = 0, .owner = 0, .object = number, .size = 0 });
    }

    /// The counters summed over lanes. While other threads record, each
    /// lane is read consistently but lanes are read one after another.
    pub fn snapshot(self: *Recorder) Summary {
        var s: Summary = .{};
        var live_blocks: i64 = 0;
        var live_bytes: i64 = 0;
        for (self.lanes) |*lane| {
            lane.acquire();
            defer lane.lock.unlock();
            const c = &lane.counts;
            inline for (.{ "allocs", "frees", "reallocs", "phases", "unknown_frees", "untracked_allocs", "transfers", "overaligned", "large", "dropped_events" }) |f| {
                @field(s, f) += @field(c, f);
            }
            for (&s.lifetimes, c.lifetimes) |*a, b| a.* += b;
            for (&s.sizes, c.sizes) |*a, b| a.* += b;
            live_blocks += lane.live_blocks;
            live_bytes += lane.live_bytes;
        }
        s.flags = self.flags.load(.monotonic);
        s.threads = @min(self.lane_claims.load(.monotonic), self.lanes.len);
        s.live_blocks = @intCast(@max(live_blocks, 0));
        s.live_bytes = @intCast(@max(live_bytes, 0));
        s.peak_live_blocks = @max(@as(u64, @intCast(@max(self.peak_blocks.load(.monotonic), 0))), s.live_blocks);
        s.peak_live_bytes = @max(@as(u64, @intCast(@max(self.peak_bytes.load(.monotonic), 0))), s.live_bytes);
        s.events = self.loggedEvents();
        return s;
    }

    /// Which logged events a reader may copy: the chunks claimed before it
    /// looked, all full but for the lanes' current ones.
    const LogView = struct {
        claimed: u32,
        /// The lanes' current chunks below `claimed`, by chunk.
        partial: [255]Partial,
        partials: usize,
        const Partial = struct { chunk: u32, fill: u32 };
    };

    fn view(self: *Recorder) LogView {
        var v: LogView = undefined;
        // Read the cursor first: a chunk claimed before this is now full or
        // some lane's current chunk. Locking a lane makes its writes visible.
        v.claimed = @min(self.next_chunk.load(.acquire), self.chunk_count);
        v.partials = 0;
        for (self.lanes) |*lane| {
            lane.acquire();
            const chunk, const fill = .{ lane.chunk, lane.fill };
            lane.lock.unlock();
            if (chunk >= v.claimed) continue;
            // Insertion keeps the list in chunk order.
            var i = v.partials;
            while (i > 0 and v.partial[i - 1].chunk > chunk) : (i -= 1) v.partial[i] = v.partial[i - 1];
            v.partial[i] = .{ .chunk = chunk, .fill = fill };
            v.partials += 1;
        }
        return v;
    }

    fn loggedEvents(self: *Recorder) u64 {
        const v = self.view();
        var n = @min(@as(u64, v.claimed) * self.chunk, self.events.len);
        for (v.partial[0..v.partials]) |p| n -= self.chunkLen(p.chunk) - p.fill;
        return n;
    }

    pub const header_bytes = 16 + @sizeOf(Summary);

    /// Bytes `exportTo` writes, unless events arrive in between.
    pub fn exportBytes(self: *Recorder) usize {
        return header_bytes + @as(usize, @intCast(self.loggedEvents())) * @sizeOf(Event);
    }

    /// Write the TSA1 export into `buf`. All integers are little-endian.
    /// Fails if events arrived since `buf` was sized; the caller retries.
    pub fn exportTo(self: *Recorder, buf: []u8) error{WriteFailed}!usize {
        var s = self.snapshot();
        var w: std.Io.Writer = .fixed(buf);
        try w.writeAll("TSA1");
        try w.writeInt(u32, 1, .little);
        try w.writeInt(u32, header_bytes, .little);
        try w.writeInt(u32, @sizeOf(Event), .little);
        const summary_at = w.end;
        try writeSummary(&w, s);
        // Copy what each chunk held when the view was taken, and count it.
        const v = self.view();
        var n: u64 = 0;
        var next_partial: usize = 0;
        for (0..v.claimed) |ci| {
            var fill = self.chunkLen(@intCast(ci));
            if (next_partial < v.partials and v.partial[next_partial].chunk == ci) {
                fill = v.partial[next_partial].fill;
                next_partial += 1;
            }
            for (self.events[ci * self.chunk ..][0..fill]) |e| {
                try w.writeAll(&.{ e.op, e.thread, e.align_log2, e.owner });
                try w.writeInt(u32, e.object, .little);
                try w.writeInt(u32, e.size, .little);
            }
            n += fill;
        }
        s.events = n;
        var patch: std.Io.Writer = .fixed(buf[summary_at..header_bytes]);
        writeSummary(&patch, s) catch unreachable;
        return w.end;
    }

    fn writeSummary(w: *std.Io.Writer, s: Summary) error{WriteFailed}!void {
        const info = @typeInfo(Summary).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            const v = @field(s, name);
            switch (@typeInfo(T)) {
                .array => for (v) |x| try w.writeInt(u64, x, .little),
                else => try w.writeInt(T, v, .little),
            }
        }
    }
};

comptime {
    std.debug.assert(@sizeOf(Event) == 12);
    std.debug.assert(@sizeOf(Summary) == 8 + 16 * 8 + (lifetime_buckets + size_buckets) * 8);
}

test {
    _ = table;
}
