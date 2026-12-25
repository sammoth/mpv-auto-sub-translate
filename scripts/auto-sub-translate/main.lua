-- auto-sub-translate: transcribe the current audio track with MAI-Transcribe
-- (via OpenRouter) and/or read on-screen text with Apple's Vision framework,
-- then translate it with an LLM into a styled ASS subtitle.
--
-- What gets translated is the mode: "speech", "text" (on-screen text: captions,
-- titles, signs) or "speech+text".
--
-- Commands (bind in input.conf):
--   script-binding auto_sub_translate/generate      load cached subs or generate them
--   script-binding auto_sub_translate/regenerate    generate from scratch, overwrite cache
--   script-binding auto_sub_translate/cancel
--   script-binding auto_sub_translate/toggle-progress
--   script-message-to auto_sub_translate generate [<lang>] [<mode>]     (also regenerate; "" = default)
--   script-message-to auto_sub_translate rebuild-ass [<lang>] [<mode>] re-render cached subs with current style options
--   script-message-to auto_sub_translate save [<lang>] [overwrite] [<mode>]  save cached subs next to the video
--   script-binding auto_sub_translate/menu          open the menu (needs uosc)
local mp = require "mp"
local msg = require "mp.msg"
local options = require "mp.options"
local utils = require "mp.utils"

do -- make sibling modules requirable regardless of how the script was loaded
    local dir = mp.get_script_directory and mp.get_script_directory()
    if dir then package.path = dir .. "/?.lua;" .. package.path end
end

local Job = require "job"
local ui = require "ui"
local menu = require "menu"
local modes = require "modes"
local cache = require "cache"
local ass = require "ass"
local segment = require "segment"
local langcodes = require "langcodes"
local openrouter = require "openrouter"
local speech = require "sources.speech"
local ocr = require "sources.ocr"
local translator = require "translator"
local ytdl = require "ytdl"

local opts = {
    auto = false,
    target_lang = "en",
    mode = "speech",         -- speech | text | speech+text
    transcribe_model = "microsoft/mai-transcribe-2.5",
    translate_model = "google/gemini-helium",
    translate_reasoning = "minimal",
    opus_bitrate = 32,
    diarize = true,
    use_track_lang = true,
    keyterms = "",
    include_timing_hint = true,
    max_cues_single_pass = 1500,
    batch_size = 700,
    max_output_tokens = 65536,
    api_key_file = "",
    cache_dir = "~~cache/auto-sub-translate",
    save_next_to_file = false,
    ffmpeg_path = "ffmpeg",
    curl_path = "curl",
    ytdl_path = "",          -- "" = yt-dlp from PATH
    ocr_langs = "",          -- "" = detect; else Vision languages, e.g. "ko-KR,en-US"
    ocr_fps = 2,             -- samples per second (changes are then located more precisely)
    ocr_size = 720,          -- short side of the picture given to the OCR, in pixels
    ocr_processes = 4,
    ocr_helper_path = "",    -- "" = build it with swiftc on first use
    ocr_caption_position = "cover", -- cover | above
    ocr_hide_repeats = true, -- with speech: leave out on-screen text that only repeats it
    progress_ui = "overlay",
    progress_position = "top-left",
    progress_top_padding = 0, -- extra space above the panel, in window pixels
    progress_font = "",
    progress_font_size = 18,
    -- Subtitle style: by default taken from mpv's own --sub-* options (sub-font,
    -- sub-font-size, sub-bold, sub-outline-size, colours, margins...). Set these to override.
    ass_font = "",           -- "" = sub-font
    ass_font_size = 0,       -- 0 = sub-font-size (mpv units: pixels at 720p)
    ass_outline = -1,        -- -1 = sub-outline-size (mpv units)
    ass_bold = "",           -- "" = sub-bold, else yes/no
    speaker_colors = true,
    pastel_lightness = 0.82,
    pastel_saturation = 0.70,
    hue_offset = 200,
    min_duration = 60,
    skip_if_subs_in_target = true,
}

local function apply_opts()
    if opts.progress_font == "" then
        local platform = mp.get_property("platform", "")
        opts.progress_font = platform == "darwin" and "Menlo" or (platform == "windows" and "Consolas" or "monospace")
    end
    cache.set_root(opts.cache_dir)
    openrouter.opts = opts
end
options.read_options(opts, "auto_sub_translate", function() apply_opts() end)
apply_opts()
ui.init(opts)

local jobs = {} -- job key -> job

