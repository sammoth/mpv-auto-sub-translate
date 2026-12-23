-- auto-sub-translate: transcribe the current audio track with MAI-Transcribe
-- (via OpenRouter), then translate it with an LLM into a styled ASS subtitle.
--
-- Commands (bind in input.conf):
--   script-binding auto_sub_translate/generate      load cached subs or generate them
--   script-binding auto_sub_translate/regenerate    generate from scratch, overwrite cache
--   script-binding auto_sub_translate/cancel
--   script-binding auto_sub_translate/toggle-progress
--   script-message-to auto_sub_translate generate <lang>     (also regenerate <lang>)
--   script-message-to auto_sub_translate rebuild-ass [<lang>] re-render cached subs with current style options
--   script-message-to auto_sub_translate save [<lang>] [overwrite]  save cached subs next to the video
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
local cache = require "cache"
local ass = require "ass"
local segment = require "segment"
local langcodes = require "langcodes"
local openrouter = require "openrouter"
local speech = require "sources.speech"
local translator = require "translator"
local ytdl = require "ytdl"

local opts = {
    auto = false,
    target_lang = "en",
    transcribe_model = "microsoft/mai-transcribe-2.5",
    translate_model = "google/gemini-4-hydrogen",
    translate_reasoning = "low",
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
    }
    if opts.ass_font ~= "" then s.font = opts.ass_font end
    if opts.ass_font_size > 0 then s.font_size = opts.ass_font_size * k end
    if opts.ass_outline >= 0 then s.outline = opts.ass_outline * k end
    if opts.ass_bold == "yes" then s.bold = true elseif opts.ass_bold == "no" then s.bold = false end
    return s
end

--- Information about what is playing now.
local function media_context()
    local path = mp.get_property("path")
    if not path or path == "" then return nil, "nothing is playing" end
    local track = mp.get_property_native("current-tracks/audio")
    if not track then return nil, "no audio track selected" end
    local input = mp.get_property("stream-open-filename") or path
    local map
    if track.external and track["external-filename"] then
        input = track["external-filename"]
        map = "0:a:0"
    elseif track["ff-index"] then
        map = "0:" .. track["ff-index"]
    else
        map = "0:a:0"
    end
    local t = { id = track.id, ff_index = track["ff-index"], lang = track.lang,
        external = track.external and track["external-filename"] or nil }
    local duration = mp.get_property_number("duration")
    if duration and duration <= 0 then duration = nil end
    local ctx = {
        path = path,
        key = cache.media_key(path),
        title = mp.get_property("media-title") or path,
        input = input,
        map = map,
        duration = duration,
        aspect = video_aspect(),
        track = t,
        track_lang = langcodes.to_iso1(track.lang),
    }

    -- Sources mpv opened through yt-dlp (YouTube etc.): let yt-dlp fetch the selected
    -- audio format. Also covers EDL streams when ytdl_hook's info isn't available.
    local is_url = path:match("^%a[%w+.-]*://") ~= nil
    local info, raw = nil, nil
    if is_url then info, raw = ytdl.detect(path) end
    if info or (is_url and input:match("^edl://") and not track.external) then
        if ytdl.is_live(info) then return nil, "live streams aren't supported" end
        local fmt = ytdl.pick_format(info, track.title)
        ctx.key = ytdl.cache_key(info) or ctx.key
        ctx.track_lang = langcodes.to_iso1(fmt and fmt.language) or ctx.track_lang
        ctx.duration = (info and tonumber(info.duration)) or ctx.duration
        ctx.input, ctx.map = nil, nil
        ctx.source_id = "speech-yt-" .. (ctx.track_lang or (fmt and ("f" .. fmt.format_id:gsub("[^%w_-]", "_"))) or "und")
        ctx.download = {
            ytdl = ytdl.executable(opts.ytdl_path),
            url = path,
            format = fmt and fmt.format_id or "ba/b",
            raw_json = raw,
            size = fmt and tonumber(fmt.filesize or fmt.filesize_approx) or nil,
            raw_args = ytdl.raw_option_args(mp.get_property_native("ytdl-raw-options")),
        }
    elseif input:match("^edl://") then
        return nil, "unsupported source (EDL)"
    end
    ctx.source_id = ctx.source_id or speech.source_id(t)
    return ctx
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

local function sub_title(lang, transcript)
    return string.format("%s %s(auto)", langcodes.name(lang), transcript and "transcript " or "")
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

