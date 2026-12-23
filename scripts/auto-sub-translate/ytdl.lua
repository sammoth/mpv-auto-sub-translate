-- Sources that mpv plays through yt-dlp (YouTube etc.). mpv's ytdl_hook keeps
-- yt-dlp's JSON in user-data; we use it to identify the video and the selected
-- audio format, then let yt-dlp download that format.
-- The pure helpers at the top need no mp.* and are unit-tested.
local M = {}

--- Format id from an ytdl_hook track title, e.g. "251 - audio only (medium)" -> "251".
function M.format_id_from_title(title)
    return type(title) == "string" and title:match("^(%S+) %- ") or nil
end

local function has_audio(f) return f.acodec ~= nil and f.acodec ~= "none" end
local function audio_only(f) return has_audio(f) and (f.vcodec == nil or f.vcodec == "none") end

--- The yt-dlp format matching the selected audio track (or the best guess).
-- Returns the format table or nil (caller then lets yt-dlp choose "ba/b").
function M.pick_format(info, track_title)
    if type(info) ~= "table" then return nil end
    local fid = M.format_id_from_title(track_title)
    if fid then
        for _, f in ipairs(info.formats or {}) do
            if f.format_id == fid then return f end
        end
        for _, f in ipairs(info.requested_formats or {}) do
            if f.format_id == fid then return f end
        end
    end
    for _, f in ipairs(info.requested_formats or {}) do if audio_only(f) then return f end end
    for _, f in ipairs(info.requested_formats or {}) do if has_audio(f) then return f end end
    if info.format_id and has_audio(info) then return info end
    return nil
end

--- Cache key from the extractor + video id, so different URLs of one video share a cache entry.
function M.cache_key(info)
    if type(info) ~= "table" or not info.id then return nil end
    local ex = tostring(info.extractor_key or info.extractor or "x"):gsub("[^%w]", "")
    local id = tostring(info.id):gsub("[^%w_-]", "_")
    return ("yt-" .. ex .. "-" .. id):sub(1, 120)
end

function M.is_live(info)
    return type(info) == "table" and (info.is_live == true or info.live_status == "is_live"
        or info.live_status == "is_upcoming")
end

--- mpv's --ytdl-raw-options (key -> value) as yt-dlp arguments, the way ytdl_hook passes them.
function M.raw_option_args(raw)
    local args = {}
    local keys = {}
    for k in pairs(raw or {}) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
        args[#args + 1] = "--" .. k
        local v = raw[k]
        if v ~= nil and v ~= "" then args[#args + 1] = tostring(v) end
    end
    return args
end

-- ---------------------------------------------------------------------------
-- mpv-dependent parts

--- yt-dlp info for the file being played, if mpv resolved it through ytdl_hook.
-- Returns info table, raw JSON string  (or nil)
function M.detect(path)
    local mp = require "mp"
    local utils = require "mp.utils"
    local ud = mp.get_property_native("user-data/mpv/ytdl")
    local r = type(ud) == "table" and ud["json-subprocess-result"] or nil
    local raw = type(r) == "table" and r.stdout or nil
    if type(raw) ~= "string" or raw == "" then return nil end
    local info = utils.parse_json(raw)
    if not M.matches(info, path) then return nil end
    return info, raw
end

--- True if yt-dlp info describes `path` (the hook's info is for the most recent lookup,
-- which may be a different file, e.g. in a playlist).
function M.matches(info, path)
    if type(info) ~= "table" or info._type == "playlist" or not info.id then return false end
    local p = path:gsub("^ytdl://", "")
    if info.original_url == p or info.webpage_url == p then return true end
    return p:find(tostring(info.id), 1, true) ~= nil
end

--- The yt-dlp executable: the ytdl_path option if set, otherwise "yt-dlp" from PATH.
function M.executable(opt)
    if opt and opt ~= "" then return require("tools").find(opt) end
    return "yt-dlp"
end

local function sum_sizes(dir, prefix)
    local utils = require "mp.utils"
    local total = 0
    for _, name in ipairs(utils.readdir(dir, "files") or {}) do
        if name:sub(1, #prefix) == prefix then
            local i = utils.file_info(utils.join_path(dir, name))
            if i then total = total + i.size end
        end
    end
    return total
end

local function last_error(stderr)
    local last
    for line in (stderr or ""):gmatch("[^\r\n]+") do
        if line:match("^ERROR:") then last = line:gsub("^ERROR:%s*", "") end
    end
    return last
end

--- Download one format with yt-dlp.
-- p: { ytdl, url, format, info_json (path to mpv's JSON, optional), out_dir, raw_args,
--      on_progress(bytes), prefix (of the file name, default "download.") }
-- cb(err, file_path)
function M.download(job, p, cb)
    local utils = require "mp.utils"
    local prefix = p.prefix or "download."
    local function attempt(use_info, done)
        local args = { p.ytdl, "--no-playlist", "--no-mtime", "--no-progress", "--no-simulate",
            "--print", "after_move:filepath", "-f", p.format or "ba/b",
            "-o", utils.join_path(p.out_dir, prefix .. "%(ext)s") }
        for _, a in ipairs(p.raw_args or {}) do args[#args + 1] = a end
        if use_info then
            args[#args + 1] = "--load-info-json"; args[#args + 1] = p.info_json
        else
            args[#args + 1] = "--"; args[#args + 1] = p.url
        end
        local stop = job:every(0.25, function()
            if p.on_progress then p.on_progress(sum_sizes(p.out_dir, prefix)) end
        end)
        job:subprocess(args, {}, function(res)
            stop()
            if res.status == nil and res.error then
                return done("could not run yt-dlp (" .. p.ytdl .. "): " .. res.error .. "; set ytdl_path")
            end
            if res.status ~= 0 then
                return done(last_error(res.stderr) or ("yt-dlp exit " .. tostring(res.status)))
            end
            local file
            for line in (res.stdout or ""):gmatch("[^\r\n]+") do file = line end
            if not file or not utils.file_info(file) then return done("yt-dlp did not report a downloaded file") end
            done(nil, file)
        end)
    end
    if p.info_json then
        attempt(true, function(err, file)
            if not err then return cb(nil, file) end
            -- stream URLs in mpv's JSON expire after a few hours: retry with a fresh extraction
            require("mp.msg").warn("yt-dlp with mpv's info failed (" .. err .. "); retrying with a fresh lookup")
            attempt(false, cb)
        end)
    else
        attempt(false, cb)
    end
end

return M
