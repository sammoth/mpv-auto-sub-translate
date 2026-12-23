-- On-screen text source: video -> Apple Vision OCR (helper/vision-ocr.swift) -> cues.
-- Contributes the "read text" stage. Runs entirely on this Mac, macOS only.
local mp = require "mp"
local utils = require "mp.utils"
local msg = require "mp.msg"
local cache = require "cache"
local hash = require "hash"
local langcodes = require "langcodes"
local ocrcues = require "ocrcues"
local tools = require "tools"
local ytdl = require "ytdl"
local ui_fmt = require("ui").fmt_time

local M = {}

local MIN_CHUNK = 30 -- seconds; shorter videos aren't split further

function M.supported() return mp.get_property("platform") == "darwin" end

function M.stages_for(ctx)
    local stages = {}
    if ctx.download then stages[1] = { "video", "video" } end
    stages[#stages + 1] = { "ocr", "read text" }
    return stages
end

--- Cache sub-directory id for a video track.
function M.source_id(track)
    local idx = track.external and ("x" .. hash.fnv64(track.external):sub(1, 8)) or tostring(track.ff_index or track.id)
    return "ocr-v" .. idx
end

--- Cached observations -> { samples, language, duration } or nil.
function M.load(path)
    local doc = cache.read_file(path)
    if not doc then return nil end
    local samples, footer = ocrcues.parse(doc, utils.parse_json)
    if not footer then return nil end
    return { samples = samples, language = langcodes.to_iso1(footer.language), duration = footer.duration }
end

function M.cues(obs, aspect)
    return ocrcues.build(obs.samples, { aspect = aspect, duration = obs.duration })
end

local function summary(obs, cues)
    local signs = 0
    for _, c in ipairs(cues) do if c.kind == "sign" then signs = signs + 1 end end
    return string.format("%d captions · %d signs%s", #cues - signs, signs,
        obs.language and (" · " .. langcodes.name(obs.language)) or "")
end

local function last_line(s)
    local last
    for line in (s or ""):gmatch("[^\r\n]+") do last = line end
    return last
end

--- Path of the compiled helper, building it if needed. cb(err, path)
local function helper(job, custom, cb)
    if custom ~= "" then return cb(nil, tools.find(custom)) end
    local src = utils.join_path(mp.get_script_directory(), "helper/vision-ocr.swift")
    local code = cache.read_file(src)
    if not code then return cb("missing " .. src) end
    -- macOS keeps the prepared recognition model per program name, so only the directory varies
    local dir = utils.join_path(utils.join_path(cache.root(), "bin"), hash.fnv64(code))
    local exe = utils.join_path(dir, "auto-sub-translate-ocr")
    if cache.exists(exe) then return cb(nil, exe) end
    if not cache.mkdirp(dir) then return cb("cannot create " .. dir) end
    job:update("ocr", { note = "building helper (first run)" })
    -- without the developer tools, running swiftc would pop up an install dialog
    job:subprocess({ "/usr/bin/xcode-select", "-p" }, {}, function(probe)
        if probe.status ~= 0 then
            return cb("needs Apple's command line tools: run xcode-select --install")
        end
        local tmp = utils.join_path(job.tmp, "vision-ocr")
        job:subprocess({ "/usr/bin/swiftc", "-O", "-swift-version", "5", src, "-o", tmp }, {}, function(res)
            if res.status ~= 0 then
                msg.error(res.stderr or "")
                return cb("could not build the text recognition helper (see log)")
            end
            local ok, err = os.rename(tmp, exe)
            if not ok then return cb("could not install helper: " .. tostring(err)) end
            cb(nil, exe)
        end)
    end)
end

--- Frame size for recognition: short side `size`, even, matching the display aspect.
function M.frame_size(aspect, size)
    local function even(x) return math.max(2, math.floor(x / 2 + 0.5) * 2) end
    if aspect >= 1 then return even(size * aspect), even(size) end
    return even(size), even(size / aspect)
end

--- Time ranges read by separate processes (Vision only uses one frame at a time per process).
function M.plan(duration, processes)
    if not duration or duration <= 0 then return { { start = 0 } } end
    local n = math.max(1, math.min(processes, math.floor(duration / MIN_CHUNK)))
    local len, parts = math.ceil(duration / n), {}
    for i = 1, n do
        parts[i] = { start = (i - 1) * len, length = i < n and len or nil }
    end
    return parts
end

--- Time reached so far, from the last complete line of a helper's output.
local function read_progress(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    f:seek("set", math.max(0, size - 16384))
    local tail = f:read("*a") or ""
    f:close()
    local last
    for t in tail:gmatch('"t":([%d.]+)') do last = tonumber(t) end
    return last
end

--- Merge the parts' output into one document.
local function merge(docs)
    local out, votes, duration = {}, {}, 0
    for i, doc in ipairs(docs) do
        local footer
        for line in doc:gmatch("[^\n]+") do
            if line:find('"done"', 1, true) and utils.parse_json(line).done then footer = utils.parse_json(line)
            else out[#out + 1] = line end
        end
        if not footer then return nil, "part " .. i .. " is incomplete" end
        duration = math.max(duration, footer.duration or 0)
        if footer.language then votes[footer.language] = (votes[footer.language] or 0) + 1 end
    end
    local language
    for l, n in pairs(votes) do
        if not language or n > votes[language] or (n == votes[language] and l < language) then language = l end
    end
    out[#out + 1] = utils.format_json({ done = true, schema = cache.SCHEMA, duration = duration, language = language })
    return table.concat(out, "\n") .. "\n"
end

--- ctx: { input, map, duration, aspect, opts, path (cache file), force, tmp,
--         download = { ytdl, url, format, info_json?, raw_args }? }
-- cb(obs, cues); failures end the job.
function M.run(job, ctx, cb)
    local o = ctx.opts
    if not ctx.force then
        local obs = M.load(ctx.path)
        if obs then
            local cues = M.cues(obs, ctx.aspect)
            if job:stage("video") then job:cached_stage("video") end
            job:cached_stage("ocr", summary(obs, cues))
            return cb(obs, cues)
        end
    end

    if ctx.download and not ctx.input then
        local d = ctx.download
        job:start("video", { note = "starting yt-dlp" })
        return ytdl.download(job, {
            ytdl = d.ytdl, url = d.url, format = d.format, info_json = d.info_json, out_dir = ctx.tmp,
            raw_args = d.raw_args, prefix = "video.",
            on_progress = function(bytes)
                if bytes > 0 then job:update("video", { note = string.format("%.1f MB", bytes / 1e6) }) end
            end,
        }, function(err, file)
            if err then return job:fail("video", err) end
            job:done_stage("video", string.format("%.1f MB", (utils.file_info(file) or { size = 0 }).size / 1e6))
            ctx.input, ctx.map, ctx.force = file, "0:v:0", true
            M.run(job, ctx, cb)
        end)
    end

    job:start("ocr", { note = "starting" })
    helper(job, o.ocr_helper_path, function(herr, exe)
        if herr then return job:fail("ocr", herr) end
        local parts = M.plan(ctx.duration, math.max(1, math.floor(o.ocr_processes)))
        local w, h = M.frame_size(ctx.aspect, o.ocr_size)
        local left, failed = #parts, false

        local stop = job:every(0.5, function()
            local secs = 0
            for _, p in ipairs(parts) do secs = secs + math.max(0, (read_progress(p.out) or p.start) - p.start) end
            if secs == 0 then
                job:update("ocr", { note = "preparing (about a minute the first time)" })
            elseif ctx.duration then
                job:stage("ocr").note = nil
                job:update("ocr", { done = math.min(ctx.duration, secs), total = ctx.duration, unit = "s" })
            else
                job:update("ocr", { note = ui_fmt(secs) .. " read" })
            end
        end)

        local function finished()
            stop()
            local docs = {}
            for i, p in ipairs(parts) do docs[i] = cache.read_file(p.out) or "" end
            local doc, err = merge(docs)
            if not doc then return job:fail("ocr", err) end
            local ok, werr = cache.write_file(ctx.path, doc)
            if not ok then return job:fail("ocr", "could not write cache: " .. tostring(werr)) end
            local obs = M.load(ctx.path)
            local cues = M.cues(obs, ctx.aspect)
            job:done_stage("ocr", summary(obs, cues))
            cb(obs, cues)
        end

        for i, p in ipairs(parts) do
            p.out = utils.join_path(ctx.tmp, string.format("ocr.%d.jsonl", i))
            local args = { exe, "--input", ctx.input, "--map", ctx.map, "--out", p.out, "--ffmpeg", tools.find(o.ffmpeg_path),
                "--width", tostring(w), "--height", tostring(h), "--fps", tostring(o.ocr_fps),
                "--start", tostring(p.start) }
            if p.length then args[#args + 1] = "--length"; args[#args + 1] = tostring(p.length) end
            if o.ocr_langs ~= "" then args[#args + 1] = "--langs"; args[#args + 1] = o.ocr_langs end
            local tries, run = 0, nil
            local function done(res)
                if failed then return end
                if res.error or res.status ~= 0 then
                    tries = tries + 1
                    if tries < 3 then -- a fresh process recovers from recognition models failing to load
                        msg.warn("text recognition failed, retrying: " .. (last_line(res.stderr) or tostring(res.error)))
                        return run()
                    end
                    failed = true
                    stop()
                    msg.error(res.stderr or "")
                    return job:fail("ocr", last_line(res.stderr) or res.error or ("exit " .. tostring(res.status)))
                end
                left = left - 1
                if left == 0 then finished() end
            end
            run = function() job:subprocess(args, {}, done) end
            run()
        end
    end)
end

return M
