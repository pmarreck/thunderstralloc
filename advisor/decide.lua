-- The advisor's decision: recommend a policy, stay with the native
-- allocator, or abstain, from replay measurements of a recorded trace.
--
-- Input: {
--   summary = TSA1 summary of the recorded run,
--   trace, split, validation = original recording with its replay program,
--                 split index and optional independent held-out recording,
--   native = name of the native control subject,
--   standard = set of subjects that are standard allocators rather than
--              policies of this library; they compete like any candidate,
--              and recommending one means switching the program to it,
--   rows = { { subject, part = "choose" | "validate", round, ops, cpu_ns }, ... },
--   memory = { [subject] = { peak_idle_bytes, peak_held_bytes } },
--   band = noise band on CPU ratios (default 0.05),
--   idle_budget = largest acceptable peak idle bytes (default a quarter of
--                 the recorded live peak, at least 64 KiB),
--   min_allocs, min_rounds = evidence thresholds (defaults 10000, 3),
--   ops, program_cpu_ns = operations in the recorded run and the CPU the
--                 program spent in that run, when known: a win is
--                 recommended only if it saves at least min_saving (default
--                 0.01) of the program's CPU,
-- }
-- Ratios are native CPU over policy CPU per operation, paired by round:
-- above 1 means the policy is cheaper.

local reuse = require("reuse")
local M = {}

local band_ = bit.band
local LOG_FULL, LIVE_FULL = 1, 2

local function median(xs)
  local s = {}
  for i, x in ipairs(xs) do s[i] = x end
  table.sort(s)
  local n = #s
  if n == 0 then return nil end
  if n % 2 == 1 then return s[(n + 1) / 2] end
  return (s[n / 2] + s[n / 2 + 1]) / 2
end

