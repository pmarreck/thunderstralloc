-- Tests for the advisor's trace reader, converter and decision rule.
-- usage: luajit advisor/test.lua   (from the repository root)
package.path = "advisor/?.lua;" .. package.path
local tsa1 = require("tsa1")
local decide = require("decide")
local threadcached = require("threadcached")

local failures, ran = 0, 0
local function test(name, f)
  ran = ran + 1
  local ok, err = pcall(f)
  if not ok then
    failures = failures + 1
    io.stderr:write(("FAIL %s: %s\n"):format(name, tostring(err)))
  end
end
local function eq(a, b, what)
  if a ~= b then error(("%s: expected %s, got %s"):format(what or "value", tostring(b), tostring(a)), 2) end
end

local function le32(n)
  return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end
local function le64(n) return le32(n % 4294967296) .. le32(math.floor(n / 4294967296)) end

-- Build a TSA1 trace from events { op, thread, align, owner, object, size }.
local function trace(events, summary)
  summary = summary or {}
  local parts = { "TSA1", le32(1), le32(16 + 8 + 16 * 8 + 96 * 8), le32(12), le32(1), le32(summary.flags or 0) }
  for _, f in ipairs(tsa1.summary_fields) do
    parts[#parts + 1] = le64(f == "events" and #events or (summary[f] or 0))
  end
  for _ = 1, 96 do parts[#parts + 1] = le64(0) end
  for _, e in ipairs(events) do
    parts[#parts + 1] = string.char(e[1], e[2], e[3], e[4]) .. le32(e[5]) .. le32(e[6])
  end
  return table.concat(parts)
end
local A, F, R, P = 1, 2, 3, 4

-- Merge and program a trace given as event lists; returns the program and
-- the merged events as { op, thread, owner, object } tables.
local function run(events)
  local t = assert(tsa1.parse(trace(events)))
  local m, dropped = tsa1.merge(t)
  local merged = {}
  for j = 0, m.n - 1 do
    local e = t.events[m.index[j]]
    merged[#merged + 1] = { op = m.as_alloc[j] == 1 and A or e.op, thread = e.thread, owner = e.owner, object = e.object }
  end
  return merged, dropped, tsa1.program(m)
end

test("parse reads the summary and every event", function()
  local t = assert(tsa1.parse(trace({ { A, 0, 4, 0, 0, 48 }, { F, 0, 4, 0, 0, 48 } }, { allocs = 1, frees = 1, threads = 1 })))
  eq(t.summary.allocs, 1, "allocs")
  eq(t.summary.events, 2, "events")
  eq(t.n, 2, "parsed events")
  eq(t.events[0].size, 48, "size")
  eq(t.events[1].op, F, "op")
end)

test("parse refuses truncated and foreign input", function()
  assert(not tsa1.parse("TSR1xxxxxxxxxxxx"))
  local s = trace({ { A, 0, 4, 0, 0, 48 } })
  assert(not tsa1.parse(s:sub(1, #s - 1)), "truncated event accepted")
  assert(not tsa1.parse(trace({ { 9, 0, 4, 0, 0, 48 } })), "unknown operation accepted")
end)

test("a release exported before its allocation is merged after it", function()
  -- Thread 1's chunk was claimed first, so its release of thread 0's object
  -- precedes the allocation in the export.
  local merged, dropped = run({ { F, 1, 4, 0, 0, 32 }, { A, 0, 4, 0, 0, 32 } })
  eq(#merged, 2, "events kept")
  eq(merged[1].op, A, "first")
  eq(merged[2].op, F, "second")
  eq(dropped.unmatched + dropped.cycles, 0, "dropped")
end)

test("each thread keeps its own order", function()
  local merged = run({ { A, 0, 4, 0, 0, 16 }, { A, 0, 4, 0, 1, 16 }, { A, 1, 4, 1, 0, 16 }, { F, 0, 4, 0, 1, 16 } })
  local seen = {}
  for _, e in ipairs(merged) do
    if e.thread == 0 then seen[#seen + 1] = e.op * 10 + e.object end
  end
  eq(table.concat(seen, ","), "10,11,21", "thread 0 order")
end)

test("a release from another thread waits for the owner's reallocations", function()
  -- Thread 1's release was exported first; thread 0 allocates and then
  -- reallocates the object, which must both precede the release.
  local merged, dropped = run({ { F, 1, 4, 0, 0, 108 }, { A, 0, 4, 0, 0, 54 }, { R, 0, 4, 0, 0, 108 } })
  eq(dropped.unmatched + dropped.cycles, 0, "dropped")
  eq(#merged, 3, "kept")
  eq(merged[1].op * 100 + merged[2].op * 10 + merged[3].op, A * 100 + R * 10 + F, "order")
end)

test("objects the log never allocated are dropped or begin at their reallocation", function()
  local merged, dropped = run({ { F, 0, 4, 0, 7, 16 }, { R, 0, 4, 0, 8, 64 }, { F, 0, 4, 0, 8, 64 } })
  eq(dropped.unmatched, 2, "unmatched")
  eq(#merged, 2, "kept")
  eq(merged[1].op, A, "reallocation became an allocation")
  eq(merged[2].op, F, "then released")
end)

test("an impossible cycle is broken and counted", function()
  -- Each thread first releases what the other allocates later.
  local merged, dropped = run({ { F, 0, 4, 1, 0, 16 }, { A, 0, 4, 0, 0, 16 }, { F, 1, 4, 0, 0, 16 }, { A, 1, 4, 1, 0, 16 } })
  eq(dropped.cycles, 1, "cycles")
  eq(#merged, 3, "kept")
end)

test("programs reuse slots and release what is still live", function()
  -- One thread, so the merge keeps this order.
  local _, _, p = run({
    { A, 0, 4, 0, 0, 16 }, { A, 0, 4, 0, 1, 32 }, { F, 0, 4, 0, 0, 16 },
    { A, 0, 4, 0, 2, 48 }, { P, 0, 0, 0, 3, 0 }, { R, 0, 4, 0, 2, 96 },
  })
  eq(p.slots, 2, "slots")
  eq(p.threads, 1, "threads")
  eq(p.n, 7, "operations (phase dropped, two releases appended)")
  eq(p.ops[3].slot, 0, "freed slot reused")
  eq(p.ops[4].op, R, "reallocation kept")
  eq(p.tail, 2, "releases appended")
  eq(p.ops[5].size, 96, "release uses the latest size")
end)

test("encoding has the documented layout", function()
  local _, _, p = run({ { A, 0, 4, 0, 0, 48 } })
  local s = tsa1.encode(p, 1)
  eq(#s, 24 + 2 * 12, "length")
  eq(s:sub(1, 4), "TSR1", "magic")
  eq(s:byte(25), A, "op")
  eq(s:byte(27), 4, "align")
  eq(s:byte(33), 48, "size")
  eq(s:byte(37), F, "appended release")
end)

test("concatenated programs keep both parts", function()
  local _, _, p = run({ { A, 0, 4, 0, 0, 48 }, { F, 0, 4, 0, 0, 48 } })
  local _, _, q = run({ { A, 0, 4, 0, 0, 16 }, { A, 1, 4, 1, 0, 16 } })
  local c = tsa1.concat(p, q)
  eq(c.n, 2 + 4, "operations")
  eq(c.slots, 2, "slots")
  eq(c.threads, 2, "threads")
  eq(c.ops[2].size, 16, "second program follows the first")
end)

test("ThreadCached measurements distinguish pass-through from a bypass", function()
  local function sample(s)
    return threadcached.sample("threadcached-v1," .. s, "native", 10, 4)
  end
  local cpu, held, idle = sample("native,10,30,4,12,0,0,9,0")
  eq(cpu, 30)
  eq(held, 12)
  eq(idle, 0)
  for _, bad in ipairs({
    "native,10,30,4,12,0,0,0,0", -- no policy counters
    "native,10,30,5,12,0,0,9,0", -- wrong held-out operations
    "native,10,0,4,12,0,0,9,0", -- missing CPU
    "powcap,10,30,4,12,1,1,7,16", -- wrong subject
  }) do
    assert(not pcall(sample, bad), "accepted " .. bad)
  end
  assert(not pcall(threadcached.sample, "threadcached-v1,system,10,30,4,12,8,0,0,0", "system", 10, 4))
end)

require("test-reuse")(test, eq, trace, arg[1])
for name, f in pairs(decide.tests or {}) do test("decide: " .. name, f) end

if failures > 0 then
  io.stderr:write(("%d of %d advisor tests failed\n"):format(failures, ran))
  os.exit(1)
end
print(("advisor: %d tests passed"):format(ran))
