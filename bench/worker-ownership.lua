-- Usage: luajit bench/worker-ownership.lua TRACE.tsa
-- Counts only. TSA1 preserves order within a thread but records no timeline.
local tsa = require("advisor.tsa1")
local f = assert(io.open(assert(arg[1], "expected a TSA1 recording"), "rb"))
local trace = assert(tsa.parse(f:read("a")))
f:close()

local s = trace.summary
assert(s.flags == 0 and s.dropped_events == 0 and s.untracked_allocs == 0 and s.unknown_frees == 0,
  "need a complete recording with separate thread lanes")

local rows = {}
for id = 0, s.threads-1 do
  rows[id] = { alloc = 0, free = 0, received = 0, sent = 0 }
end
for i = 0, trace.n-1 do
  local e = trace.events[i]
  local worker = assert(rows[e.thread], "unexpected thread")
  if e.op == tsa.ops.alloc then
    assert(e.thread == e.owner, "unexpected allocation owner")
    worker.alloc = worker.alloc + 1
  elseif e.op == tsa.ops.free then
    worker.free = worker.free + 1
    if e.thread ~= e.owner then
      local source = assert(rows[e.owner], "unexpected owner")
      worker.received = worker.received + 1
      source.sent = source.sent + 1
    end
  end
end

local alloc, free, remote = 0, 0, 0
for _, r in pairs(rows) do
  alloc, free, remote = alloc + r.alloc, free + r.free, remote + r.received
  assert(r.sent <= r.alloc)
end
assert(alloc == s.allocs and free == s.frees and remote == s.transfers, "event counts disagree with summary")

print("thread,allocations,releases,released_from_others,released_by_others")
for id = 0, s.threads-1 do
  local r = rows[id]
  print(table.concat({id, r.alloc, r.free, r.received, r.sent}, ","))
end
