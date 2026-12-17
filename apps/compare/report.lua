-- Usage: luajit apps/compare/report.lua samples.csv [--all|--long-http|--redb|--redb-ranges] [--no-thp]
-- Keep the two input shapes separate. A low CPU median on a single
-- shape cannot qualify an allocator, nor can mixing policies by input.
local mode = arg[2] or "--all"
local suites = {
  ["--all"] = {"Whole-program allocator comparison", {"jql","xan","http","arena","dust"}},
  ["--long-http"] = {"Static Web Server with 80,000 requests per process", {"http"}},
  ["--redb"] = {"In-memory redb with eight concurrent readers", {"accounts"}},
  ["--redb-ranges"] = {"In-memory redb with 16- and 64-row scans", {"scans"}},
}
local thp = arg[3] or "--default"
assert(not arg[4] and suites[mode] and (thp == "--no-thp" or thp == "--default"))
local title, apps = unpack(suites[mode])
local variants = {"shipped","system","mimalloc","jemalloc","quarter64","powcap"}
if thp == "--no-thp" then variants[3] = "mimalloc-no-thp" end
local order = {0,1,5,2,4,3}

local function load_samples(file)
  local f = assert(io.open(file))
  assert(f:read("l") == "application,input,round,position,allocator,user_us,system_us,rss_kib,sha256")
  local out = {}
  for _, app in ipairs(apps) do
    out[app] = {}
    for n = 1,2 do
      local samples, digest = {}, nil
      out[app][n] = samples
      for r = 0,5 do
        for k = 0,5 do
          local variant = variants[1 + (r+order[k+1])%6]
          local prefix = table.concat({app,n,r,k,variant,""}, ",")
          local line = assert(f:read("l"), "missing " .. prefix)
          assert(line:sub(1,#prefix) == prefix, "expected " .. prefix)
          local u,s,m,h = line:sub(#prefix+1):match("^(%d+),(%d+),(%d+),([0-9a-f]+)$")
          assert(h and #h == 64 and (not digest or h == digest), "invalid output " .. prefix)
          digest = h
          local cpu, rss = tonumber(u)+tonumber(s), tonumber(m)
          assert(cpu > 0 and cpu < math.huge and rss > 0 and rss < math.huge, "invalid counters " .. prefix)
          samples[variant] = samples[variant] or {}
          samples[variant][r+1] = {cpu=cpu, rss=rss}
        end
      end
    end
  end
  assert(not f:read("l"), "extra samples")
  f:close()
  return out
end

local function median(xs)
  assert(#xs==6)
  table.sort(xs)
  return (xs[3]+xs[4])/2
end

local function paired(rows, control)
  local cpu, rss, wins = {}, {}, 0
  for i,r in ipairs(rows) do
    cpu[i] = 100*(r.cpu/control[i].cpu - 1)
    rss[i] = 100*(r.rss/control[i].rss - 1)
    if r.cpu < control[i].cpu then wins = wins+1 end
  end
  local diff, memory = median(cpu), median(rss)
  return ("%+.1f [%+.1f, %+.1f] | %d/6 | %+.1f"):format(diff,cpu[1],cpu[6],wins,memory),
    wins == 6 and diff <= -5
end

local function report(matrix)
  print("# " .. title .. "\n")
  if thp == "--no-thp" then
    print("Only the mimalloc control runs with `MIMALLOC_ALLOW_THP=0`.\n")
  end
  print([=[Median process CPU in milliseconds and median peak RSS in MiB over six
rounds. Lower is better. Each row includes startup and shutdown.

| Application | Input | Allocator | CPU ms | Peak MiB |
|---|---:|---|---:|---:|]=])
  for _,app in ipairs(apps) do
    for n,samples in ipairs(matrix[app]) do
      for _,v in ipairs(variants) do
        local cpu,rss = {},{}
        for i,x in ipairs(samples[v]) do cpu[i],rss[i] = x.cpu/1000,x.rss/1024 end
        print(("| %s | %d | %s | %.2f | %.2f |"):format(app,n,v,median(cpu),median(rss)))
      end
    end
  end
  print()
  print([=[## Paired changes

Median percent change from the control. Negative values favor the
candidate. Brackets show the range. Each win means strictly less CPU
in that round. A policy qualifies on CPU if it saves at least 5% in
the median and wins every pair against every control on both inputs.

| Application | Input | Candidate | Control | CPU change % | Wins | Peak RSS change % |
|---|---:|---|---|---:|---:|---:|]=])
  local passed = {}
  for _,app in ipairs(apps) do
    for i=5,6 do
      local eligible = true
      for n,samples in ipairs(matrix[app]) do
        for j=1,4 do
          local candidate, base = variants[i], variants[j]
          local cell, win = paired(samples[candidate], samples[base])
          print(("| %s | %d | %s | %s | %s |"):format(app,n,candidate,base,cell))
          eligible = eligible and win
        end
      end
      if eligible then passed[#passed+1] = app .. " with " .. variants[i] end
    end
  end
  print()
  if #passed == 0 then
    print("No candidate met the CPU criterion.")
  else
    print("The following met the CPU criterion.")
    print()
    for _,v in ipairs(passed) do print("- " .. v) end
  end
end

report(load_samples(assert(arg[1])))
