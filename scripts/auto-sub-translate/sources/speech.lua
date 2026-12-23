-- Speech source: audio track -> (chunked) Opus -> MAI transcription -> cues.
-- Contributes the "audio" and "transcribe" stages.
local utils = require "mp.utils"
local msg = require "mp.msg"
local ffmpeg = require "ffmpeg"
local openrouter = require "openrouter"
local segment = require "segment"
local cache = require "cache"
local hash = require "hash"
local langcodes = require "langcodes"
local ytdl = require "ytdl"
local ui_fmt = require("ui").fmt_time

local M = {}

M.stages = { { "audio", "audio" }, { "transcribe", "transcribe" } }

--- Stages for a given context (yt-dlp sources get a download stage first).
function M.stages_for(ctx)
    if ctx.download then
        return { { "download", "download" }, M.stages[1], M.stages[2] }
    end
    return M.stages
end

--- Cache sub-directory id for an audio track.
function M.source_id(track)
    local idx = track.external and ("x" .. hash.fnv64(track.external):sub(1, 8)) or tostring(track.ff_index or track.id)
    local lang = langcodes.to_iso1(track.lang) or "und"
    return string.format("speech-a%s-%s", idx, lang)
end

local function summary(tr, cues)
    local parts = { string.format("%d lines", #cues) }
    if tr.speaker_count and tr.speaker_count > 0 then
        parts[#parts + 1] = string.format("%d speaker%s", tr.speaker_count, tr.speaker_count == 1 and "" or "s")
    end
    if tr.language then parts[#parts + 1] = langcodes.name(tr.language) end
    return table.concat(parts, " · ")
end

local function mb(bytes)
    if bytes < 100000 then return string.format("%d KB", math.floor(bytes / 1000 + 0.5)) end
    return string.format("%.1f MB", bytes / 1e6)
end

--- Fetch the audio with yt-dlp, then continue with `ctx.input` set to the local file.
local function download_then(job, ctx, cont)
    local d = ctx.download
    local size = d.size
    job:start("download", size and { done = 0, total = 100, unit = "%" } or { note = "starting yt-dlp" })
    ytdl.download(job, {
        ytdl = d.ytdl, url = d.url, format = d.format, info_json = d.info_json, out_dir = ctx.tmp,
        raw_args = d.raw_args,
        on_progress = function(bytes)
            if bytes <= 0 then return end
            if size and size > 0 then
                job:update("download", { done = math.min(100, math.floor(100 * bytes / size)),
                    note = string.format("%s / %s", mb(bytes), mb(size)) })
            else
                job:update("download", { note = mb(bytes) })
            end
        end,
    }, function(err, file)
        if err then return job:fail("download", err) end
        local info = utils.file_info(file)
        job:done_stage("download", string.format("%s · %s", mb(info and info.size or 0), file:match("%.([^.]+)$") or "?"))
        ctx.input, ctx.map = file, "0:a:0"
        cont()
    end)
end

--- ctx: { input, map, duration, track_lang, opts, paths, force, tmp, segment_opts,
--         allow_empty (no speech isn't an error),
--         download = { ytdl, url, format, info_json?, size?, raw_args }? }
-- cb(err, transcript, cues)
function M.run(job, ctx, cb)
    local o, P = ctx.opts, ctx.paths

    if not ctx.force then
        local tr = cache.read_json(P.transcript)
        if type(tr) == "table" and type(tr.words) == "table" then
            local cues = segment.build_cues(tr, ctx.segment_opts)
            if #cues == 0 and not ctx.allow_empty then return job:fail("transcribe", "no speech detected") end
            if job:stage("download") then job:cached_stage("download") end
            job:cached_stage("audio", tr.duration and ui_fmt(tr.duration) or nil)
            job:cached_stage("transcribe", summary(tr, cues))
            return cb(nil, tr, cues)
        end
    end

    if ctx.download and not ctx.input then
        return download_then(job, ctx, function()
            ctx.force = true -- cache was already checked; don't look again
            M.run(job, ctx, cb)
        end)
    end

    local chunks = ffmpeg.plan_chunks(ctx.duration, o.opus_bitrate)
    local n = #chunks
    local results, finished, failed = {}, 0, false
    local extracted_secs, bytes_total = 0, 0
    local upload = {} -- chunk index -> { frac, phase }

    local function fail(stage, err)
        if failed then return end
        failed = true
        job:fail(stage, err)
    end

    local function transcribe_note()
        local active, fsum, waiting = 0, 0, 0
        for _, u in pairs(upload) do
            active = active + 1
            fsum = fsum + (u.frac or 0)
            if u.phase == "waiting" then waiting = waiting + 1 end
        end
        if active == 0 then return nil end
        if waiting == active then return "waiting for MAI" end
        return string.format("uploading %d%%", math.floor(100 * fsum / active))
    end

    local function update_transcribe()
        if n == 1 then
            local u = upload[1] or {}
            if u.phase == "waiting" then
                job:update("transcribe", { done = nil, total = nil, note = "waiting for MAI" })
            else
                job:update("transcribe", { done = math.floor(100 * (u.frac or 0)), total = 100, unit = "%",
                    note = "uploading" })
            end
        else
            job:update("transcribe", { done = finished, total = n, unit = "chunks", note = transcribe_note() })
        end
    end

    local function all_done()
        local parts = {}
        for i, ch in ipairs(chunks) do
            parts[i] = { offset = ch.start, keep_from = ch.keep_from, keep_to = ch.keep_to, data = results[i] }
        end
        local tr = segment.merge_chunks(parts)
        tr.schema = cache.SCHEMA
        tr.model = o.transcribe_model
        tr.created = os.time()
        tr.chunks = n
        if ctx.duration and ctx.duration > 0 then tr.duration = ctx.duration end
        local cues = segment.build_cues(tr, ctx.segment_opts)
        if #cues == 0 and not ctx.allow_empty then return fail("transcribe", "no speech detected") end
        local ok, err = cache.write_json(P.transcript, tr)
        if not ok then msg.warn("could not cache transcript: " .. tostring(err)) end
        job:done_stage("transcribe", summary(tr, cues))
        cb(nil, tr, cues)
    end

    local function transcribe_chunk(i, file)
        upload[i] = { frac = 0, phase = "uploading" }
        if job:stage("transcribe").state == "pending" then
            job:start("transcribe", {})
        end
        update_transcribe()
        openrouter.transcribe(job, {
            file = file,
            model = o.transcribe_model,
            language = o.use_track_lang and ctx.track_lang or nil,
            diarize = o.diarize,
            keyterms = ctx.keyterms,
            progress_file = utils.join_path(ctx.tmp, "curl." .. i .. ".progress"),
            on_progress = function(frac, phase)
                upload[i] = { frac = frac or 0, phase = phase }
                update_transcribe()
            end,
            on_retry = function(err, k, max)
                job:update("transcribe", { note = string.format("retry %d/%d: %s", k, max, err) })
            end,
        }, function(err, res)
            upload[i] = nil
            if err then return fail("transcribe", err) end
            job:add_cost(res.usage)
            results[i] = res
            finished = finished + 1
            os.remove(file)
            if finished == n then all_done() else update_transcribe() end
        end)
    end

    job:start("audio", { done = 0, total = ctx.duration, unit = ctx.duration and "s" or nil,
        note = (not ctx.duration) and "extracting" or nil })

    local function extract(i)
        if failed or not job:alive() then return end
        local ch = chunks[i]
        local out = utils.join_path(ctx.tmp, string.format("audio.%d.ogg", i))
        local prog = utils.join_path(ctx.tmp, string.format("ffmpeg.%d.progress", i))
        local stop = job:every(0.25, function()
            local secs = ffmpeg.read_progress(prog) or 0
            if ctx.duration then
                job:update("audio", { done = math.min(ctx.duration, extracted_secs + secs),
                    note = n > 1 and string.format("chunk %d/%d", i, n) or nil })
            else
                job:update("audio", { note = ui_fmt(secs) .. " extracted" })
            end
        end)
        ffmpeg.extract(job, { input = ctx.input, map = ctx.map, start = ch.start, length = ch.length,
            bitrate = o.opus_bitrate, out = out, progress_file = prog, ffmpeg = o.ffmpeg_path }, function(err)
            stop()
            if err then return fail("audio", err) end
            local info = utils.file_info(out)
            local size = info and info.size or 0
            if size == 0 then return fail("audio", "ffmpeg produced no audio") end
            if size > 25 * 1000 * 1000 then return fail("audio", "chunk too large (" .. mb(size) .. "); lower opus_bitrate") end
            bytes_total = bytes_total + size
            extracted_secs = extracted_secs + (ch.length or ffmpeg.read_progress(prog) or 0)
            if i == n then
                local d = ctx.duration and ui_fmt(ctx.duration) or ui_fmt(extracted_secs)
                job:done_stage("audio", string.format("%s · %s%s", d, mb(bytes_total),
                    n > 1 and string.format(" · %d chunks", n) or ""))
            end
            transcribe_chunk(i, out)
            if i < n then extract(i + 1) end
        end)
    end
    extract(1)
end

return M
