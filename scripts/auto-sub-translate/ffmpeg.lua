-- Audio extraction with ffmpeg, reporting progress through -progress files.
local tools = require "tools"

local M = {}

M.MAX_UPLOAD_BYTES = 24 * 1000 * 1000 -- stay under OpenRouter's 25 MB multipart limit
M.OVERLAP = 3                         -- seconds of overlap between chunks

--- Chunk plan for a duration (seconds) and Opus bitrate (kbps).
-- Returns array of { index, start, length, keep_from, keep_to }.
function M.plan_chunks(duration, bitrate)
    local max_len = math.floor(M.MAX_UPLOAD_BYTES * 8 / (bitrate * 1000) * 0.97) -- container overhead margin
    if not duration or duration <= 0 or duration <= max_len then
        return { { index = 1, start = 0, length = nil, keep_from = -math.huge, keep_to = nil } }
    end
    local n = math.ceil(duration / (max_len - 2 * M.OVERLAP))
    local L = duration / n
    local chunks = {}
    for i = 1, n do
        local a, b = (i - 1) * L, i * L
        local s = math.max(0, a - M.OVERLAP)
        local e = math.min(duration, b + M.OVERLAP)
        chunks[i] = { index = i, start = s, length = e - s,
            keep_from = i == 1 and -math.huge or a, keep_to = i < n and b or nil }
    end
    return chunks
end

local function fmt(t) return string.format("%.3f", t) end

--- Extract one chunk. p: { input, map, start, length, bitrate, out, progress_file, ffmpeg }
-- cb(err)
function M.extract(job, p, cb)
    local args = { tools.find(p.ffmpeg or "ffmpeg"), "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
        "-progress", p.progress_file, "-nostats" }
    if p.start and p.start > 0 then
        args[#args + 1] = "-ss"; args[#args + 1] = fmt(p.start)
    end
    args[#args + 1] = "-i"; args[#args + 1] = p.input
    if p.length then
        args[#args + 1] = "-t"; args[#args + 1] = fmt(p.length)
    end
    for _, a in ipairs({ "-map", p.map, "-vn", "-sn", "-dn", "-ac", "1", "-ar", "16000",
        "-c:a", "libopus", "-b:a", tostring(p.bitrate) .. "k", "-f", "ogg", p.out }) do
        args[#args + 1] = a
    end
    job:subprocess(args, {}, function(res)
        if res.error or res.status ~= 0 then
            local err = (res.stderr and res.stderr ~= "" and res.stderr) or res.error or ("exit " .. tostring(res.status))
            if res.status == nil and (res.error or ""):match("init") then
                err = "could not run ffmpeg (" .. args[1] .. "); set ffmpeg_path"
            end
            return cb((err:gsub("%s+$", "")))
        end
        cb(nil)
    end)
end

--- Seconds of output written so far, from an ffmpeg -progress file.
function M.read_progress(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    f:seek("set", math.max(0, size - 1024))
    local s = f:read("*a") or ""
    f:close()
    local last
    for us in s:gmatch("out_time_us=(%d+)") do last = tonumber(us) end
    return last and last / 1e6 or nil
end

return M
