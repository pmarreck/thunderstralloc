-- Worker reuse is a property of the original recording. Fix all CPU
-- samples so no host timing can change a decision under test.
local tsa = require("tsa1")
local reuse = require("reuse")
local decide = require("decide")
local A, F, R = tsa.ops.alloc, tsa.ops.free, tsa.ops.realloc

local function recorded(data)
  local t = assert(tsa.parse(data))
  local merged, dropped = tsa.merge(t)
  t.program, t.dropped = tsa.program(merged), dropped
  return t
end

local function decision(t, held, options)
  local rows = {}
  for r = 1, 3 do
    for _, part in ipairs({"choose", "validate"}) do
      for name, cpu in pairs({system = 100000, powcap = 50000}) do
        rows[#rows+1] = { subject = name, part = part, round = r, ops = 1000, cpu_ns = cpu }
      end
    end
  end
  local args = { trace = t, summary = t.summary, validation = held, split = math.floor(t.program.n / 2),
    native = "system", rows = rows, min_allocs = 1 }
  for k, v in pairs(options or {}) do args[k] = v end
  return decide.decide(args)
end

return function(test, eq, trace, dir)
  -- Two workers, 64 blocks per producer per batch. Double the number
  -- of one-way batches to give both cases 16,384 transferred blocks.
  local function handoffs(ring)
    local events = {}
    local workers = ring and 2 or 1
    for start = 0, 16384/workers - 1, 64 do
      for op = A, F do
        for owner = 0, workers-1 do
          local thread = op == A and owner or 1-owner
          for i = start, start+63 do
            events[#events+1] = {op, thread, 3, owner, i, 128}
          end
        end
      end
    end
    return trace(events, {threads = 2, allocs = 16384, frees = 16384, transfers = 16384,
      peak_live_bytes = 128*64*workers})
  end
  local ring, oneway = handoffs(true), handoffs(false)
  local balanced, dedicated = recorded(ring), recorded(oneway)

  test("equal transfers and CPU separate balanced rings from dedicated consumers", function()
    for _, t in ipairs({balanced, dedicated}) do
      local result = decision(t)
      eq(result.outcome, t == balanced and "recommend" or "abstain")
      eq(result.policy, "powcap")
      eq(#result.reuse, 2)
      for _, w in ipairs(result.reuse) do
        eq(w.requests, 8192)
        eq(w.transfers, 8192)
        eq(w.possible, t == balanced and 8192-128 or 0)
        eq(w.matched, w.possible)
      end
    end
  end)

  test("the held-out recording can veto an otherwise confirmed cache win", function()
    local r = decision(balanced, dedicated)
    eq(r.outcome, "abstain")
    assert(r.reasons[1]:find("held-out input", 1, true))
    eq(r.reuse[1].matched, 16384-128)
    eq(r.reuse[2].matched, 0)
    eq(decision(dedicated, balanced).outcome, "abstain")
    eq(decision(balanced, balanced).outcome, "recommend")
    eq(decision(dedicated, balanced, {ops = 1000, program_cpu_ns = 1e9}).outcome, "stay-native")
  end)

  local function sample(events, fields)
    return recorded(trace(events, fields or {threads = 2, allocs = 2}))
  end

  test("only the held-out input has multiple lanes", function()
    local single = sample({{A,0,4,0,0,64}, {F,0,4,0,0,64}}, {threads = 1, allocs = 1})
    local r = decision(single, dedicated)
    eq(r.outcome, "abstain")
    eq(#r.reuse, 1)
    eq(r.reuse[1].part, "held-out")
    eq(decision(single, single).outcome, "recommend")
    eq(decision(balanced, single).reuse[1].part, "selection")
  end)

  local function analyze(events, policy)
    return reuse.assess(policy or "powcap", sample(events), nil, balanced)[1]
  end

  test("only a later, same-class request on the freeing worker can reuse a transfer", function()
    -- The same two sizes share a power-of-two class but have separate
    -- quarter classes. Neither the early request nor cleanup can help.
    local events = {
      {A,1,4,1,0,128}, {A,0,4,0,0,65}, {F,1,4,0,0,65}, {A,1,4,1,1,128},
    }
    eq(analyze(events).matched, 1)
    eq(analyze(events, "quartercap").matched, 0)
    events[4] = nil
    eq(analyze(events).matched, 0)
    eq(analyze(events).transfers, 1)
  end)

  test("a later request counts at most once even with competing releases", function()
    local w = analyze({
      {A,0,4,0,0,128}, {A,0,4,0,1,128}, {A,1,4,1,0,128},
      {F,1,4,0,0,128}, {F,1,4,0,1,128}, {F,1,4,1,0,128}, {A,1,4,1,1,128},
    })
    eq(w.transfers, 2)
    eq(w.matched, 1)
    eq(w.possible, 1)
  end)

  test("the evidence follows the allocation alignment and the latest layout", function()
    local w = analyze({
      {A,0,5,0,0,64}, {F,1,4,0,0,64}, {A,0,4,0,1,16385}, {F,1,4,0,1,16385},
      {A,0,4,0,2,80}, {R,1,4,0,2,112}, {R,1,4,0,2,256},
      {F,1,4,0,2,256}, {A,1,4,1,0,128}, {A,1,4,1,1,256},
    })
    eq(w.requests, 4)
    eq(w.transfers, 1)
    eq(w.matched, 1)
    eq(w.possible, 2)
  end)

  test("live blocks cross a split but idle blocks cannot leak past it", function()
    local t = sample({
      {A,0,4,0,0,128}, {A,0,4,0,1,256}, {F,1,4,0,0,128},
      {F,1,4,0,1,256}, {A,1,4,1,0,128}, {A,1,4,1,1,256},
    })
    local windows = reuse.assess("powcap", t, 3)
    eq(windows[1].transfers, 1)
    eq(windows[2].transfers, 1)
    eq(windows[2].matched, 1)
    eq(windows[2].possible, 1)
  end)

  test("a local win with a separate one-way handoff keeps the warning", function()
    local t = sample({
      {A,0,4,0,0,128}, {A,0,4,0,1,64}, {F,1,4,0,0,128},
      {F,0,4,0,1,64}, {A,0,4,0,2,64},
    })
    local r = decision(t, balanced)
    eq(r.outcome, "recommend")
    eq(r.reuse[1].matched, 0)
    eq(r.reuse[1].possible, 1)
    assert(table.concat(r.caveats):find("only local reuse", 1, true))
  end)

  test("shared lanes, incomplete traces and dropped events cannot certify a cache", function()
    for _, flag in ipairs({1, 2, 4}) do
      local invalid = sample({{A,0,4,0,0,16}}, {allocs = 1, threads = 2, flags = flag})
      eq(decision(balanced, invalid).outcome, "abstain")
      eq(decision(invalid, balanced).outcome, "abstain")
    end
    local dropped = sample({{A,0,4,0,0,16}, {F,1,4,0,1,16}})
    eq(decision(dropped, balanced).outcome, "abstain")
    local lost = sample({{A,0,4,0,0,16}}, {allocs = 1, threads = 2, dropped_events = 1})
    eq(decision(balanced, lost).outcome, "abstain")
  end)

  test("a held-out window of synthetic frees supplies no evidence", function()
    local t = sample({{A,0,4,0,0,16}, {A,1,4,1,0,16}})
    local r = decision(t)
    eq(r.outcome, "abstain")
    assert(r.reuse[2].error:find("synthetic cleanup", 1, true))
    eq(r.reuse[2].transfers, 0)
  end)

  test("standard alternatives remain eligible with one-way releases", function()
    local rows = {}
    for r = 1, 3 do
      for _, part in ipairs({"choose", "validate"}) do
        for name, cost in pairs({smp = 100, c = 50, pow64 = 70}) do
          rows[#rows + 1] = { subject = name, part = part, round = r, ops = 1, cpu_ns = cost }
        end
      end
    end
    local result = decision(dedicated, dedicated, {native = "smp", standard = {smp = true, c = true}, rows = rows})
    eq(result.outcome, "recommend")
    eq(result.policy, "c")
    eq(result.reuse_policy, "pow64")
    eq(result.reuse[2].matched, 0)
  end)

  if not dir then return end
  local function save(name, bytes)
    local f = assert(io.open(dir .. "/" .. name, "wb"))
    assert(f:write(bytes))
    assert(f:close())
  end
  save("ring.tsa", ring)
  save("oneway.tsa", oneway)
  -- Exercise each class at both ends, the first bypass size, and the
  -- first over-aligned request. The real allocators supply the verdict.
  for name, map in pairs(reuse.policies) do
    local lines = {"policy " .. name}
    local function check(size, align, bytes)
      lines[#lines+1] = ("alloc x %d align=%d\nfree x\nexpect idle_bytes=%d\ntrim"):format(size, align, bytes)
    end
    for unit = 1, 1024 do
      if map[unit] ~= map[unit-1] then check((unit-1)*16+1, 16, map[unit]*16) end
      if map[unit] ~= map[unit+1] then check(unit*16, 16, map[unit]*16) end
    end
    check(16385, 16, 0)
    check(64, 32, 0)
    save(name .. ".scn", table.concat(lines, "\n") .. "\n")
  end
end
