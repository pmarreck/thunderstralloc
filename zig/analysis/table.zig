//! The live table: live block addresses to the objects recorded for them,
//! split into shards by address hash, each with its own lock, so threads
//! recording different blocks rarely wait for each other.
//!
//! Within a shard, linear probing with backward-shift deletion. A later
//! entry with the same key always lies after an earlier one (no empty slot
//! lies between an entry and its home, and deletion keeps the order), so
//! `find` returns the oldest entry for a key. Two live entries share a key
//! only in the race the header describes, and both land in one shard.

const std = @import("std");

pub const Entry = extern struct {
    key: usize, // 0 marks an empty slot
    object: u32,
    lane: u8,
    _pad: [3]u8 = @splat(0),
    birth: u64, // the owning lane's allocation count at allocation
    size: u64, // bytes requested, as recorded at allocation or reallocation
};

pub const empty: Entry = .{ .key = 0, .object = 0, .lane = 0, .birth = 0, .size = 0 };

pub const Shard = struct {
    // One shard per cache line, so threads locking different shards never
    // contend for one line.
    lock: std.atomic.Mutex align(128) = .unlocked,
    count: u64 = 0,
    limit: u64,
    entries: []Entry,

    pub fn acquire(self: *Shard) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn release(self: *Shard) void {
        self.lock.unlock();
    }

    fn home(self: *const Shard, h: u64) usize {
        return @intCast(h & (self.entries.len - 1));
    }

    // The limit keeps empty slots in every shard, so probe runs end. Each
    // loop is still bounded by the shard's size: a broken count must not
    // become an endless loop in the program being recorded.

    /// The oldest entry for `key`, if any. The shard must be held.
    pub fn find(self: *const Shard, key: usize) ?usize {
        const mask = self.entries.len - 1;
        var i = self.home(hash(key));
        for (0..self.entries.len) |_| {
            if (self.entries[i].key == 0) return null;
            if (self.entries[i].key == key) return i;
            i = (i + 1) & mask;
        }
        return null;
    }

    /// Add `e` unless the shard is at its limit. The shard must be held.
    pub fn insert(self: *Shard, e: Entry) bool {
        if (self.count >= self.limit) return false;
        const mask = self.entries.len - 1;
        var i = self.home(hash(e.key));
        for (0..self.entries.len) |_| {
            if (self.entries[i].key == 0) {
                self.entries[i] = e;
                self.count += 1;
                return true;
            }
            i = (i + 1) & mask;
        }
        return false;
    }

    /// Remove slot `start`, shifting later entries of its probe run back so
    /// lookups never stop early. The shard must be held.
    pub fn remove(self: *Shard, start: usize) void {
        const mask = self.entries.len - 1;
        var hole = start;
        var j = (start + 1) & mask;
        for (1..self.entries.len) |_| {
            if (self.entries[j].key == 0) break;
            defer j = (j + 1) & mask;
            const h = self.home(hash(self.entries[j].key));
            // Move j into the hole unless its home lies cyclically in (hole, j].
            const between = if (hole <= j) (h > hole and h <= j) else (h > hole or h <= j);
            if (!between) {
                self.entries[hole] = self.entries[j];
                hole = j;
            }
        }
        self.entries[hole].key = 0;
        self.count -= 1;
    }
};

/// Shards hold at least this many slots each, so a shard's share of the
/// limit stays large enough that hashing spreads blocks evenly.
pub const min_shard_slots = 1024;
pub const max_shards = 64;

/// Total slots, shard count and per-shard limit for `max_live` blocks.
pub const Plan = struct { slots: usize, shards: usize, limit: u64 };

pub fn plan(max_live: u64) ?Plan {
    const slots = std.math.ceilPowerOfTwo(usize, @intCast(max_live * 2)) catch return null;
    const shards = std.math.clamp(slots / min_shard_slots, 1, max_shards);
    // One shard holds exactly max_live. Several hold up to three quarters of
    // their slots each: half again their expected share at max_live.
    const limit: u64 = if (shards == 1) max_live else slots / shards * 3 / 4;
    return .{ .slots = slots, .shards = shards, .limit = limit };
}

/// SplitMix64's finalizer: every key bit reaches every hash bit, so the
/// low bits (slots) and top bits (shards) both spread blocks evenly, even
/// when addresses share many low zero bits, as page-aligned blocks do.
pub fn hash(key: usize) u64 {
    var z: u64 = key;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

/// The shard for `key`: the hash's top bits, independent of the slot bits.
pub fn shardOf(key: usize, shards: usize) usize {
    if (shards == 1) return 0;
    const shift: u6 = @intCast(64 - @as(u7, std.math.log2_int(usize, shards)));
    return @intCast(hash(key) >> shift);
}

test "plans keep one exact shard for small tables and cap the count" {
    try std.testing.expectEqual(Plan{ .slots = 4, .shards = 1, .limit = 2 }, plan(2).?);
    try std.testing.expectEqual(Plan{ .slots = 1024, .shards = 1, .limit = 512 }, plan(512).?);
    try std.testing.expectEqual(Plan{ .slots = 2048, .shards = 2, .limit = 768 }, plan(1000).?);
    const big = plan(1 << 20).?;
    try std.testing.expectEqual(@as(usize, 64), big.shards);
    try std.testing.expectEqual(@as(u64, (1 << 21) / 64 * 3 / 4), big.limit);
}

test "page-aligned keys spread over the home slots" {
    var entries: [4096]Entry = @splat(empty);
    var shard: Shard = .{ .limit = 2048, .entries = &entries };
    var used: [4096]bool = @splat(false);
    var distinct: usize = 0;
    for (1..2049) |n| {
        const h = shard.home(hash(n * 4096));
        if (!used[h]) distinct += 1;
        used[h] = true;
    }
    // A uniform hash gives about 4096 * (1 - e^-0.5), roughly 1611.
    try std.testing.expect(distinct > 1400);
}
