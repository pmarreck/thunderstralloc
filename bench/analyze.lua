-- Summarize bench/measure output as Markdown.
--
-- Usage: luajit bench/analyze.lua RESULTS_DIR > summary.md
--
-- For each language, trace kind and worker count, every subject is compared
-- with that language's native control (Zig smp, Rust system) on the same
-- seed and round. A ratio above 1 means less CPU per operation than the
-- control. The median of the nine paired ratios is shown with the second
-- and eighth ordered ratios as a spread. These are descriptive, not
-- confidence intervals.

local dir = assert(arg[1], "usage: luajit bench/analyze.lua RESULTS_DIR")

local function rows(path)
  local f = assert(io.open(path))
  local header = {}
  for name in f:read("l"):gmatch("[^,]+") do header[#header + 1] = name end
  local out = {}
  for line in f:lines() do
    local r, i = {}, 0
    for v in line:gmatch("[^,]+") do
      i = i + 1
      r[header[i]] = tonumber(v) or v
    end
    assert(i == #header, path .. ": malformed row: " .. line)
    out[#out + 1] = r
  end
  f:close()
  return out
end

local function median_spread(xs)
  table.sort(xs)
  local n = #xs
  local m = n % 2 == 1 and xs[(n + 1) / 2] or (xs[n / 2] + xs[n / 2 + 1]) / 2
  return m, xs[math.min(2, n)], xs[math.max(n - 1, 1)]
end

local function kind(trace) return (trace:gsub("%-%d+$", "")) end
local function seed(trace) return trace:match("%-(%d+)$") end

local control = { zig = "smp", rust = "system" }

-- Cost per operation for one run: summed CPU over summed operations.
local function costs(data, key_extra)
  local acc = {}
  for _, r in ipairs(data) do
    local k = table.concat({ r.language, r.trace, r.subject, r.round, r.workers, key_extra and r[key_extra] or "" }, "|")
    local a = acc[k] or { r = r, cpu = 0, ops = 0 }
    a.cpu, a.ops = a.cpu + r.cpu_ns, a.ops + r.ops
    acc[k] = a
  end
  local out = {}
  for _, a in pairs(acc) do
    local r = a.r
    local k = table.concat({ r.language, kind(r.trace), r.workers }, "|")
    out[k] = out[k] or {}
    local pair = seed(r.trace) .. "|" .. r.round
    out[k][r.subject] = out[k][r.subject] or {}
    out[k][r.subject][pair] = (out[k][r.subject][pair] or 0) + a.cpu / a.ops
  end
  return out
end

local cpu = costs(rows(dir .. "/cpu.csv"))
local subjects = {}
local order = { "native", "last_block", "pow1", "pow64", "powcap", "quarter64", "quartercap", "fib64", "hybrid" }
local extra = { zig = { "c" }, rust = { "threadcached" } }

local host = {}
for line in io.lines(dir .. "/host.txt") do host[#host + 1] = "    " .. line end
print("# Policy measurements\n")
print("Host and method:\n")
print(table.concat(host, "\n") .. "\n")
print("Each cell is the median ratio of the native control's CPU per operation to the subject's, over nine paired runs (three seeds, three rounds), with the second and eighth ordered ratios. Above 1 is cheaper than the control. Twelve-worker runs sum CPU over all workers. Descriptive only.\n")

local kinds = {}
for k in pairs(cpu) do
  local lang, kd, w = k:match("([^|]+)|([^|]+)|([^|]+)")
  kinds[#kinds + 1] = { lang = lang, kind = kd, workers = tonumber(w), key = k }
end
table.sort(kinds, function(a, b)
  if a.lang ~= b.lang then return a.lang > b.lang end
  if a.workers ~= b.workers then return a.workers < b.workers end
  return a.kind < b.kind
end)

local current
for _, k in ipairs(kinds) do
  local section = k.lang .. "|" .. k.workers
  local cols = {}
  for _, s in ipairs(extra[k.lang]) do cols[#cols + 1] = s end
  for _, s in ipairs(order) do cols[#cols + 1] = s end
  if section ~= current then
    current = section
    print(("\n## %s, %d worker%s\n"):format(k.lang == "zig" and "Zig" or "Rust", k.workers, k.workers == 1 and "" or "s"))
    print("| Trace | ns/op control | " .. table.concat(cols, " | ") .. " |")
    print("|---|---:|" .. string.rep("---:|", #cols))
  end
  local by = cpu[k.key]
  local base = by[control[k.lang]]
  local base_costs = {}
  for _, c in pairs(base) do base_costs[#base_costs + 1] = c end
  local base_median = median_spread(base_costs)
  local cells = {}
  for _, s in ipairs(cols) do
    local ratios = {}
    for pair, c in pairs(by[s] or {}) do
      if base[pair] then ratios[#ratios + 1] = base[pair] / c end
    end
    if #ratios == 0 then
      cells[#cells + 1] = "–"
    else
      local m, lo, hi = median_spread(ratios)
      cells[#cells + 1] = ("%.2f (%.2f–%.2f)"):format(m, lo, hi)
    end
    subjects[s] = true
  end
  print(("| %s | %.1f | %s |"):format(k.kind, base_median, table.concat(cells, " | ")))
end

-- Memory: deterministic, so Zig and Rust must agree exactly.
local mem = rows(dir .. "/memory.csv")
local seen, mismatches = {}, 0
for _, r in ipairs(mem) do
  local k = r.trace .. "|" .. r.subject
  local v = table.concat({ r.misses, r.peak_idle_bytes, r.idle_bytes, r.peak_held_bytes, r.residual_bytes }, ",")
  if seen[k] and seen[k] ~= v then
    mismatches = mismatches + 1
    io.stderr:write("memory mismatch ", k, ": ", seen[k], " vs ", v, "\n")
  end
  seen[k] = v
  assert(r.residual_bytes == 0, "residual capacity after teardown: " .. k)
end
print("\n## Memory, one worker, one pass\n")
print(("Zig and Rust rows %s. Every subject left zero residual bytes after teardown.\n"):format(
  mismatches == 0 and "agree exactly" or ("differ in " .. mismatches .. " cases")))
print("Peak held is capacity obtained from the backing allocator, live plus idle, in KiB. Idle is capacity cached after the final release. Medians over the three seeds.\n")
print("| Trace | requested peak | " .. table.concat(order, " | ") .. " |")
print("|---|---:|" .. string.rep("---:|", #order))
local mk = {}
for _, r in ipairs(mem) do
  if r.language == "zig" then
    local k = kind(r.trace)
    mk[k] = mk[k] or { req = {}, s = {} }
    table.insert(mk[k].req, r.requested_peak_bytes)
    mk[k].s[r.subject] = mk[k].s[r.subject] or { held = {}, idle = {} }
    table.insert(mk[k].s[r.subject].held, r.peak_held_bytes)
    table.insert(mk[k].s[r.subject].idle, r.idle_bytes)
  end
end
local mkinds = {}
for k in pairs(mk) do mkinds[#mkinds + 1] = k end
table.sort(mkinds)
for _, k in ipairs(mkinds) do
  local cells = {}
  for _, s in ipairs(order) do
    local e = mk[k].s[s]
    local held = median_spread(e.held)
    local idle = median_spread(e.idle)
    cells[#cells + 1] = ("%.0f / %.0f"):format(held / 1024, idle / 1024)
  end
  print(("| %s | %.0f | %s |"):format(k, median_spread(mk[k].req) / 1024, table.concat(cells, " | ")))
end

-- Threads versus processes on the control traces.
local proc_ok, proc = pcall(rows, dir .. "/process.csv")
if proc_ok and #proc > 0 then
  local pc = costs(proc, "process")
  print("\n## Twelve threads versus twelve processes\n")
  print("Median CPU nanoseconds per operation over three seeds and three rounds; processes run one worker each, started together.\n")
  print("| Language | Trace | Subject | 1 worker | 12 threads | 12 processes |")
  print("|---|---|---|---:|---:|---:|")
  for _, lang in ipairs({ "zig", "rust" }) do
    for _, kd in ipairs({ "phase", "uniform" }) do
      for _, s in ipairs({ control[lang], "quarter64" }) do
        local function med(t)
          local xs = {}
          for _, c in pairs(t or {}) do xs[#xs + 1] = c end
          if #xs == 0 then return 0 / 0 end
          return (median_spread(xs))
        end
        local one = med((cpu[lang .. "|" .. kd .. "|1"] or {})[s])
        local twelve = med((cpu[lang .. "|" .. kd .. "|12"] or {})[s])
        -- Process rows were summed per (process, run); average per process.
        local per = (pc[lang .. "|" .. kd .. "|1"] or {})[s] or {}
        local xs = {}
        for pair, c in pairs(per) do xs[#xs + 1] = c / 12 end
        local procs = #xs > 0 and (median_spread(xs)) or 0 / 0
        print(("| %s | %s | %s | %.1f | %.1f | %.1f |"):format(lang, kd, s, one, twelve, procs))
      end
    end
  end
end

-- Fibonacci buddy: the same cache policy over the default backing and over
-- a buddy region, paired by seed and round; and the buddy alone against the
-- native control.
local pairs_ = { { "buddy", nil }, { "buddy_quarter64", "quarter64" }, { "buddy_fib64", "fib64" } }
local any = false
for _, k in ipairs(kinds) do
  if cpu[k.key]["buddy"] then any = true end
end
if any then
  print("\n## Fibonacci buddy backing\n")
  print("Each cell is the median ratio of the CPU per operation over the default backing to the same subject over a per-worker Fibonacci buddy region (the buddy alone is compared with the native control). Above 1 means the buddy is cheaper.\n")
  print("| Language | Workers | Trace | buddy alone | quarter64 | fib64 |")
  print("|---|---:|---|---:|---:|---:|")
  for _, k in ipairs(kinds) do
    local by = cpu[k.key]
    local cells = {}
    for _, p in ipairs(pairs_) do
      local base = by[p[2] or control[k.lang]]
      local ratios = {}
      for pair, c in pairs(by[p[1]] or {}) do
        if base and base[pair] then ratios[#ratios + 1] = base[pair] / c end
      end
      if #ratios == 0 then
        cells[#cells + 1] = "–"
      else
        local m, lo, hi = median_spread(ratios)
        cells[#cells + 1] = ("%.2f (%.2f–%.2f)"):format(m, lo, hi)
      end
    end
    print(("| %s | %d | %s | %s |"):format(k.lang, k.workers, k.kind, table.concat(cells, " | ")))
  end
  print("\nHeld capacity in KiB (peak / idle), Zig, medians over seeds. Over the default backing, held excludes the backing allocator's own rounding; a buddy region's held capacity includes it.\n")
  print("| Trace | requested peak | buddy | quarter64 | buddy_quarter64 | fib64 | buddy_fib64 |")
  print("|---|---:|---:|---:|---:|---:|---:|")
  for _, kd in ipairs(mkinds) do
    local cells = {}
    for _, s in ipairs({ "buddy", "quarter64", "buddy_quarter64", "fib64", "buddy_fib64" }) do
      local e = mk[kd].s[s]
      if e then
        cells[#cells + 1] = ("%.0f / %.0f"):format(median_spread(e.held) / 1024, median_spread(e.idle) / 1024)
      else
        cells[#cells + 1] = "–"
      end
    end
    print(("| %s | %.0f | %s |"):format(kd, median_spread(mk[kd].req) / 1024, table.concat(cells, " | ")))
  end
end
