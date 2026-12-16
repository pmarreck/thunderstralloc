-- Read TSA1 allocation traces (docs/TRACE_FORMAT.md) and turn them into
-- replay programs: one operation sequence over reusable slots, every
-- thread's events in its own order and every object's events in causal
-- order, split into a part to choose on and a held-out part to validate on.
--
-- Traces run to tens of millions of events, so events stay packed in the
-- trace's own bytes and every working set is a flat FFI array. Object
-- numbers are dense per owning thread, so per-object state is indexed by
-- (owner, object) without hashing.

local ffi = require("ffi")
local bit = require("bit")

ffi.cdef [[
typedef struct { uint8_t op, thread, align, owner; uint32_t object, size; } tsa1_event;
typedef struct { uint8_t op, thread, align, pad; uint32_t slot, size; } tsr1_op;
]]
assert(ffi.abi("le"), "TSA1 and TSR1 are little-endian; this reader assumes a little-endian host")

local M = {}

M.ops = { alloc = 1, free = 2, realloc = 3, phase = 4 }
local ALLOC, FREE, REALLOC, PHASE = 1, 2, 3, 4

-- tsa_summary fields in declaration order (docs/TRACE_FORMAT.md).
M.summary_fields = {
  "allocs", "frees", "reallocs", "phases", "unknown_frees", "untracked_allocs",
  "live_blocks", "live_bytes", "peak_live_blocks", "peak_live_bytes",
  "transfers", "threads", "overaligned", "large", "events", "dropped_events",
}
M.lifetime_buckets, M.size_buckets = 32, 64

local function u32(p, at) return ffi.cast("const uint32_t *", p + at)[0] end
local function u64(p, at)
  local v = ffi.cast("const uint64_t *", p + at)[0]
  assert(v < 2 ^ 53, "counter exceeds 2^53")
  return tonumber(v)
end

