-- Each event replaces a live slot with a new block. Sizes use 16-byte units.
local count = 16384
local function draws(seed, flags)
    local p = assert(io.popen(("random --seed %d -c %d %s"):format(seed,count,flags)))
    local values = {}
    for line in p:lines() do values[#values+1] = assert(tonumber(line)) end
    assert(p:close())
    assert(#values == count)
    return values
end
local function write(name, seed, fn)
    local file = assert(io.open(("traces/%s-%d.bin"):format(name,seed),"wb"))
    for i=1,count do
        local slot, n = fn(i)
        assert(slot>=0 and slot<2048 and n>=1 and n<=1024)
        assert(file:write(string.char(slot%256, math.floor(slot/256), n%256, math.floor(n/256))))
    end
    assert(file:close())
end
for _,seed in ipairs{211,307,619} do
    local sizes = draws(seed,"--log-normal --mean 5.3 --stddev 1.5")
    local uniform = draws(seed+1,"1..256")
    local slot = draws(seed+2,"0..2047")
    local skew = draws(seed+3,"--exponential --rate 0.032")
    local function logsize(i) return math.min(1024,math.max(1,math.ceil(sizes[i]/16))) end
    write("fixed",seed,function() return 0,4 end)
    write("near",seed,function(i) return 0,12+uniform[i]%5 end)
    write("alt",seed,function(i) return 0,i%2==0 and 4 or 256 end)
    write("log1",seed,function(i) return 0,logsize(i) end)
    write("log64",seed,function(i) return (i-1)%64,logsize(i) end)
    write("log2048",seed,function(i) return (i-1)%2048,logsize(i) end)
    write("pins",seed,function(i)
        -- 1536 objects survive the entire hot phase.
        return i<=1536 and (i-1) or 1536+slot[i]%512,logsize(i)
    end)
    write("skew",seed,function(i)
        return i%10==0 and slot[i] or math.min(2047,math.floor(skew[i])),logsize(i)
    end)
    write("uniform",seed,function(i) return slot[i]%512,uniform[i] end)
    write("phase",seed,function(i)
        return slot[i]%256, math.floor((i-1)/1024)%2==0 and 1+uniform[i]%16 or 256+3*uniform[i]
    end)
end