--- Re-render the cached subtitle files with the current style and (re)load them,
-- without any API calls. Returns false if nothing is cached.
local function rerender(ctx, target, P)
    local tr = cache.read_json(P.transcript)
    if type(tr) ~= "table" or type(tr.words) ~= "table" then return false end
    local cues = segment.build_cues(tr)
    local src = langcodes.to_iso1(tr.language) or ctx.track_lang
    local src_doc = ass.render(cues, ass_opts(src, ctx.title .. " — transcript", ctx.aspect))
    cache.write_file(P.source_ass, src_doc)
    remove_sub_track(P.source_ass)
    local trj = cache.read_json(P.tr_json)
    if type(trj) == "table" and type(trj.cues) == "table" then
        local map = {}
        for _, c in ipairs(trj.cues) do map[c.id] = c.text end
        local tcues = {}
        for i, c in ipairs(cues) do
            tcues[i] = { id = c.id, start = c.start, end_ = c.end_, speaker = c.speaker, text = map[c.id] or c.text }
        end
        cache.write_file(P.tr_ass, ass.render(tcues, ass_opts(target, ctx.title, ctx.aspect)))
        remove_sub_track(P.tr_ass)
        load_sub(P.source_ass, "auto", sub_title(src, true), langcodes.to_iso2(src))
        load_sub(P.tr_ass, "select", sub_title(target), langcodes.to_iso2(target))
    elseif type(trj) == "table" and trj.same_language then
        cache.write_file(P.tr_ass, src_doc)
        remove_sub_track(P.tr_ass)
        load_sub(P.tr_ass, "select", sub_title(target), langcodes.to_iso2(target))
    else
        load_sub(P.source_ass, "select", sub_title(src, true), langcodes.to_iso2(src))
    end
    return true
end

local function start(force, lang)
    local ctx, err = media_context()
    if not ctx then return ui.flash(err, "error") end
    local target = resolve_target(lang)
    local source_id = ctx.source_id
    local P = cache.paths(ctx.key, source_id, target)
    local jkey = table.concat({ ctx.key, source_id, target }, "|")

    local existing = jobs[jkey]
    if existing and existing:alive() then
        if not force then
            local n = running_jobs()
            return ui.show(existing, n - 1)
        end
        existing:cancel()
    end

    if not force and cache.schema_ok(ctx.key) and cache.exists(P.tr_ass) then
        -- re-render if the subtitle style (mpv sub-* options / ass_* options) changed since caching
        local head = (cache.read_file(P.tr_ass) or ""):sub(1, 300)
        if ass.read_signature(head) ~= ass.style_signature(ass_opts(target, nil, ctx.aspect)) and rerender(ctx, target, P) then
            msg.info("loaded from cache: " .. P.tr_ass .. " (re-rendered with current style)")
            return ui.flash("✓ " .. langcodes.name(target) .. " subtitles loaded from cache", "ok", 3)
        end
        if cache.exists(P.source_ass) and P.source_ass ~= P.tr_ass then
            local meta = cache.read_json(P.tr_json) or {}
            if not meta.same_language then
                load_sub(P.source_ass, "auto", sub_title(meta.source_lang or ctx.track_lang, true),
                    langcodes.to_iso2(meta.source_lang or ctx.track_lang))
            end
        end
        load_sub(P.tr_ass, "select", sub_title(target), langcodes.to_iso2(target))
        msg.info("loaded from cache: " .. P.tr_ass)
        return ui.flash("✓ " .. langcodes.name(target) .. " subtitles loaded from cache", "ok", 3)
    end

    if not cache.mkdirp(P.dir) then return ui.flash("cannot create cache directory " .. P.dir, "error", 6) end
    if force then
        remove_sub_track(P.tr_ass)
        remove_sub_track(P.source_ass)
    end
    cache.update_meta(ctx.key, { schema = cache.SCHEMA, title = ctx.title, path_seen = ctx.path,
        duration = ctx.duration })

    local job = Job.new({
        key = jkey,
        path = ctx.path,
        header = string.format("%s → %s", ctx.track_lang or "auto", target),
        subtitle = short(ctx.title, 48),
        on_change = ui.job_changed,
    })
    job.tmp = cache.tmp_dir(job.id)
    job.cleanup = function(j) cache.rmtree(j.tmp) end
    job.on_end = function(j)
        if jobs[jkey] == j then jobs[jkey] = nil end
        if j.state == "cancelled" then ui.flash("✕ cancelled", "warn", 2) end
        refresh_uosc()
    end
    for _, s in ipairs(speech.stages_for(ctx)) do job:add_stage(s[1], s[2]) end
    job:add_stage("translate", "translate")
    jobs[jkey] = job
    local n = running_jobs()
    ui.show(job, n - 1)
    refresh_uosc()

    local function is_current() return mp.get_property("path") == job.path end

    if ctx.download and ctx.download.raw_json then
        -- hand mpv's yt-dlp info to yt-dlp, so it doesn't have to look the video up again
        local f = require("mp.utils").join_path(job.tmp, "info.json")
        if cache.write_file(f, ctx.download.raw_json) then ctx.download.info_json = f end
    end

    speech.run(job, {
        input = ctx.input, map = ctx.map, duration = ctx.duration, track_lang = ctx.track_lang,
        download = ctx.download,
        keyterms = split_csv(opts.keyterms), opts = opts, paths = P, force = force, tmp = job.tmp,
    }, function(_, tr, cues)
        if not job:alive() then return end
        local src = langcodes.to_iso1(tr.language) or ctx.track_lang
        job.header = string.format("%s → %s", src or "?", target)
        local src_doc = ass.render(cues, ass_opts(src, ctx.title .. " — transcript", ctx.aspect))
        cache.write_file(P.source_ass, src_doc)
        local same = src ~= nil and langcodes.same(src, target)
        if is_current() then
            if force then remove_sub_track(P.source_ass) end
            load_sub(P.source_ass, same and "select" or "auto", sub_title(src, true), langcodes.to_iso2(src))
        end
        if same then
            job:skip_stage("translate", "already " .. langcodes.name(target))
            cache.write_json(P.tr_json, { schema = cache.SCHEMA, same_language = true, source_lang = src,
                created = os.time() })
            cache.write_file(P.tr_ass, src_doc)
            save_next_to_file(ctx.path, target, src_doc)
            return job:succeed(langcodes.name(target) .. " subtitles ready")
        end

        job:start("translate")
        translator.run(job, { cues = cues, src = src, tgt = target, title = ctx.title, opts = opts, tmp = job.tmp },
            function(terr, translations, info)
                if terr then return job:fail("translate", terr) end
                local tcues, stored = {}, {}
                for i, c in ipairs(cues) do
                    local text = translations[c.id] or c.text
                    tcues[i] = { id = c.id, start = c.start, end_ = c.end_, speaker = c.speaker, text = text }
                    stored[i] = { id = c.id, text = text }
                end
                local doc = ass.render(tcues, ass_opts(target, ctx.title, ctx.aspect))
                cache.write_json(P.tr_json, { schema = cache.SCHEMA, source_lang = src, target = target,
                    model = info.model, glossary = info.glossary, missing = info.missing, cues = stored,
                    cost = job.cost, created = os.time() })
                cache.write_file(P.tr_ass, doc)
                save_next_to_file(ctx.path, target, doc)
                if is_current() then
                    if force then remove_sub_track(P.tr_ass) end
                    load_sub(P.tr_ass, "select", sub_title(target), langcodes.to_iso2(target))
                end
                job:succeed(langcodes.name(target) .. " subtitles ready" .. (is_current() and "" or " (cached)"))
            end)
    end)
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
local function rebuild_ass(lang)
    local ctx, err = media_context()
    if not ctx then return ui.flash(err, "error") end
    local target = resolve_target(lang)
    local P = cache.paths(ctx.key, ctx.source_id, target)
    if not rerender(ctx, target, P) then return ui.flash("nothing cached for this file", "error") end
    ui.flash("✓ subtitles re-rendered", "ok", 2)
