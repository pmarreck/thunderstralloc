-- Prepare the advisor's exact pair of inputs, then verify every sample
-- before reporting paired differences in thread CPU nanoseconds per op.
package.path = "advisor/?.lua;" .. package.path
local tsa1 = require("tsa1")

local function program(path)
  local f = assert(io.open(path, "rb"))
  local trace = assert(tsa1.parse(f:read("a")))
  f:close()
  local s = trace.summary
  assert(s.threads == 1 and s.flags == 0 and s.events > 0 and s.dropped_events == 0
    and s.unknown_frees == 0 and s.untracked_allocs == 0, "need a complete single-thread trace")
  local merged, dropped = tsa1.merge(trace)
  assert(dropped.unmatched == 0 and dropped.cycles == 0, "incomplete merge")
  local p = tsa1.program(merged)
  assert(p.n == s.events - s.phases + s.live_blocks and p.tail == s.live_blocks)
  return p
end

if arg[1] == "prepare" then
  local core, alloc = program(arg[2]), program(arg[3])
  local f = assert(io.open(arg[4], "wb"))
  assert(f:write(tsa1.encode(tsa1.concat(core, alloc), core.n)))
  assert(f:close())
  print("core_ops_per_pass,alloc_ops_per_pass")
  print(core.n .. "," .. alloc.n)
  return
end

assert(arg[1] == "summary")
local operations = assert(io.open(arg[2]))
assert(operations:read("l") == "core_ops_per_pass,alloc_ops_per_pass")
local core, alloc = operations:read("l"):match("^(%d+),(%d+)$")
assert(operations:read("l") == nil)
operations:close()
local paths = {"system", "legacy", "direct", "shared", "threadcached"}
local function group()
  local rows = {}
  for _, path in ipairs(paths) do rows[path] = {core = {}, alloc = {}} end
  return rows
end
local data = {quarter64 = group(), quartercap = group()}
local counters = {}
local samples = assert(io.open(arg[3]))
assert(samples:read("l") == "round,path,policy,core_ops,core_cpu_ns,alloc_ops,alloc_cpu_ns,hits,misses,passthrough,released,peak_idle_bytes")
for line in samples:lines() do
  local r, path, policy, co, ct, ao, at, counts = line:match(
    "^([1-5]),(%a+),(%w+),(%d+),(%d+),(%d+),(%d+),(%d+,%d+,%d+,%d+,%d+)$")
  local row = assert(data[policy] and data[policy][path], "unknown path or malformed sample")
  r = tonumber(r)
  assert(not row.core[r], "duplicate sample")
  assert(tonumber(co) == 2 * core and tonumber(ao) == 2 * alloc and tonumber(co) > 0 and tonumber(ao) > 0)
  assert(tonumber(ct) > 0 and tonumber(at) > 0, "missing CPU measurement")
  row.core[r], row.alloc[r] = ct / co, at / ao
  if path == "system" then
    assert(counts == "0,0,0,0,0")
  else
    assert(counts:match("^[1-9]%d*,[1-9]%d*,%d+,%d+,[1-9]%d*$"), "inactive cache")
    counters[policy] = counters[policy] or counts
    assert(counters[policy] == counts, "cache counters differ")
  end
end
samples:close()

local function median(values)
  table.sort(values)
  return values[3]
end
local output = {"policy,input,path,ns_per_op,delta_vs_system,delta_vs_direct,delta_vs_shared"}
for _, policy in ipairs({"quarter64", "quartercap"}) do
  local rows = data[policy]
  for _, input in ipairs({"core", "alloc"}) do
    for _, path in ipairs(paths) do
      local function cost(base)
        local values = {}
        for r = 1, 5 do
          local value = assert(rows[path][input][r], "missing path")
          if base then value = value - assert(rows[base][input][r], "missing path") end
          values[r] = value
        end
        return median(values)
      end
      output[#output + 1] = ("%s,%s,%s,%.3f,%.3f,%.3f,%.3f"):format(
        policy, input, path, cost(), cost("system"), cost("direct"), cost("shared"))
    end
  end
end
print(table.concat(output, "\n"))
