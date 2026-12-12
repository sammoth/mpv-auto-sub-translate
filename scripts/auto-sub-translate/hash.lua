-- Portable FNV-1a hashing (two independent 32-bit lanes -> 64-bit hex), and a
-- media file identity key based on size + head + tail. Pure module (no mp.*).
local M = {}

local bxor = (bit and bit.bxor) or (bit32 and bit32.bxor)
if not bxor then
    bxor = function(a, b)
        local r, p = 0, 1
        while a > 0 or b > 0 do
            local x, y = a % 2, b % 2
            if x ~= y then r = r + p end
            a, b, p = (a - x) / 2, (b - y) / 2, p * 2
        end
        return r
    end
end

local MOD = 4294967296
-- h * 16777619 mod 2^32 without exceeding 2^53: 16777619 = 2^24 + 403
local function mul_prime(h)
    return ((h % 256) * 16777216 + h * 403) % MOD
end

local function feed(h, s)
    local n = #s
    local i = 1
    while i <= n do
        local j = math.min(i + 4095, n)
        local bytes = { s:byte(i, j) }
        for k = 1, #bytes do
            h = mul_prime(bxor(h, bytes[k]) % MOD)
        end
        i = j + 1
    end
    return h
end

--- 64-bit hex digest (16 chars) of a string.
function M.fnv64(s)
    local a = feed(2166136261, s)
    local b = feed(feed(0x01000193, "\0lane-b\0"), s)
    return string.format("%08x%08x", a, b)
end

M.CHUNK = 65536

--- Identity key for a local file: survives renames/moves; reads only 128 KiB.
-- Returns key, size  or  nil, err
function M.file_key(path)
    local f, err = io.open(path, "rb")
    if not f then return nil, err end
    local size = f:seek("end")
    f:seek("set", 0)
    local head = f:read(M.CHUNK) or ""
    local tail = ""
    if size > M.CHUNK then
        f:seek("set", math.max(M.CHUNK, size - M.CHUNK))
        tail = f:read(M.CHUNK) or ""
    end
    f:close()
    return string.format("f%x-%s", size, M.fnv64(head .. "\0" .. tail)), size
end

function M.string_key(prefix, s)
    return prefix .. "-" .. M.fnv64(s)
end

return M
