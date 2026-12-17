-- Usage: luajit bench/worker-scaling.lua WORKER_DIR RIPGREP_DIR > summary.md
-- Consume each expected worker exactly once. A missing worker, repeated
-- round or unrecognized subject invalidates the comparison.
local worker, app = assert(arg[1]), assert(arg[2])
local function reader(path, header, keys)
  local f = assert(io.open(path))
  assert(f:read("l") == header, "wrong header in " .. path)
  local _, commas = header:gsub(",", "")
  local rows = {}
  for line in f:lines() do
    local fields = {}
    for field in line:gmatch("[^,]+") do fields[#fields+1] = field end
    assert(#fields == commas+1 and table.concat(fields, ",") == line, "malformed row in " .. path)
    local key = table.concat(fields, ",", 1, keys)
    assert(not rows[key], "duplicate " .. key)
    local nums = {}
    for i = keys+1, #fields do
      local x = assert(tonumber(fields[i]), line)
      assert(x >= 0 and x < math.huge, line)
      nums[#nums+1] = x
    end
    rows[key] = nums
  end
  f:close()
  return function(...)
    if select("#", ...) == 0 then assert(not next(rows), "unexpected row in " .. path); return end
    local key = table.concat({...}, ",")
    local row = assert(rows[key], "missing " .. key)
    rows[key] = nil
    return unpack(row)
  end
end

local function median(t)
  assert(#t == 6)
  table.sort(t)
  return (t[3] + t[4]) / 2
end
local function range(t)
  local m = median(t)
  return ("%.2f [%.2f, %.2f]"):format(m, t[1], t[6])
end
local function row(fmt, ...) print(("| " .. fmt .. " |"):format(...)) end
local levels = {1, 2, 4, 8, 12}
local fixture = reader(worker .. "/fixtures.csv",
  "group,process,language,trace,subject,round,workers,worker,ops,cpu_ns,hits,misses", 8)
local handoff = reader(worker .. "/handoff.csv",
  "round,allocator,mode,workers,bytes,worker,allocs,frees,remote,batch_ns,total_ns,hits,misses,idle_bytes", 6)
local search = reader(app .. "/samples.csv",
  "input,workers,pair,allocator,user_s,system_s,max_rss_kib", 4)
local seeds = {211, 307, 619}
local counts = {}

print([=[# Worker scaling

Each row summarizes six rounds. CPU is summed over workers and divided
by completed allocations, each paired with a release. Ratios are native
CPU divided by candidate CPU within each round. A ratio above 1 favors
the candidate. Brackets give the minimum and maximum.

## Same-worker fixtures

Median CPU nanoseconds per step. P12 means twelve separate processes.
Rust global runs the same quarter64 policy through ThreadCached.
Zig libc is an additional standard allocator.

| Trace | Language | Workers | Native | quarter64 | powcap | Rust global or Zig libc | Native / quarter64 |
|---|---|---:|---:|---:|---:|---:|---:|]=])
for _,trace in ipairs({"phase", "uniform"}) do
  for _,lang in ipairs({"rust", "zig"}) do
    local native = lang == "rust" and "system" or "smp"
    local extra = lang == "rust" and "threadcached" or "c"
    for _,level in ipairs({1, 2, 4, 8, 12, "P12"}) do
      local proc, n = level == "P12", tonumber(level) or 12
      local samples, ratios = {{}, {}, {}, {}}, {}
      for r=0,5 do
        local name = trace .. "-" .. seeds[1 + r%3]
        for j,subject in ipairs({native, "quarter64", "powcap", extra}) do
          local sum = 0
          for w=0,n-1 do
            local ops, ns, hits, misses, excess = fixture(proc and "processes" or "threads",
              proc and w or 0, lang, name, subject, r, proc and 1 or n, proc and 0 or w)
            assert(not excess and ops == 24*16384 and ns > 0)
            if subject == native or subject == "c" then
              assert(hits + misses == 0)
            else
              assert(hits + misses == ops)
              -- Same fixture and policy must give the same counters across
              -- workers, processes, interfaces, languages and repetitions.
              local key = name .. (subject == "threadcached" and "quarter64" or subject)
              counts[key] = counts[key] or hits
              assert(counts[key] == hits, "hit mismatch " .. key)
            end
            sum = sum + ns / ops
          end
          samples[j][r+1] = sum/n
        end
        ratios[r+1] = samples[1][r+1]/samples[2][r+1]
      end
      row("%s | %s | %s | %.1f | %.1f | %.1f | %.1f | %s", trace, lang, level,
        median(samples[1]), median(samples[2]), median(samples[3]), median(samples[4]), range(ratios))
    end
  end
end
fixture()

print()
print([=[
## Rust ownership transfers

Batch CPU includes box initialization, marker checks and release. Total
CPU also includes locks and barriers. Both are in ns per completed box.
Idle capacity is summed across workers before trimming.

| Bytes | Pattern | Workers | System batch | powcap batch | Batch ratio | System total | powcap total | Total ratio | Hit % | Idle KiB |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|]=])
for _,bytes in ipairs({128, 2048}) do
  for _,mode in ipairs({"local", "sparse", "ring", "oneway"}) do
    for _,n in ipairs(levels) do
      if n > 1 or mode == "local" then
        local b, t, br, tr = {{}, {}}, {{}, {}}, {}, {}
        local hit_rate, retained
        for r=0,5 do
          for j,subject in ipairs({"system", "powcap"}) do
            local sum, total, hits, idle = 0, 0, 0, 0
            for w=0,n-1 do
              local a, f, remote, ns, all, h, m, left, excess = handoff(r, subject, mode, n, bytes, w)
              local one = mode == "oneway"
              local expected = 64*256
              assert(not excess and ns > 0 and all >= ns)
              assert(a == (one and (w%2==0 and 2*expected or 0) or expected))
              assert(f == (one and (w%2==1 and 2*expected or 0) or expected))
              assert(remote == (mode=="local" and 0 or mode=="sparse" and f/16 or f))
              local cap = j==2 and math.min(64, 32768/bytes) or 0
              assert(left == (f==0 and 0 or cap*bytes),
                ("unexpected idle bytes %d for %s %s, %d B, round %d, worker %d/%d"):format(
                  left, subject, mode, bytes, r, w, n))
              assert(h == (one and 0 or cap*256) and h+m == (j==2 and a or 0))
              sum, total, hits, idle = sum+ns, total+all, hits+h, idle+left
            end
            local ops = 64*256*n
            b[j][r+1], t[j][r+1] = sum/ops, total/ops
            if j==2 then hit_rate, retained = hits*100/ops, idle/1024 end
          end
          br[r+1], tr[r+1] = b[1][r+1]/b[2][r+1], t[1][r+1]/t[2][r+1]
        end
        row("%d | %s | %d | %.1f | %.1f | %s | %.1f | %.1f | %s | %.0f | %.0f",
          bytes, mode, n, median(b[1]), median(b[2]), range(br), median(t[1]), median(t[2]), range(tr), hit_rate, retained)
      end
    end
  end
end
handoff()

print()
print([=[
## Ripgrep

Median CPU seconds per search. Changes are median paired percentages
relative to System. Positive means powcap cost more. Wins count pairs
where powcap used strictly less CPU.

| Input | Threads | System | powcap | CPU change % | CPU wins | Peak RSS change % |
|---|---:|---:|---:|---:|---:|---:|]=])
for _,name in ipairs({"zig", "nixpkgs"}) do
  for _,n in ipairs(levels) do
    local cpu, delta, rss, wins = {{}, {}}, {}, {}, 0
    for r=1,6 do
      local base
      for j,subject in ipairs({"system", "powcap"}) do
        local user, sys, peak, excess = search(name, n, r, subject)
        assert(not excess and user+sys > 0 and peak > 0)
        -- GNU time prints hundredths. Keep equal totals tied.
        cpu[j][r] = math.floor(100*(user+sys)+0.5)/100
        if j==1 then base=peak else rss[r]=100*(peak/base-1) end
      end
      delta[r] = 100*(cpu[2][r]/cpu[1][r]-1)
      if delta[r] < 0 then wins=wins+1 end
    end
    row("%s | %d | %.3f | %.3f | %s | %d/6 | %+.1f",
      name, n, median(cpu[1]), median(cpu[2]), range(delta), wins, median(rss))
  end
end
search()