local function running_jobs()
    local n, list = 0, {}
    for _, j in pairs(jobs) do if j:alive() then n = n + 1; list[#list + 1] = j end end
    return n, list
end

local function split_csv(s)
    local t = {}
    for x in (s or ""):gmatch("[^,]+") do
        x = x:gsub("^%s+", ""):gsub("%s+$", "")
        if x ~= "" then t[#t + 1] = x end
    end
    return t
end

-- mpv colour "#AARRGGBB" / "#RRGGBB" -> ASS "&HAABBGGRR" (ASS alpha is inverted: 00 = opaque)
local function mpv_color(prop, fallback)
    local c = mp.get_property(prop)
    if not c then return fallback end
    local a, r, g, b = c:match("^#(%x%x)(%x%x)(%x%x)(%x%x)$")
    if not a then
        r, g, b = c:match("^#(%x%x)(%x%x)(%x%x)$")
        a = "FF"
    end
    if not r then return fallback end
    return string.format("&H%02X%s%s%s", 255 - tonumber(a, 16), b:upper(), g:upper(), r:upper())
end

-- mpv's --sub-* sizes are "scaled pixels at a window height of 720"; our ASS uses PlayResY 1080.
local MPV_TO_ASS = 1080 / 720

--- Display aspect ratio of the current video (accounting for rotation), or 16:9 if unknown.
local function video_aspect()
    local vp = mp.get_property_native("video-out-params")
    local aspect = vp and vp.aspect
    if not aspect or aspect <= 0 then
        local dw, dh = mp.get_property_number("dwidth"), mp.get_property_number("dheight")
        if dw and dh and dw > 0 and dh > 0 then aspect = dw / dh end
    end
    if not aspect or aspect <= 0 then return 16 / 9 end
    if vp and vp.rotate and (vp.rotate % 180) == 90 then aspect = 1 / aspect end
    return aspect
end

-- Real character widths, measured by letting mpv lay out (but not show) some text.
local measure_overlay
local advances = {} -- style -> { char -> width in units of the font size, or false }
local function advance_fn(s)
    local style = string.format("{\\an7\\pos(0,0)\\q2\\bord0\\shad0\\blur0\\fsp0\\fn%s\\b%d\\i%d",
        s.font, s.bold and 1 or 0, s.italic and 1 or 0)
    advances[style] = advances[style] or {}
    local known = advances[style]
    local function width(text, size)
        measure_overlay.data = string.format("%s\\fs%.2f}%s", style, size, text)
        local r = measure_overlay:update()
        return r and r.x0 and r.x1 and r.x1 > r.x0 and r.x1 - r.x0
    end
    return function(ch)
        if known[ch] == nil then
            known[ch] = false
            if not ch:find("[%c{}\\]") then
                if not measure_overlay then
                    measure_overlay = mp.create_osd_overlay("ass-events")
                    measure_overlay.hidden, measure_overlay.compute_bounds = true, true
                end
                -- Bounds are cut off at the edges of the window and distorted if the canvas has
                -- another shape, so match the window and keep the text (under 18 em) inside it.
                local ww, wh = mp.get_osd_size()
                local res_x = ww and wh and ww > 0 and wh > 0 and 1080 * ww / wh or 1920
                measure_overlay.res_x, measure_overlay.res_y = math.floor(res_x + 0.5), 1080
                local size = math.min(100, res_x / 18)
                -- the difference leaves out the space around the outermost characters
                local a, b = width("x" .. ch:rep(2) .. "x", size), width("x" .. ch:rep(12) .. "x", size)
                measure_overlay:remove()
                if a and b and b >= a then known[ch] = (b - a) / 10 / size end
            end
        end
        return known[ch] or nil
    end
end

--- Subtitle style matching the user's mpv text-subtitle settings, with ass_* overrides.
local function ass_opts(lang, title, aspect)
    local k = MPV_TO_ASS
    local num = function(p, d) return mp.get_property_number(p, d) end
    local s = {
        font = mp.get_property("sub-font", "sans-serif"),
        font_size = num("sub-font-size", 38) * k,
        bold = mp.get_property_bool("sub-bold", false),
        italic = mp.get_property_bool("sub-italic", false),
        outline = num("sub-outline-size", 1.65) * k,
        shadow = num("sub-shadow-offset", 0) * k,
        outline_color = mpv_color("sub-outline-color", "&H00000000"),
        back_color = mpv_color("sub-back-color", "&H50000000"),
        primary = mpv_color("sub-color", "&H00FFFFFF"),
        border_style = ({ ["opaque-box"] = 3, ["background-box"] = 4 })[mp.get_property("sub-border-style", "")] or 1,
        spacing = num("sub-spacing", 0) * k,
        margin_h = num("sub-margin-x", 19) * k,
        margin_v = num("sub-margin-y", 34) * k,
        play_res_x = math.max(1, math.floor(1080 * (aspect or (16 / 9)) + 0.5)),
        blur = num("sub-blur", 0) * k,
        speaker_colors = opts.speaker_colors,
        lightness = opts.pastel_lightness, saturation = opts.pastel_saturation, hue_offset = opts.hue_offset,
        nospace = langcodes.no_space(lang), title = title,
        caption_position = opts.ocr_caption_position,
    }
    if opts.ass_font ~= "" then s.font = opts.ass_font end
    if opts.ass_font_size > 0 then s.font_size = opts.ass_font_size * k end
    if opts.ass_outline >= 0 then s.outline = opts.ass_outline * k end
    if opts.ass_bold == "yes" then s.bold = true elseif opts.ass_bold == "no" then s.bold = false end
    s.advance = advance_fn(s)
    return s
end

--- The video track to read on-screen text from, or nil.
local function video_source(input)
    local track = mp.get_property_native("current-tracks/video")
    if not track or track.image or track.albumart then return nil end
    if track.external and track["external-filename"] then
        input = track["external-filename"]
        return { input = input, map = "0:v:0", source_id = ocr.source_id({ external = input }) }
    end
    return { input = input, map = track["ff-index"] and ("0:" .. track["ff-index"]) or "0:v:0",
        source_id = ocr.source_id({ id = track.id, ff_index = track["ff-index"] }) }
end

--- Information about what is playing now.
-- ctx.audio = { input, map, source_id, track_lang, download? } and
-- ctx.video = { input, map, source_id, download? } are nil if there is no such track.
local function media_context()
    local path = mp.get_property("path")
    if not path or path == "" then return nil, "nothing is playing" end
    local input = mp.get_property("stream-open-filename") or path
    local duration = mp.get_property_number("duration")
    if duration and duration <= 0 then duration = nil end
    local ctx = {
        path = path,
        key = cache.media_key(path),
        title = mp.get_property("media-title") or path,
        duration = duration,
        aspect = video_aspect(),
        video = video_source(input),
    }

    local track = mp.get_property_native("current-tracks/audio")
    if track then
        local external = track.external and track["external-filename"] or nil
        ctx.audio = {
            input = external or input,
            map = not external and track["ff-index"] and ("0:" .. track["ff-index"]) or "0:a:0",
            track_lang = langcodes.to_iso1(track.lang),
            source_id = speech.source_id({ id = track.id, ff_index = track["ff-index"], lang = track.lang,
                external = external }),
        }
    end

    -- Sources mpv opened through yt-dlp (YouTube etc.): let yt-dlp fetch the selected
    -- audio format. Also covers EDL streams when ytdl_hook's info isn't available.
    local is_url = path:match("^%a[%w+.-]*://") ~= nil
    local info, raw = nil, nil
    if is_url then info, raw = ytdl.detect(path) end
    if info or (is_url and input:match("^edl://") and not (track and track.external)) then
        if ytdl.is_live(info) then return nil, "live streams aren't supported" end
        ctx.key = ytdl.cache_key(info) or ctx.key
        ctx.duration = (info and tonumber(info.duration)) or ctx.duration
        ctx.ytdl_json = raw
        local function download(format, size)
            return { ytdl = ytdl.executable(opts.ytdl_path), url = path, format = format, size = size,
                raw_args = ytdl.raw_option_args(mp.get_property_native("ytdl-raw-options")) }
        end
        if ctx.audio then
            local fmt = ytdl.pick_format(info, track.title)
            local lang = langcodes.to_iso1(fmt and fmt.language) or ctx.audio.track_lang
            ctx.audio = {
                track_lang = lang,
                source_id = "speech-yt-" .. (lang or (fmt and ("f" .. fmt.format_id:gsub("[^%w_-]", "_"))) or "und"),
                download = download(fmt and fmt.format_id or "ba/b", fmt and tonumber(fmt.filesize or fmt.filesize_approx) or nil),
            }
        end
        if ctx.video then
            -- the OCR works on a 720p picture, so there's no point in fetching 4K
            ctx.video = { source_id = "ocr-yt", download = download("bv[height<=1080]/bv*[height<=1080]/bv*/b") }
        end
    elseif input:match("^edl://") then
        return nil, "unsupported source (EDL)"
    end
    return ctx
end

--- Mode for a command argument ("" = the mode option). Returns nil, error if it can't be used here.
local function resolve_mode(ctx, mode)
    if not mode or mode == "" then mode = opts.mode end
    if not modes.CONTENTS[mode] then return nil, "unknown mode: " .. tostring(mode) end
    if mode ~= "text" and not ctx.audio then return nil, "no audio track selected" end
    if mode ~= "speech" then
        if not ocr.supported() then return nil, "reading on-screen text needs macOS" end
        if not ctx.video then return nil, "no video track selected" end
    end
    return mode
end

--- Subtitle files of a mode. These are only renderings, for mpv to load; see read_stored for the data.
local function mode_paths(ctx, mode, target)
    local A, V = ctx.audio, ctx.video
    local id = mode == "speech" and A.source_id or mode == "text" and V.source_id
        or (mode:gsub("%+", "-") .. "-" .. A.source_id .. "-" .. V.source_id)
    return cache.paths(ctx.key, id, target)
end

--- Where a source's raw data is cached.
local function source_path(ctx, name)
    if name == "speech" then return cache.paths(ctx.key, ctx.audio.source_id).transcript end
    return utils.join_path(cache.source_dir(ctx.key, ctx.video.source_id), "ocr.jsonl")
end

local function speech_source(ctx, tr, cues)
    return modes.source("speech", cues, langcodes.to_iso1(tr.language) or ctx.audio.track_lang)
end
local function text_source(obs, cues) return modes.source("text", cues, obs.language) end

local parsed = {} -- path -> { stamp, source }; parsing a long film's data for every menu update would be slow

--- The sources with cached data: { speech?, text? } (see modes.source).
local function cached_sources(ctx)
    local out = {}
    if not cache.schema_ok(ctx.key) then return out end
    local function get(name, load)
        local path = source_path(ctx, name)
        local info = utils.file_info(path)
        if not info then return end
        local stamp = string.format("%s|%s|%.3f", info.mtime, info.size, ctx.aspect)
        if not parsed[path] or parsed[path].stamp ~= stamp then
            local source = load(path)
            if not source then return end
            parsed[path] = { stamp = stamp, source = source }
        end
        out[name] = parsed[path].source
    end
    if ctx.audio then
        get("speech", function(path)
            local tr = cache.read_json(path)
            if type(tr) ~= "table" or type(tr.words) ~= "table" then return nil end
            local source = speech_source(ctx, tr, segment.build_cues(tr))
            source.created = tr.created
            return source
        end)
    end
    if ctx.video and ocr.supported() then
        get("text", function(path)
            local obs = ocr.load(path)
            return obs and text_source(obs, ocr.cues(obs, ctx.aspect))
        end)
    end
    return out
end

--- The one stored translation for this file (with these tracks) and language.
local function stored_path(ctx, target)
    local id = "translation-" .. (ctx.audio and ctx.audio.source_id or "noaudio") .. "-" ..
        (ctx.video and ctx.video.source_id or "novideo")
    return utils.join_path(cache.source_dir(ctx.key, id), target .. ".json")
end

--- Returns { mode, sources = { name -> fingerprint }, texts = { cue key -> text },
--   repeats = { cue key -> true if it only repeats the speech } } or nil.
local function read_stored(ctx, target, sources)
    if not cache.schema_ok(ctx.key) then return nil end
    local t = cache.read_json(stored_path(ctx, target))
    if type(t) == "table" and modes.CONTENTS[t.mode or ""] and type(t.cues) == "table" and type(t.sources) == "table" then
        t.texts, t.repeats = {}, {}
        for _, c in ipairs(t.cues) do t.texts[c.key], t.repeats[c.key] = c.text, c.repeats end
        return t
    end
    -- speech translations made by versions before modes existed
    local speech_src = sources.speech
    t = speech_src and cache.read_json(cache.paths(ctx.key, ctx.audio.source_id, target).tr_json)
    if type(t) ~= "table" or (t.created or 0) < (speech_src.created or 0) then return nil end
    local texts = {}
    for _, c in ipairs(type(t.cues) == "table" and t.cues or {}) do texts["s" .. c.id] = c.text end
    return { mode = "speech", sources = { speech = speech_src.fingerprint }, texts = texts }
end

--- What a request would do (see modes.plan), and the cached data it's based on.
local function make_plan(ctx, mode, target, force)
    local sources = cached_sources(ctx)
    local stored = read_stored(ctx, target, sources)
    return modes.plan({ mode = mode, force = force, stored = stored, sources = sources,
        usable = function(m) return resolve_mode(ctx, m) ~= nil end,
        same = function(lang) return langcodes.same(lang, target) end }), sources, stored
end

local function find_sub_track(file)
    for _, t in ipairs(mp.get_property_native("track-list") or {}) do
        if t.type == "sub" and t["external-filename"] == file then return t end
    end
end

local function remove_sub_track(file)
    local t = find_sub_track(file)
    while t do
        mp.commandv("sub-remove", tostring(t.id))
        t = find_sub_track(file)
    end
end

local function load_sub(file, flag, title, lang)
    local t = find_sub_track(file)
    if t then
        if flag == "select" then mp.set_property_number("sid", t.id) end
        return
    end
    mp.commandv("sub-add", file, flag, title, lang or "")
end

local function sub_title(lang, transcript, mode)
    local what = mode == "speech" and "" or modes.NAMES[mode] .. " "
    return string.format("%s %s%s(auto)", lang and langcodes.name(lang) or "Original", what,
        transcript and (mode == "text" and "original " or "transcript ") or "")
end

--- <video>.<lang>.ass next to a local file; nil for URLs.
local function saved_path(path, target)
    if path:match("^%a[%w+.-]*://") then return nil end
    local dir, name = utils.split_path(path)
    local base = name:gsub("%.[^.]+$", "")
    return utils.join_path(dir, base .. "." .. target .. ".ass")
end

local function save_next_to_file(path, target, doc)
    local file = opts.save_next_to_file and saved_path(path, target)
    if not file then return end
    local ok, err = cache.write_file(file, doc)
    if not ok then msg.warn("could not save subtitle next to file: " .. tostring(err)) end
end

local function short(s, n)
    if #s <= n then return s end
    return s:sub(1, n - 1):gsub("[\128-\191]*$", ""):gsub("[\192-\255]$", "") .. "…"
end

local function resolve_target(lang)
    if lang == "" then lang = nil end
    return langcodes.to_iso1(lang) or langcodes.to_iso1(opts.target_lang) or lang or opts.target_lang
end

local refresh_uosc -- defined below

--- A mode's subtitles, extracted from the stored translation: translated and original document.
local function compose(ctx, mode, target, sources, stored)
    local lang = (modes.has_speech(mode) and sources.speech or sources.text).lang
    local cues = modes.combine(mode, sources)
    local original = ass.render(cues, ass_opts(lang, ctx.title .. " — transcript", ctx.aspect))
    modes.fill(mode, cues, stored, opts.ocr_hide_repeats)
    return ass.render(cues, ass_opts(target, ctx.title, ctx.aspect)), original, lang
end

--- Load a mode's subtitles into mpv, (re)writing the files if needed. Returns the document and its file.
local function show(ctx, mode, target, sources, stored, is_current)
    local P = mode_paths(ctx, mode, target)
    local doc, original, lang = compose(ctx, mode, target, sources, stored)
    cache.mkdirp(P.dir)
    for file, content in pairs({ [P.source_ass] = original, [P.tr_ass] = doc }) do
        if cache.read_file(file) ~= content then
            cache.write_file(file, content)
            if is_current then remove_sub_track(file) end
        end
    end
    if is_current then
        load_sub(P.source_ass, "auto", sub_title(lang, true, mode), langcodes.to_iso2(lang))
        load_sub(P.tr_ass, "select", sub_title(target, false, mode), langcodes.to_iso2(target))
    end
    return doc, P.tr_ass
end

local function start(force, lang, mode_arg)
    local ctx, err = media_context()
    if not ctx then return ui.flash(err, "error") end
    local mode, merr = resolve_mode(ctx, mode_arg)
    if not mode then return ui.flash(merr, "error") end
    local target = resolve_target(lang)
    local store = stored_path(ctx, target)
    local plan, sources, stored = make_plan(ctx, mode, target, force)

    if plan.load then
        local _, file = show(ctx, mode, target, sources, stored, true)
        msg.info("loaded from cache: " .. file .. " (from the " .. stored.mode .. " translation)")
        refresh_uosc()
        return ui.flash("✓ " .. langcodes.name(target) .. " subtitles loaded from cache", "ok", 3)
    end

    -- one job at a time per stored translation
    local existing = jobs[store]
    if existing and existing:alive() then
        if not force then
            if existing.mode ~= mode then
                return ui.flash("already generating " .. modes.NAMES[existing.mode] .. "; cancel that first", "warn", 4)
            end
            local n = running_jobs()
            return ui.show(existing, n - 1)
        end
        existing:cancel()
    end

    local work = plan.work
    local track_lang = modes.has_speech(work) and ctx.audio.track_lang or nil
    local paths = {
        speech = modes.has_speech(work) and source_path(ctx, "speech") or nil,
        text = modes.has_text(work) and source_path(ctx, "text") or nil,
    }
    for _, file in ipairs({ store, paths.speech or store, paths.text or store }) do
        local dir = utils.split_path(file)
        if not cache.mkdirp(dir) then return ui.flash("cannot create cache directory " .. dir, "error", 6) end
    end
    cache.update_meta(ctx.key, { schema = cache.SCHEMA, title = ctx.title, path_seen = ctx.path,
        duration = ctx.duration })

    local job = Job.new({
        key = store,
        mode = mode,
        path = ctx.path,
        header = string.format("%s → %s · %s", track_lang or "auto", target, modes.NAMES[work]),
        subtitle = short(ctx.title, 48),
        on_change = ui.job_changed,
    })
    job.tmp = cache.tmp_dir(job.id)
    job.cleanup = function(j) cache.rmtree(j.tmp) end
    job.on_end = function(j)
        if jobs[store] == j then jobs[store] = nil end
        if j.state == "cancelled" then ui.flash("✕ cancelled", "warn", 2) end
        refresh_uosc()
    end
    if paths.speech then for _, st in ipairs(speech.stages_for(ctx.audio)) do job:add_stage(st[1], st[2]) end end
    if paths.text then for _, st in ipairs(ocr.stages_for(ctx.video)) do job:add_stage(st[1], st[2]) end end
    job:add_stage("translate", "translate")
    jobs[store] = job
    local n = running_jobs()
    ui.show(job, n - 1)
    refresh_uosc()

    local function is_current() return mp.get_property("path") == job.path end

    local info_json
    if ctx.ytdl_json then
        -- hand mpv's yt-dlp info to yt-dlp, so it doesn't have to look the video up again
        local f = utils.join_path(job.tmp, "info.json")
        if cache.write_file(f, ctx.ytdl_json) then info_json = f end
    end

    -- When a saved translation is being replaced, fresh source data only replaces the old data
    -- together with it, so that a failed or cancelled job loses nothing.
    local commit = {}
    local function output(name, fresh)
        if not (fresh and stored) then return paths[name] end
        local tmp = utils.join_path(job.tmp, name == "speech" and "transcript.json" or "ocr.jsonl")
        commit[tmp] = paths[name]
        return tmp
    end

    local result = {} -- name -> source
    local function finish(cues, translations, info)
        for tmp, path in pairs(commit) do
            local ok, rerr = os.rename(tmp, path)
            if not ok then return job:fail("translate", "could not write cache: " .. tostring(rerr)) end
        end
        local saved = { schema = cache.SCHEMA, mode = work, target = target, sources = {}, cues = {},
            model = info.model, glossary = info.glossary, missing = info.missing, cost = job.cost, created = os.time() }
        for name, source in pairs(result) do saved.sources[name] = source.fingerprint end
        local texts, repeats = {}, {}
        for i, c in ipairs(cues) do
            texts[c.key] = translations[c.id] or c.text
            repeats[c.key] = info.repeats and info.repeats[c.id]
            saved.cues[i] = { key = c.key, text = texts[c.key], repeats = repeats[c.key] }
        end
        local ok, werr = cache.write_json(store, saved)
        if not ok then return job:fail("translate", "could not write cache: " .. tostring(werr)) end
        local doc = show(ctx, mode, target, result, { texts = texts, repeats = repeats }, is_current())
        save_next_to_file(ctx.path, target, doc)
        job:succeed(langcodes.name(target) .. " subtitles ready" .. (is_current() and "" or " (cached)"))
    end

    local function source_done(name, source)
        if not job:alive() then return end
        result[name] = source
        if (paths.speech and not result.speech) or (paths.text and not result.text) then return end
        local cues = modes.combine(work, result)
        if #cues == 0 then
            return job:fail(paths.text and "ocr" or "transcribe",
                work == "text" and "no on-screen text found" or "no speech or on-screen text found")
        end
        local src = (result.speech or result.text).lang
        job.header = string.format("%s → %s · %s", src or "?", target, modes.NAMES[work])
        -- speech already in the target language is only sent as context, for the on-screen text
        local speech_done = result.speech ~= nil and src ~= nil and langcodes.same(src, target)
        local todo = 0
        for _, c in ipairs(cues) do
            if speech_done and not c.kind then c.done = true else todo = todo + 1 end
        end
        if todo == 0 then
            job:skip_stage("translate", "already " .. langcodes.name(target))
            return finish(cues, {}, {})
        end
        job:start("translate")
        translator.run(job, { cues = cues, src = not speech_done and src or nil, tgt = target, title = ctx.title,
            mode = work, speech_done = speech_done, opts = opts, tmp = job.tmp },
            function(terr, translations, info)
                if terr then return job:fail("translate", terr) end
                for _, c in ipairs(cues) do if c.done then translations[c.id] = c.text end end
                finish(cues, translations, info)
            end)
    end

    -- the sources run side by side; the job itself stops everything if one fails
    if paths.speech then
        local A = ctx.audio
        if A.download then A.download.info_json = info_json end
        speech.run(job, {
            input = A.input, map = A.map, duration = ctx.duration, track_lang = A.track_lang, download = A.download,
            keyterms = split_csv(opts.keyterms), opts = opts, force = plan.transcribe, tmp = job.tmp,
            paths = { transcript = output("speech", plan.transcribe) }, allow_empty = paths.text ~= nil,
        }, function(_, tr, cues) source_done("speech", speech_source(ctx, tr, cues)) end)
    end
    if paths.text and job:alive() then
        local V = ctx.video
        if V.download then V.download.info_json = info_json end
        ocr.run(job, {
            input = V.input, map = V.map, duration = ctx.duration, aspect = ctx.aspect, download = V.download,
            opts = opts, path = output("text", plan.read), force = plan.read, tmp = job.tmp,
        }, function(obs, cues) source_done("text", text_source(obs, cues)) end)
    end
end

local function cancel()
    local path = mp.get_property("path")
    local any = false
    for _, j in pairs(jobs) do
        if j:alive() and (j.path == path or path == nil) then j:cancel(); any = true end
    end
    if not any then
        local n, list = running_jobs()
        if n == 1 then list[1]:cancel(); any = true end
    end
    if not any then ui.flash("nothing to cancel", nil, 2) end
end

--- Re-render cached subtitles with the current style options (no API calls).
local function rebuild_ass(lang, mode_arg)
    local ctx, err = media_context()
    if not ctx then return ui.flash(err, "error") end
    local mode, merr = resolve_mode(ctx, mode_arg)
    if not mode then return ui.flash(merr, "error") end
    local target = resolve_target(lang)
    local plan, sources, stored = make_plan(ctx, mode, target)
    if not plan.load then return ui.flash("no " .. langcodes.name(target) .. " " .. modes.NAMES[mode] .. " subtitles saved yet", "error") end
    show(ctx, mode, target, sources, stored, true)
    ui.flash("✓ subtitles re-rendered", "ok", 2)
end

--- Copy the cached subtitle next to the video. Never replaces a different file unless asked to.
local function save(lang, overwrite, mode_arg)
    local ctx, err = media_context()
    if not ctx then return ui.flash(err, "error") end
    local mode, merr = resolve_mode(ctx, mode_arg)
    if not mode then return ui.flash(merr, "error") end
    local target = resolve_target(lang)
    local file = saved_path(ctx.path, target)
    if not file then return ui.flash("can only save next to local files", "error") end
    local plan, sources, stored = make_plan(ctx, mode, target)
    if not plan.load then return ui.flash("no " .. langcodes.name(target) .. " " .. modes.NAMES[mode] .. " subtitles saved yet", "error") end
    local doc = compose(ctx, mode, target, sources, stored)
    local _, name = utils.split_path(file)
    if not overwrite and cache.exists(file) and cache.read_file(file) ~= doc then
        return ui.flash(name .. " already exists", "error", 5)
    end
    local ok, werr = cache.write_file(file, doc)
    if not ok then return ui.flash("could not save: " .. tostring(werr), "error", 6) end
    msg.info("saved: " .. file)
    ui.flash("✓ saved " .. name, "ok", 3)
end

--- uosc integration -----------------------------------------------------------

--- Mode of the generated subtitle on screen, if any.
local function shown_mode(ctx, target)
    local file = (mp.get_property_native("current-tracks/sub") or {})["external-filename"]
    for _, mode in ipairs(modes.LIST) do
        if file and resolve_mode(ctx, mode) then
            local P = mode_paths(ctx, mode, target)
            if file == P.tr_ass or file == P.source_ass then return mode end
        end
    end
end

local function menu_state()
    local st = { running = false, running_here = false }
    local path = mp.get_property("path")
    local n, list = running_jobs()
    for _, j in ipairs(list) do
        if j.path == path then st.running_here = true end
        if j.path == path or n == 1 then st.running = true end -- same rule as cancel()
    end
    local ctx, err = media_context()
    if not ctx then st.error = err; return st end
    st.target = resolve_target("")
    st.target_name = langcodes.name(st.target)
    st.online = ctx.video ~= nil and ctx.video.download ~= nil
    st.plans = {}
    local ready, sources, stored = {}, nil, nil
    for _, mode in ipairs(modes.LIST) do
        if resolve_mode(ctx, mode) then
            local plan
            plan, sources, stored = make_plan(ctx, mode, st.target)
            st.plans[#st.plans + 1] = plan
            ready[mode] = plan.load
        end
    end
    if #st.plans == 0 then st.error = "nothing to translate here"; return st end
    st.stored = stored and stored.mode
    st.shown = shown_mode(ctx, st.target)
    -- save, style and regenerate act on what's on screen, else the default mode, else what's saved
    local default = resolve_mode(ctx, "")
    st.current = st.shown or (default and ready[default] and default) or (st.stored and ready[st.stored] and st.stored)
    st.current_ready = st.current and ready[st.current] or false
    if st.current_ready then st.regenerate = make_plan(ctx, st.current, st.target, true) end
    local file = saved_path(ctx.path, st.target)
    st.can_save = file ~= nil
    if file and st.current_ready and cache.exists(file) then
        st.saved = cache.read_file(file) == compose(ctx, st.current, st.target, sources, stored) and "same" or "different"
    end
    return st
end

local function menu_open() return mp.get_property_native("user-data/uosc/menu/type") == menu.TYPE end

local function send_menu(message)
    return mp.commandv("script-message-to", "uosc", message, utils.format_json(menu.build(menu_state())))
end

local function toggle_menu()
    if menu_open() then return mp.commandv("script-message-to", "uosc", "close-menu", menu.TYPE) end
    if not send_menu("open-menu") then ui.flash("the menu needs uosc", "error") end
end

-- Broadcast, so it's harmless when uosc isn't installed.
local function update_button()
    mp.commandv("script-message", "set-button", menu.TYPE, utils.format_json(menu.button(running_jobs() > 0)))
end

refresh_uosc = function()
    update_button()
    if menu_open() then send_menu("update-menu") end
end

mp.register_script_message("uosc-version", update_button) -- uosc loaded after us
update_button()                                           -- uosc loaded before us

mp.add_key_binding(nil, "menu", toggle_menu)
mp.register_script_message("menu", toggle_menu)
mp.register_script_message("save", function(lang, how, mode) save(lang or "", how == "overwrite", mode) end)
mp.register_script_message("toggle-progress", ui.toggle)
mp.add_key_binding(nil, "generate", function() start(false, "") end)
mp.add_key_binding(nil, "regenerate", function() start(true, "") end)
mp.add_key_binding(nil, "generate-text", function() start(false, "", "text") end)
mp.add_key_binding(nil, "generate-speech-text", function() start(false, "", "speech+text") end)
mp.add_key_binding(nil, "cancel", cancel)
mp.add_key_binding(nil, "toggle-progress", ui.toggle)
mp.register_script_message("generate", function(lang, mode) start(false, lang or "", mode) end)
mp.register_script_message("regenerate", function(lang, mode) start(true, lang or "", mode) end)
mp.register_script_message("cancel", cancel)
mp.register_script_message("rebuild-ass", function(lang, mode) rebuild_ass(lang or "", mode) end)

mp.register_event("file-loaded", function()
    if not opts.auto then return end
    local duration = mp.get_property_number("duration")
    if duration and duration < opts.min_duration then return end
    if opts.skip_if_subs_in_target then
        for _, t in ipairs(mp.get_property_native("track-list") or {}) do
            if t.type == "sub" and langcodes.same(t.lang, opts.target_lang) then
                msg.info("auto: file already has " .. opts.target_lang .. " subtitles; skipping")
                return
            end
        end
    end
    start(false, "")
end)

mp.register_event("shutdown", function()
    for _, j in pairs(jobs) do if j:alive() then j:cancel() end end
end)

cache.mkdirp(cache.root())
cache.sweep_tmp()
