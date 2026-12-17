-- Upper bounds on reuse within a recorded input. A free supplies one
-- future request on the same lane in the same class. Ignore eviction,
-- caps and other consumers when computing the best possible match for
-- a transferred block. Even this optimistic bound is zero for a strict
-- producer/consumer pair.
local ffi = require("ffi")
local ops = require("tsa1").ops
local M = {}
local THREADS_FULL = 4
local MAX_UNITS, STRIDE = 1024, 2048

-- Capacities in 16-byte units. The integration test checks the class
-- boundaries against both implementations through their contract runners.
local function classes(next_cap)
  local t, prev, cap = {}, 0, 1
  for u = 1, MAX_UNITS do
    if u > cap then prev, cap = cap, next_cap(prev, cap) end
    t[u] = cap
  end
  assert(cap < STRIDE, "class capacities must fit within one lane")
  return t
end
local pow = classes(function(_, n) return n * 2 end)
local fib = classes(function(prev, n) return n + math.max(1, prev) end)
local quarter = classes(function(_, n)
  local step = 1
  while n >= step * 8 do step = step * 2 end
  return n + step
end)
M.policies = {
  last_block = pow, pow1 = pow, pow64 = pow, powcap = pow,
  quarter64 = quarter, quartercap = quarter, hybrid = quarter, fib64 = fib,
}

local function shared(s)
  return bit.band(s.flags, THREADS_FULL) ~= 0
end

function M.multithreaded(t)
  return t.summary.threads > 1 or shared(t.summary) or t.program.threads > 1
end

local function incomplete(t)
  local s = t.summary
  if shared(s) then return "several threads shared a recorder lane" end
  if s.flags ~= 0 or s.dropped_events ~= 0 or s.untracked_allocs ~= 0 or s.unknown_frees ~= 0 then
    return "the recording is incomplete"
  end
  if t.dropped.unmatched + t.dropped.cycles > 0 then return "the merge dropped events" end
  if t.program.threads > s.threads then return "lane IDs exceed the reported thread count" end
end

local function window(part)
  return { part = part, requests = 0, possible = 0, transfers = 0, matched = 0 }
end

-- A slot's class, alignment and owner survive a split. Idle blocks do
-- not cross the boundary. Never consult the replay's synthetic cleanup.
local function scan(t, map, first, second, split)
  local err = incomplete(t)
  if err then
    first.error = err
    if second then second.error = err end
    return
  end
  local p = t.program
  if second and split >= p.n - p.tail then second.error = "only synthetic cleanup remains" end
  local live = ffi.new("uint16_t[?]", p.slots)
  local owner = ffi.new("uint8_t[?]", p.slots)
  local align = ffi.new("uint8_t[?]", p.slots)
  local result = first
  local available, remote = {}, {}
  for i = 0, p.n - p.tail - 1 do
    if i == split then
      result, available, remote = second, {}, {}
    end
    local o = p.ops[i]
    local slot, lane = o.slot, o.thread
    if o.op == ops.alloc then align[slot] = o.align end
    local old, new = live[slot], 0
    if o.op ~= ops.free and align[slot] <= 4 then
      new = map[math.ceil(math.max(1, o.size) / 16)] or 0
    end
    if old ~= new then
      -- A class-changing resize obtains its new block before returning
      -- the old one. In-class resizes do neither.
      local base = lane * STRIDE
      if new > 0 then
        result.requests = result.requests + 1
        local key = base + new
        if (available[key] or 0) > 0 then
          result.possible = result.possible + 1
          available[key] = available[key] - 1
          -- Prefer remote frees whenever possible. Other choices can
          -- only reduce how many handoffs a worker can reuse.
          if (remote[key] or 0) > 0 then
            result.matched = result.matched + 1
            remote[key] = remote[key] - 1
          end
        end
      end
      if old > 0 then
        local key = base + old
        available[key] = (available[key] or 0) + 1
        if owner[slot] ~= lane then
          result.transfers = result.transfers + 1
          remote[key] = (remote[key] or 0) + 1
        end
      end
      live[slot], owner[slot] = new, lane
    end
  end
end

function M.assess(policy, trace, split, validation)
  local map = M.policies[policy]
  local choose, held = window("selection"), window("held-out")
  if not map then
    choose.error = "unknown cache classes for " .. policy
    return {choose}
  end
  if not validation then
    scan(trace, map, choose, held, assert(split))
    return {choose, held}
  end
  local results = {}
  local function assess_input(t, w)
    if M.multithreaded(t) then
      scan(t, map, w)
      results[#results+1] = w
    end
  end
  assess_input(trace, choose)
  assess_input(validation, held)
  return results
end

return M
