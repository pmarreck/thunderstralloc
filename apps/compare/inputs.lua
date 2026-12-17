-- Create deterministic inputs and independent expected answers outside
-- the process being measured. The two shapes vary cardinality and width.
local dir, app, n = assert(arg[1]), assert(arg[2]), assert(tonumber(arg[3]))
assert(n == 1 or n == 2)
local function file(name)
  return assert(io.open(dir .. "/" .. name, "wb"))
end

if app == "jql" then
  local input, output = file("orders.json"), file("expected")
  input:write('{"orders":[')
  output:write("[")
  for i=1,(n == 1 and 45000 or 30000) do
    if i > 1 then input:write(","); output:write(",") end
    local name = ('"part-%08d"'):format(i*314159%1000000)
    local item = ('{"name":%s,"region":%d}'):format(name, i%27)
    local customer = n == 1 and '"retail"' or
      ('{"district":%d,"tags":["new","shop-%d"],"active":true}'):format(i%31,i%57)
    input:write(('{"id":%d,"customer":%s,"product":%s,"units":%d}'):format(i,customer,item,i%18+1))
    output:write(n == 1 and name or item)
  end
  input:write("]}\n")
  output:write("]\n")
  assert(input:close())
  assert(output:close())
elseif app == "xan" then
  local accounts, sales, output = file("accounts.csv"), file("sales.csv"), file("expected")
  accounts:write("id,region,tier\n")
  sales:write("account,price\n")
  output:write("id,region,tier,account,price\n")
  local count = n == 1 and 60000 or 300000
  local function key(id)
    if n == 1 then return tostring(id) end
    return ("store-%03d-member-%08d"):format(id%173, id)
  end
  local function row(id) return ("%s,%d,%d"):format(key(id),id%43,id%7) end
  for i=1,count do accounts:write(row(i),"\n") end
  for i=1,650000 do
    local id = (i*104729) % (count + 1) + 1
    local sale = ("%s,%d\n"):format(key(id),i%12700)
    sales:write(sale)
    if id <= count then output:write(row(id), ",", sale) end
  end
  assert(accounts:close())
  assert(sales:close())
  assert(output:close())
elseif app == "accounts" then
  -- Sum the requested rows directly, without a database or transactions.
  local output = file("expected")
  local width = n == 1 and 1 or 32
  if arg[5] == "--redb-ranges" then width = n == 1 and 16 or 64 end
  for worker=0,7 do
    local sum = 0
    for index=worker,131071,8 do
      local start = index * 104729 % (100001-width)
      for key=start,start+width-1 do sum = sum + (key*79+11)%1000003 end
    end
    output:write(("%d %d\n"):format(16384*width,sum))
  end
  assert(output:close())
elseif app == "http" then
  local payload, output = file("payload"), file("expected")
  local bytes = n == 1 and 256 or 16384
  payload:write(("0123456789abcdef"):rep(bytes/16))
  local requests = assert(tonumber(arg[4] or "1000"))
  output:write(("%d responses of %d bytes\n"):format(8*requests,bytes))
  assert(payload:close())
  assert(output:close())
else
  error("unknown input " .. app)
end
