-- Read TSA1 allocation traces (docs/TRACE_FORMAT.md) and turn them into
-- replay programs: one operation sequence over reusable slots, every
-- thread's events in its own order and every object's events in causal
-- order, split into a part to choose on and a held-out part to validate on.

local M = {}

local byte = string.byte

local function u32(s, at)
  local a, b, c, d = byte(s, at, at + 3)
  return a + b * 0x100 + c * 0x10000 + d * 0x1000000
end

local function u64(s, at)
  local hi = u32(s, at + 4)
  assert(hi < 0x200000, "counter exceeds 2^53")
  return u32(s, at) + hi * 0x100000000
end

-- tsa_summary fields in declaration order (docs/TRACE_FORMAT.md).
M.summary_fields = {
  "allocs", "frees", "reallocs", "phases", "unknown_frees", "untracked_allocs",
  "live_blocks", "live_bytes", "peak_live_blocks", "peak_live_bytes",
  "transfers", "threads", "overaligned", "large", "events", "dropped_events",
}
M.lifetime_buckets, M.size_buckets = 32, 64
M.ops = { alloc = 1, free = 2, realloc = 3, phase = 4 }

--- Parse a TSA1 trace. Returns { summary = {...}, events = { {op, thread,
--- align, owner, object, size}, ... } } or nil and an error message.
function M.parse(s)
  if #s < 16 or s:sub(1, 4) ~= "TSA1" then return nil, "not a TSA1 trace" end
  local version, header, event_size = u32(s, 5), u32(s, 9), u32(s, 13)
  if version ~= 1 then return nil, "unsupported TSA1 version " .. version end
  local want = 16 + 8 + #M.summary_fields * 8 + (M.lifetime_buckets + M.size_buckets) * 8
  if header < want or event_size < 12 or #s < header then return nil, "truncated or unknown header" end
  local sm = { abi_version = u32(s, 17), flags = u32(s, 21) }
  local at = 25
  for _, f in ipairs(M.summary_fields) do sm[f] = u64(s, at); at = at + 8 end
  sm.lifetimes, sm.sizes = {}, {}
  for i = 1, M.lifetime_buckets do sm.lifetimes[i] = u64(s, at); at = at + 8 end
  for i = 1, M.size_buckets do sm.sizes[i] = u64(s, at); at = at + 8 end
  if #s ~= header + sm.events * event_size then
    return nil, ("expected %d events, found %d bytes of them"):format(sm.events, #s - header)
  end
  local events = {}
  at = header + 1
  for i = 1, sm.events do
    local op, thread, align, owner = byte(s, at, at + 3)
    if op < 1 or op > 4 then return nil, ("event %d has unknown operation %d"):format(i, op) end
    events[i] = { op = op, thread = thread, align = align, owner = owner,
                  object = u32(s, at + 4), size = u32(s, at + 8) }
    at = at + event_size
  end
  return { summary = sm, events = events }
end

--- Merge the threads' event sequences into one causal sequence.
--- Returns the merged events and counts of what had to be dropped.
function M.merge(events)
  local queues, order = {}, {}
  for _, e in ipairs(events) do
    local q = queues[e.thread]
    if not q then q = { head = 1 }; queues[e.thread] = q; order[#order + 1] = e.thread end
    q[#q + 1] = e
  end
  table.sort(order)
  -- Objects whose allocation the log holds at all.
  local logged = {}
  for _, e in ipairs(events) do
    if e.op == M.ops.alloc then logged[e.owner * 4294967296 + e.object] = true end
  end
  local live, out = {}, {}
  local dropped = { unmatched = 0, cycles = 0 }
  local function ready(e)
    if e.op == M.ops.alloc or e.op == M.ops.phase then return true end
    local key = e.owner * 4294967296 + e.object
    return live[key] or not logged[key]
  end
  local function emit(e)
    local key = e.owner * 4294967296 + e.object
    if e.op == M.ops.alloc then
      live[key] = true
      out[#out + 1] = e
    elseif e.op == M.ops.phase then
      out[#out + 1] = e
    elseif live[key] then
      if e.op == M.ops.free then live[key] = nil end
      out[#out + 1] = e
    elseif e.op == M.ops.realloc then
      -- Its allocation was never logged: from here on it is a new object.
      live[key] = true
      out[#out + 1] = { op = M.ops.alloc, thread = e.thread, align = e.align, owner = e.owner, object = e.object, size = e.size }
      dropped.unmatched = dropped.unmatched + 1
    else
      dropped.unmatched = dropped.unmatched + 1
    end
  end
  local remaining = #events
  while remaining > 0 do
    local progressed = false
    -- Take one event at a time from each thread in turn, approximating
    -- concurrent progress.
    for _, t in ipairs(order) do
      local q = queues[t]
      local e = q[q.head]
      if e and ready(e) then
        emit(e); q.head = q.head + 1; remaining = remaining - 1; progressed = true
      end
    end
    if not progressed then
      -- Every head waits for an object another waiting head would allocate:
      -- no real execution orders events so. Drop the first waiting head.
      for _, t in ipairs(order) do
        local q = queues[t]
        if q[q.head] then
          q.head = q.head + 1; remaining = remaining - 1
          dropped.cycles = dropped.cycles + 1
          break
        end
      end
    end
  end
  return out, dropped
end

--- Map objects to slots. Returns { ops = { {op, thread, align, slot, size} },
--- slots = n, threads = n } ending with releases of everything still live.
function M.program(merged)
  local slot_of, free_slots, slots = {}, {}, 0
  local ops, threads = {}, 0
  local sizes = {}
  for _, e in ipairs(merged) do
    if e.thread + 1 > threads then threads = e.thread + 1 end
    if e.op ~= M.ops.phase then
      local key = e.owner * 4294967296 + e.object
      local slot = slot_of[key]
      if e.op == M.ops.alloc then
        slot = table.remove(free_slots)
        if not slot then slots = slots + 1; slot = slots - 1 end
        slot_of[key] = slot
        sizes[slot] = e.size
      elseif e.op == M.ops.free then
        slot_of[key] = nil
        free_slots[#free_slots + 1] = slot
      else
        sizes[slot] = e.size
      end
      ops[#ops + 1] = { op = e.op, thread = e.thread, align = e.align, slot = slot, size = e.size }
    end
  end
  -- Release what is still live, so a replay can repeat from a clean state.
  local live = {}
  for _, slot in pairs(slot_of) do live[#live + 1] = slot end
  table.sort(live)
  for _, slot in ipairs(live) do
    ops[#ops + 1] = { op = M.ops.free, thread = 0, align = 4, slot = slot, size = sizes[slot] }
  end
  return { ops = ops, slots = slots, threads = math.max(threads, 1), tail = #live }
end

local function le32(n)
  return string.char(n % 0x100, math.floor(n / 0x100) % 0x100, math.floor(n / 0x10000) % 0x100, math.floor(n / 0x1000000) % 0x100)
end

--- Serialize a program as TSR1 (advisor/README.md), with `split` operations
--- in the part to choose on.
function M.encode(p, split)
  local parts = { "TSR1", le32(1), le32(p.threads), le32(p.slots), le32(#p.ops), le32(split) }
  for _, o in ipairs(p.ops) do
    parts[#parts + 1] = string.char(o.op, o.thread, o.align, 0) .. le32(o.slot) .. le32(o.size)
  end
  return table.concat(parts)
end

return M
