-- Tests for the advisor's trace reader, converter and decision rule.
-- usage: luajit advisor/test.lua   (from the repository root)
package.path = "advisor/?.lua;" .. package.path
local tsa1 = require("tsa1")
local decide = require("decide")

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

test("parse reads the summary and every event", function()
  local t = assert(tsa1.parse(trace({ { A, 0, 4, 0, 0, 48 }, { F, 0, 4, 0, 0, 48 } }, { allocs = 1, frees = 1, threads = 1 })))
  eq(t.summary.allocs, 1, "allocs")
  eq(t.summary.events, 2, "events")
  eq(#t.events, 2, "parsed events")
  eq(t.events[1].size, 48, "size")
  eq(t.events[2].op, F, "op")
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
  local merged, dropped = tsa1.merge({
    { op = F, thread = 1, align = 4, owner = 0, object = 0, size = 32 },
    { op = A, thread = 0, align = 4, owner = 0, object = 0, size = 32 },
  })
  eq(#merged, 2, "events kept")
  eq(merged[1].op, A, "first")
  eq(merged[2].op, F, "second")
  eq(dropped.unmatched + dropped.cycles, 0, "dropped")
end)

test("each thread keeps its own order", function()
  local merged = tsa1.merge({
    { op = A, thread = 0, align = 4, owner = 0, object = 0, size = 16 },
    { op = A, thread = 0, align = 4, owner = 0, object = 1, size = 16 },
    { op = A, thread = 1, align = 4, owner = 1, object = 0, size = 16 },
    { op = F, thread = 0, align = 4, owner = 0, object = 1, size = 16 },
  })
  local seen = {}
  for _, e in ipairs(merged) do
    if e.thread == 0 then seen[#seen + 1] = e.op * 10 + e.object end
  end
  eq(table.concat(seen, ","), "10,11,21", "thread 0 order")
end)

test("objects the log never allocated are dropped or begin at their reallocation", function()
  local merged, dropped = tsa1.merge({
    { op = F, thread = 0, align = 4, owner = 0, object = 7, size = 16 },
    { op = R, thread = 0, align = 4, owner = 0, object = 8, size = 64 },
    { op = F, thread = 0, align = 4, owner = 0, object = 8, size = 64 },
  })
  eq(dropped.unmatched, 2, "unmatched")
  eq(#merged, 2, "kept")
  eq(merged[1].op, A, "reallocation became an allocation")
  eq(merged[2].op, F, "then released")
end)

test("an impossible cycle is broken and counted", function()
  -- Each thread first releases what the other allocates later.
  local merged, dropped = tsa1.merge({
    { op = F, thread = 0, align = 4, owner = 1, object = 0, size = 16 },
    { op = A, thread = 0, align = 4, owner = 0, object = 0, size = 16 },
    { op = F, thread = 1, align = 4, owner = 0, object = 0, size = 16 },
    { op = A, thread = 1, align = 4, owner = 1, object = 0, size = 16 },
  })
  eq(dropped.cycles, 1, "cycles")
  eq(#merged, 3, "kept")
end)

test("programs reuse slots and release what is still live", function()
  local p = tsa1.program({
    { op = A, thread = 0, align = 4, owner = 0, object = 0, size = 16 },
    { op = A, thread = 0, align = 4, owner = 0, object = 1, size = 32 },
    { op = F, thread = 0, align = 4, owner = 0, object = 0, size = 16 },
    { op = A, thread = 1, align = 4, owner = 1, object = 0, size = 48 },
    { op = P, thread = 0, align = 0, owner = 0, object = 3, size = 0 },
    { op = R, thread = 1, align = 4, owner = 1, object = 0, size = 96 },
  })
  eq(p.slots, 2, "slots")
  eq(p.threads, 2, "threads")
  eq(#p.ops, 7, "operations (phase dropped, two releases appended)")
  eq(p.ops[4].slot, 0, "freed slot reused")
  eq(p.ops[5].op, R, "reallocation kept")
  eq(p.tail, 2, "releases appended")
  eq(p.ops[6].size, 96, "release uses the latest size")
end)

test("encoding has the documented layout", function()
  local s = tsa1.encode({ ops = { { op = A, thread = 0, align = 4, slot = 3, size = 48 } }, slots = 4, threads = 1 }, 1)
  eq(#s, 24 + 12, "length")
  eq(s:sub(1, 4), "TSR1", "magic")
  eq(s:byte(25), A, "op")
  eq(s:byte(27), 4, "align")
  eq(s:byte(29), 3, "slot")
  eq(s:byte(33), 48, "size")
end)

for name, f in pairs(decide.tests or {}) do test("decide: " .. name, f) end

if failures > 0 then
  io.stderr:write(("%d of %d advisor tests failed\n"):format(failures, ran))
  os.exit(1)
end
print(("advisor: %d tests passed"):format(ran))
