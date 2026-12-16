-- A thread binds to one ThreadCached pool for its lifetime. Invoke a
-- fresh benchmark for every policy and control, outside the CPU clocks.
local M = {}

local function quote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function invoke(bench, args)
  -- LuaJIT's popen close does not report the command's status.
  local command = quote(bench) .. " program-threadcached " .. args
  local h = assert(io.popen(command .. '; echo "exit=$?"'))
  local lines = {}
  for line in h:lines() do lines[#lines + 1] = line end
  h:close()
  assert(table.remove(lines) == "exit=0", "ThreadCached benchmark failed for " .. args:match("^%S+"))
  return lines
end

function M.sample(line, subject, choose_ops, validate_ops)
  local name, n, cpu, v, held_cpu, hits, misses, pass, idle = line:match(
    "^threadcached%-v1,([%w_]+),(%d+),(%d+),(%d+),(%d+),(%d+),(%d+),(%d+),(%d+)$")
  assert(name == subject, "wrong or missing ThreadCached subject")
  assert(tonumber(n) == choose_ops and tonumber(v) == validate_ops, "wrong replay operation counts")
  assert(tonumber(cpu) > 0 and tonumber(held_cpu) > 0, "missing thread CPU time")
  local requests = tonumber(hits) + tonumber(misses) + tonumber(pass)
  if subject == "system" or subject == "recording" then
    assert(requests == 0 and tonumber(idle) == 0, "cache active on a control")
  else
    assert(requests > 0, "inactive ThreadCached policy")
  end
  return tonumber(cpu), tonumber(held_cpu), tonumber(idle), table.concat({hits, misses, pass, idle}, ",")
end

function M.replay(bench, program, opts, split, total, rows, memory, recording)
  local names = invoke(bench, "list")
  local seen, counters = {}, {}
  for _, name in ipairs(names) do
    assert(name:match("^[%w_]+$") and not seen[name], "invalid ThreadCached subject list")
    seen[name] = true
  end
  assert(seen.system and seen.recording and #names > 2, "missing control or policies")
  local n, v = split * opts.passes, (total - split) * opts.passes
  for round = 0, opts.rounds - 1 do
    for i = 1, #names do
      local name = names[(i - 1 + round) % #names + 1]
      local lines = invoke(bench, ("%s %d %s"):format(name, opts.passes, quote(program)))
      assert(#lines == 1, "expected one sample for " .. name)
      local cpu, held_cpu, idle, counts = M.sample(lines[1], name, n, v)
      assert(not counters[name] or counts == counters[name], "inconsistent cache counters for " .. name)
      counters[name] = counts
      if name ~= "system" and name ~= "recording" then
        memory[name] = { peak_idle_bytes = idle }
      end
      local target = name == "recording" and recording or rows
      target[#target + 1] = { subject = name, round = round, part = "choose", ops = n, cpu_ns = cpu }
      target[#target + 1] = { subject = name, round = round, part = "validate", ops = v, cpu_ns = held_cpu }
    end
  end
end

return M