local function stats(xs)
  local lo, hi = math.huge, -math.huge
  for _, x in ipairs(xs) do lo = math.min(lo, x); hi = math.max(hi, x) end
  return { median = median(xs), low = lo, high = hi, n = #xs }
end

-- Per-round CPU per operation: by[subject][part][round].
local function per_op(rows)
  local by = {}
  for _, r in ipairs(rows) do
    by[r.subject] = by[r.subject] or { choose = {}, validate = {} }
    local cell = by[r.subject][r.part]
    local c = cell[r.round] or { cpu = 0, ops = 0 }
    c.cpu, c.ops = c.cpu + r.cpu_ns, c.ops + r.ops
    cell[r.round] = c
  end
  return by
end

local function ratios(by, native, subject, part)
  local out = {}
  for round, n in pairs(by[native][part]) do
    local p = by[subject][part][round]
    if p and p.ops > 0 and n.ops > 0 then out[#out + 1] = (n.cpu / n.ops) / (p.cpu / p.ops) end
  end
  return out
end

-- Keep the evidence visible even when a standard allocator wins.
-- Only a cache recommendation can be blocked by this check.
local function review_reuse(input, result, policy)
  if not input.trace then return "missing worker reuse evidence" end
  result.reuse_policy = policy
  result.reuse = reuse.assess(policy, input.trace, input.split, input.validation)
  for _, w in ipairs(result.reuse) do
    if w.error then
      return w.part .. " input cannot establish worker reuse because " .. w.error
    elseif w.transfers > 0 and w.possible == 0 then
      return w.part .. " input has cross-thread releases and no later matching requests on the freeing threads"
    elseif w.transfers > 0 and w.matched == 0 then
      result.caveats[#result.caveats + 1] = w.part .. " input permits only local reuse. No transferred block has a later matching request."
    end
  end
end

function M.decide(input)
  local s = input.summary
  local band = input.band or 0.05
  local min_allocs = input.min_allocs or 10000
  local min_rounds = input.min_rounds or 3
  local budget = input.idle_budget or math.max(64 * 1024, (s.peak_live_bytes or 0) / 4)
  local result = { reasons = {}, caveats = {}, candidates = {} }
  local function finish(outcome, reason)
    result.outcome = outcome
    if reason then result.reasons[#result.reasons + 1] = reason end
    return result
  end

  local multi = (s.threads or 1) > 1 or input.trace and reuse.multithreaded(input.trace)
    or input.validation and reuse.multithreaded(input.validation)
  if multi then
    result.caveats[#result.caveats + 1] = "serial replay cannot reproduce contention between recorded threads"
  end

  -- Evidence the trace must carry before any measurement counts.
  if (s.allocs or 0) < min_allocs then
    return finish("abstain", ("only %d allocations were recorded (at least %d needed)"):format(s.allocs or 0, min_allocs))
  end
  if band_(s.flags or 0, LOG_FULL) ~= 0 and (s.dropped_events or 0) > (s.events or 0) then
    return finish("abstain", "the log holds less than half of the run")
  end
  if band_(s.flags or 0, LIVE_FULL) ~= 0 and (s.untracked_allocs or 0) * 100 > (s.allocs or 0) then
    return finish("abstain", "more than 1% of allocations could not be tracked")
  end

  local by = per_op(input.rows)
  if not by[input.native] then return finish("abstain", "no measurements of the native allocator") end
  local rounds = 0
  for _ in pairs(by[input.native].choose) do rounds = rounds + 1 end
  if rounds < min_rounds then
    return finish("abstain", ("only %d measurement rounds (at least %d needed)"):format(rounds, min_rounds))
  end

  -- Candidates within the memory budget, best median ratio first.
  local best, cache
  for subject in pairs(by) do
    if subject ~= input.native then
      local mem = (input.memory or {})[subject] or {}
      local c = { subject = subject, choose = stats(ratios(by, input.native, subject, "choose")), memory = mem }
      c.standard = (input.standard or {})[subject] == true
      c.within_budget = (mem.peak_idle_bytes or 0) <= budget
      result.candidates[#result.candidates + 1] = c
      if c.within_budget and c.choose.n > 0 then
        if not best or c.choose.median > best.choose.median then best = c end
        if not c.standard and subject ~= "native" and (not cache or c.choose.median > cache.choose.median) then
          cache = c
        end
      end
    end
  end
  table.sort(result.candidates, function(a, b) return (a.choose.median or 0) > (b.choose.median or 0) end)
  result.idle_budget = budget
  if not best then return finish("stay-native", "every policy exceeds the idle-memory budget") end
  result.policy = best.subject
  result.standard = best.standard
  result.choose = best.choose

  local veto = multi and cache and review_reuse(input, result, cache.subject)

  if best.choose.median <= 1 + band then
    return finish("stay-native", ("the best policy, %s, is not clearly cheaper (median ratio %.2f, noise band %.2f)"):format(best.subject, best.choose.median, band))
  end
  if best.choose.low <= 1 then
    return finish("abstain", ("%s is cheaper in the median (%.2f) but not in every round (lowest %.2f)"):format(best.subject, best.choose.median, best.choose.low))
  end
  local held_out = stats(ratios(by, input.native, best.subject, "validate"))
  result.validate = held_out
  if held_out.n == 0 then return finish("abstain", "no held-out measurements") end
  if held_out.median <= 1 + band then
    return finish("abstain", ("%s was chosen at %.2f but the held-out work gives %.2f"):format(best.subject, best.choose.median, held_out.median))
  end
  -- What the win is worth to the whole program: the per-operation saving
  -- over every operation of the recorded run, against the CPU the program
  -- spent. A faster allocator that saves nothing noticeable is not worth
  -- a change of allocator and the memory it holds.
  local share = ""
  if input.ops and input.program_cpu_ns then
    local function ns_per_op(subject)
      local xs = {}
      for _, c in pairs(by[subject].choose) do
        if c.ops > 0 then xs[#xs + 1] = c.cpu / c.ops end
      end
      return median(xs)
    end
    local saved = (ns_per_op(input.native) - ns_per_op(best.subject)) * input.ops
    local fraction = saved / input.program_cpu_ns
    result.saving = { ns = saved, program_ns = input.program_cpu_ns, fraction = fraction }
    local min_saving = input.min_saving or 0.01
    if fraction < min_saving then
      return finish("stay-native", ("%s is %.2f times cheaper per operation but would save an estimated %.1f%% of the program's CPU (%.0f of %.0f ms), below the %.0f%% that would justify a change"):format(
        best.subject, best.choose.median, 100 * fraction, saved / 1e6, input.program_cpu_ns / 1e6, 100 * min_saving))
    end
    share = ("; an estimated %.1f%% of the program's CPU"):format(100 * fraction)
  end
  if best == cache and veto then return finish("abstain", veto) end
  if best.standard then
    return finish("recommend", ("%s: switch the program to this standard allocator; %.2f times cheaper per operation when chosen, %.2f on held-out work%s"):format(best.subject, best.choose.median, held_out.median, share))
  end
  return finish("recommend", ("%s: %.2f times cheaper per operation when chosen, %.2f on held-out work%s"):format(best.subject, best.choose.median, held_out.median, share))
end

-- Tests on fixed measurements; run by advisor/test.lua.
M.tests = {}
local function rows_for(spec)
  -- spec[subject] = { choose = {ns per op by round}, validate = {...} }
  local rows = {}
  for subject, parts in pairs(spec) do
    for part, values in pairs(parts) do
      for round, ns in ipairs(values) do
        rows[#rows + 1] = { subject = subject, part = part, round = round, ops = 1000, cpu_ns = ns * 1000 }
      end
    end
  end
  return rows
end
local base = { allocs = 50000, events = 100000, peak_live_bytes = 1 << 20, threads = 1, flags = 0 }
local function check(cond, msg) if not cond then error(msg, 2) end end

M.tests["a standard allocator that beats every policy is recommended as one"] = function()
  local r = M.decide({ summary = base, native = "c", standard = { smp = true, c = true }, rows = rows_for({
    c = { choose = { 100, 100, 100 }, validate = { 100, 100, 100 } },
    smp = { choose = { 50, 52, 51 }, validate = { 50, 50, 50 } },
    pow64 = { choose = { 75, 74, 76 }, validate = { 75, 75, 75 } },
  }) })
  check(r.outcome == "recommend", "outcome " .. r.outcome)
  check(r.policy == "smp", "chose " .. tostring(r.policy))
  check(r.standard == true, "not marked as a standard allocator")
  check(r.reasons[1]:find("switch", 1, true), "reason does not say to switch: " .. r.reasons[1])
  for _, c in ipairs(r.candidates) do
    check((c.subject == "smp") == (c.standard == true), c.subject .. " marked wrongly")
  end
end

M.tests["a win too small to matter to the whole program stays native"] = function()
  -- 50 ns saved on each of 1000 operations is 50 us; the program spent
  -- 10 ms of CPU, so the saving is 0.5%.
  local r = M.decide({ summary = base, native = "system", ops = 1000, program_cpu_ns = 10e6, rows = rows_for({
    system = { choose = { 100, 102, 98 }, validate = { 100, 101, 99 } },
    quarter64 = { choose = { 50, 52, 49 }, validate = { 51, 50, 52 } },
  }) })
  check(r.outcome == "stay-native", "outcome " .. r.outcome)
  check(r.reasons[1]:find("of the program's CPU", 1, true), "reason: " .. r.reasons[1])
  check(math.abs(r.saving.fraction - 0.005) < 0.0005, "fraction " .. r.saving.fraction)
end

M.tests["a win that matters to the whole program is recommended with its share"] = function()
  local r = M.decide({ summary = base, native = "system", ops = 1000, program_cpu_ns = 0.5e6, rows = rows_for({
    system = { choose = { 100, 102, 98 }, validate = { 100, 101, 99 } },
    quarter64 = { choose = { 50, 52, 49 }, validate = { 51, 50, 52 } },
  }) })
  check(r.outcome == "recommend", "outcome " .. r.outcome)
  check(math.abs(r.saving.fraction - 0.1) < 0.01, "fraction " .. r.saving.fraction)
end

M.tests["a clear and confirmed win is recommended"] = function()
  local r = M.decide({ summary = base, native = "system", rows = rows_for({
    system = { choose = { 100, 102, 98 }, validate = { 100, 101, 99 } },
    quarter64 = { choose = { 50, 52, 49 }, validate = { 51, 50, 52 } },
    pow1 = { choose = { 90, 91, 92 }, validate = { 90, 90, 90 } },
  }) })
  check(r.outcome == "recommend", r.outcome .. ": " .. table.concat(r.reasons, "; "))
  check(r.policy == "quarter64", "picked " .. tostring(r.policy))
end

M.tests["no clear gain stays native"] = function()
  local r = M.decide({ summary = base, native = "smp", rows = rows_for({
    smp = { choose = { 20, 20, 20 }, validate = { 20, 20, 20 } },
    quarter64 = { choose = { 20, 19.5, 20.5 }, validate = { 20, 20, 20 } },
  }) })
  check(r.outcome == "stay-native", r.outcome)
end

M.tests["a win that fails a round abstains"] = function()
  local r = M.decide({ summary = base, native = "system", rows = rows_for({
    system = { choose = { 100, 100, 100 }, validate = { 100, 100, 100 } },
    quarter64 = { choose = { 60, 60, 110 }, validate = { 60, 60, 60 } },
  }) })
  check(r.outcome == "abstain", r.outcome)
end

M.tests["held-out work that disagrees abstains"] = function()
  local r = M.decide({ summary = base, native = "system", rows = rows_for({
    system = { choose = { 100, 100, 100 }, validate = { 100, 100, 100 } },
    quarter64 = { choose = { 50, 50, 50 }, validate = { 100, 99, 101 } },
  }) })
  check(r.outcome == "abstain", r.outcome)
  check(r.policy == "quarter64", "candidate kept for the report")
end

M.tests["too few allocations abstain"] = function()
  local s = {}
  for k, v in pairs(base) do s[k] = v end
  s.allocs = 500
  local r = M.decide({ summary = s, native = "system", rows = {} })
  check(r.outcome == "abstain", r.outcome)
end

M.tests["a log missing most of the run abstains"] = function()
  local s = {}
  for k, v in pairs(base) do s[k] = v end
  s.flags, s.events, s.dropped_events = LOG_FULL, 1000, 5000
  local r = M.decide({ summary = s, native = "system", rows = {} })
  check(r.outcome == "abstain", r.outcome)
end

M.tests["the idle budget excludes a faster policy"] = function()
  local r = M.decide({ summary = base, native = "system", idle_budget = 100000,
    memory = { quarter64 = { peak_idle_bytes = 500000 }, quartercap = { peak_idle_bytes = 50000 } },
    rows = rows_for({
      system = { choose = { 100, 100, 100 }, validate = { 100, 100, 100 } },
      quarter64 = { choose = { 40, 40, 40 }, validate = { 40, 40, 40 } },
      quartercap = { choose = { 60, 60, 60 }, validate = { 60, 60, 60 } },
    }) })
  check(r.outcome == "recommend" and r.policy == "quartercap", tostring(r.policy))
end

M.tests["several recorded threads carry a caveat"] = function()
  local s = {}
  for k, v in pairs(base) do s[k] = v end
  s.threads = 4
  local r = M.decide({ summary = s, native = "system", rows = rows_for({
    system = { choose = { 100, 100, 100 }, validate = { 100, 100, 100 } },
    quarter64 = { choose = { 50, 50, 50 }, validate = { 50, 50, 50 } },
  }) })
  check(#r.caveats == 1, "caveats: " .. #r.caveats)
end

M.tests["too few rounds abstain"] = function()
  local r = M.decide({ summary = base, native = "system", rows = rows_for({
    system = { choose = { 100, 100 }, validate = { 100, 100 } },
    quarter64 = { choose = { 50, 50 }, validate = { 50, 50 } },
  }) })
  check(r.outcome == "abstain", r.outcome)
end

return M