--- Parse a TSA1 trace held in string `s`. Returns { summary, n, events }
--- (events: a pointer into `s`, which the result keeps alive) or nil and
--- an error message.
function M.parse(s)
  if #s < 16 or s:sub(1, 4) ~= "TSA1" then return nil, "not a TSA1 trace" end
  local p = ffi.cast("const uint8_t *", s)
  local version, header, event_size = u32(p, 4), u32(p, 8), u32(p, 12)
  if version ~= 1 then return nil, "unsupported TSA1 version " .. version end
  local want = 16 + 8 + #M.summary_fields * 8 + (M.lifetime_buckets + M.size_buckets) * 8
  if header < want or event_size ~= 12 or #s < header then return nil, "truncated or unknown header" end
  local sm = { abi_version = u32(p, 16), flags = u32(p, 20) }
  local at = 24
  for _, f in ipairs(M.summary_fields) do sm[f] = u64(p, at); at = at + 8 end
  sm.lifetimes, sm.sizes = {}, {}
  for i = 1, M.lifetime_buckets do sm.lifetimes[i] = u64(p, at); at = at + 8 end
  for i = 1, M.size_buckets do sm.sizes[i] = u64(p, at); at = at + 8 end
  if #s ~= header + sm.events * event_size then
    return nil, ("expected %d events, found %d bytes of them"):format(sm.events, #s - header)
  end
  local n = sm.events
  local ev = ffi.cast("const tsa1_event *", p + header)
  for i = 0, n - 1 do
    local op = ev[i].op
    if op < ALLOC or op > PHASE then return nil, ("event %d has unknown operation %d"):format(i + 1, op) end
  end
  return { summary = sm, n = n, events = ev, bytes = s }
end

-- Per-owner dense arrays sized by the highest object number each owner uses.
local function per_owner(t, ctype)
  local top = {}
  for i = 0, t.n - 1 do
    local e = t.events[i]
    if e.op ~= PHASE then
      local o = e.owner
      if not top[o] or e.object > top[o] then top[o] = e.object end
    end
  end
  local arrays = {}
  for o, hi in pairs(top) do arrays[o] = ffi.new(ctype, hi + 1) end
  return arrays
end

--- Merge the threads' event sequences into one causal sequence. Returns
--- { n, index (event numbers in merged order), as_alloc (1 where a
--- reallocation of an object the log never allocated becomes its
--- allocation) } and counts of what had to be dropped.
function M.merge(t)
  local n, ev = t.n, t.events
  -- Counting sort of event numbers by thread keeps each thread's order.
  local count = ffi.new("int32_t[256]")
  for i = 0, n - 1 do count[ev[i].thread] = count[ev[i].thread] + 1 end
  local start = ffi.new("int32_t[256]")
  for th = 1, 255 do start[th] = start[th - 1] + count[th - 1] end
  local fill = ffi.new("int32_t[256]")
  local by_thread = ffi.new("int32_t[?]", math.max(n, 1))
  for i = 0, n - 1 do
    local th = ev[i].thread
    by_thread[start[th] + fill[th]] = i
    fill[th] = fill[th] + 1
  end
  local threads = {}
  for th = 0, 255 do
    if count[th] > 0 then threads[#threads + 1] = { th = th, head = start[th], stop = start[th] + count[th] } end
  end

  -- A release is an object's last event: it waits until the object is live
  -- and every reallocation of it is merged, whichever threads made them.
  local logged, live = per_owner(t, "uint8_t[?]"), per_owner(t, "uint8_t[?]")
  local reallocs = per_owner(t, "int32_t[?]")
  for i = 0, n - 1 do
    local e = ev[i]
    if e.op == ALLOC then logged[e.owner][e.object] = 1
    elseif e.op == REALLOC then reallocs[e.owner][e.object] = reallocs[e.owner][e.object] + 1 end
  end

  local index = ffi.new("int32_t[?]", math.max(n, 1))
  local as_alloc = ffi.new("uint8_t[?]", math.max(n, 1))
  local out = 0
  local dropped = { unmatched = 0, cycles = 0 }

  local function ready(e)
    local op = e.op
    if op == ALLOC or op == PHASE then return true end
    if logged[e.owner][e.object] == 0 then return true end
    if live[e.owner][e.object] == 0 then return false end
    return op == REALLOC or reallocs[e.owner][e.object] == 0
  end
  local function emit(i)
    local e = ev[i]
    local op = e.op
    if op == ALLOC then
      live[e.owner][e.object] = 1
    elseif op ~= PHASE then
      if op == REALLOC then reallocs[e.owner][e.object] = reallocs[e.owner][e.object] - 1 end
      local l = live[e.owner]
      if l[e.object] == 1 then
        if op == FREE then l[e.object] = 0 end
      elseif op == REALLOC then
        -- Its allocation was never logged: from here on it is a new object.
        l[e.object] = 1
        as_alloc[out] = 1
        dropped.unmatched = dropped.unmatched + 1
      else
        dropped.unmatched = dropped.unmatched + 1
        return
      end
    end
    index[out] = i
    out = out + 1
  end

  local remaining = n
  while remaining > 0 do
    local progressed = false
    -- One event from each thread in turn approximates concurrent progress.
    for k = 1, #threads do
      local q = threads[k]
      if q.head < q.stop then
        local i = by_thread[q.head]
        if ready(ev[i]) then
          emit(i)
          q.head = q.head + 1
          remaining = remaining - 1
          progressed = true
        end
      end
    end
    if not progressed then
      -- Every head waits for an object another waiting head would allocate:
      -- no real execution orders events so. Drop the first waiting head.
      for k = 1, #threads do
        local q = threads[k]
        if q.head < q.stop then
          q.head = q.head + 1
          remaining = remaining - 1
          dropped.cycles = dropped.cycles + 1
          break
        end
      end
    end
  end
  return { n = out, index = index, as_alloc = as_alloc, trace = t }, dropped
end

--- Map objects to slots. Returns { n, ops (tsr1_op array), slots, threads,
--- tail }: phases dropped, and releases of everything still live appended.
function M.program(m)
  local t, ev = m.trace, m.trace.events
  local slot_of = per_owner(t, "int32_t[?]")
  local stack = ffi.new("int32_t[?]", math.max(m.n, 1))
  local free_top, slots, threads = 0, 0, 1
  local sizes = ffi.new("uint32_t[?]", math.max(m.n, 1))
  local live_count = 0
  local ops = ffi.new("tsr1_op[?]", math.max(m.n + 1, 1))
  local k = 0
  for j = 0, m.n - 1 do
    local e = ev[m.index[j]]
    local op = m.as_alloc[j] == 1 and ALLOC or e.op
    if e.thread + 1 > threads then threads = e.thread + 1 end
    if op ~= PHASE then
      local so = slot_of[e.owner]
      local slot
      if op == ALLOC then
        if free_top > 0 then free_top = free_top - 1; slot = stack[free_top]
        else slot = slots; slots = slots + 1 end
        so[e.object] = slot
        live_count = live_count + 1
      else
        slot = so[e.object]
        if op == FREE then
          stack[free_top] = slot
          free_top = free_top + 1
          live_count = live_count - 1
        end
      end
      local o = ops[k]
      o.op, o.thread, o.align, o.slot, o.size = op, e.thread, e.align, slot, e.size
      k = k + 1
      sizes[slot] = e.size
    end
  end
  -- Release what is still live, in slot order, so a replay can repeat.
  local is_free = ffi.new("uint8_t[?]", math.max(slots, 1))
  for i = 0, free_top - 1 do is_free[stack[i]] = 1 end
  local tail = 0
  if live_count > 0 then
    local grown = ffi.new("tsr1_op[?]", k + live_count)
    ffi.copy(grown, ops, k * 12)
    ops = grown
    for slot = 0, slots - 1 do
      if is_free[slot] == 0 then
        local o = ops[k]
        o.op, o.thread, o.align, o.slot, o.size = FREE, 0, 4, slot, sizes[slot]
        k, tail = k + 1, tail + 1
      end
    end
  end
  return { n = k, ops = ops, slots = slots, threads = threads, tail = tail }
end

--- Join programs end to end: a whole run to choose on, then held-out runs.
function M.concat(a, b)
  local ops = ffi.new("tsr1_op[?]", a.n + b.n)
  ffi.copy(ops, a.ops, a.n * 12)
  ffi.copy(ops + a.n, b.ops, b.n * 12)
  return { n = a.n + b.n, ops = ops, slots = math.max(a.slots, b.slots), threads = math.max(a.threads, b.threads), tail = b.tail }
end

local function le32(n)
  return string.char(n % 0x100, math.floor(n / 0x100) % 0x100, math.floor(n / 0x10000) % 0x100, math.floor(n / 0x1000000) % 0x100)
end

--- Serialize a program as TSR1 (advisor/README.md), with `split` operations
--- in the part to choose on.
function M.encode(p, split)
  return "TSR1" .. le32(1) .. le32(p.threads) .. le32(p.slots) .. le32(p.n) .. le32(split) .. ffi.string(p.ops, p.n * 12)
end

return M