end

--- Copy the cached subtitle next to the video. Never replaces a different file unless asked to.
local function save(lang, overwrite)
    local ctx, err = media_context()
    if not ctx then return ui.flash(err, "error") end
    local target = resolve_target(lang)
    local file = saved_path(ctx.path, target)
    if not file then return ui.flash("can only save next to local files", "error") end
    local doc = cache.read_file(cache.paths(ctx.key, ctx.source_id, target).tr_ass)
    if not doc then return ui.flash("no " .. langcodes.name(target) .. " subtitles generated yet", "error") end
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

local function menu_state()
    local st = { running = false, running_here = false }
    -- st.languages = langcodes.list() -- for the hidden language list in menu.lua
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
    local usable = cache.schema_ok(ctx.key)
    local P = cache.paths(ctx.key, ctx.source_id, st.target)
    st.cached = usable and cache.exists(P.tr_ass)
    st.transcript = usable and cache.exists(P.transcript)
    -- for _, l in ipairs(st.languages) do
    --     l.cached = usable and cache.exists(cache.paths(ctx.key, ctx.source_id, l.code).tr_ass)
    -- end
    local file = saved_path(ctx.path, st.target)
    st.can_save = file ~= nil
    if file and st.cached and cache.exists(file) then
        st.saved = cache.read_file(file) == cache.read_file(P.tr_ass) and "same" or "different"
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
mp.register_script_message("save", function(lang, mode) save(lang or "", mode == "overwrite") end)
mp.register_script_message("toggle-progress", ui.toggle)
mp.add_key_binding(nil, "generate", function() start(false, "") end)
mp.add_key_binding(nil, "regenerate", function() start(true, "") end)
mp.add_key_binding(nil, "cancel", cancel)
mp.add_key_binding(nil, "toggle-progress", ui.toggle)
mp.register_script_message("generate", function(lang) start(false, lang or "") end)
mp.register_script_message("regenerate", function(lang) start(true, lang or "") end)
mp.register_script_message("cancel", cancel)
mp.register_script_message("rebuild-ass", function(lang) rebuild_ass(lang or "") end)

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
