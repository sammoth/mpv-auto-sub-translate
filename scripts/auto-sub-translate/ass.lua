-- ASS subtitle writer with per-speaker pastel styles. Pure module (no mp.*).
local tu = require "textutil"

local M = {}

-- Sizes are in PlayResY-1080 pixels; colours are ASS &HAABBGGRR strings.
M.defaults = {
    font = "sans-serif",
    font_size = 54,          -- at PlayResY 1080
    bold = false,
    italic = false,
    outline = 2.6,
    shadow = 1,
    outline_color = "&H00101010",
    back_color = "&H80000000",
    primary = "&H00FFFFFF",  -- colour for cues without a speaker
    border_style = 1,        -- 1 outline+shadow, 3 opaque box, 4 background box (libass)
    spacing = 0,
    margin_h = 29,
    margin_v = 55,
    play_res_x = 1920,       -- matched to video aspect ratio so libass borders scale uniformly
    blur = 0,
    speaker_colors = true,
    lightness = 0.82,
    saturation = 0.70,
    hue_offset = 200,
    line_chars = 42,
    nospace = false,         -- target language written without spaces (CJK etc.)
    caption_position = "above", -- translations of burned-in captions: "above" them or "cover" them
    title = nil,
}

local GOLDEN_ANGLE = 137.50776405

local function hsl_to_rgb(h, s, l)
    h = (h % 360) / 360
    local function f(p, q, t)
        if t < 0 then t = t + 1 end
        if t > 1 then t = t - 1 end
        if t < 1 / 6 then return p + (q - p) * 6 * t end
        if t < 1 / 2 then return q end
        if t < 2 / 3 then return p + (q - p) * (2 / 3 - t) * 6 end
        return p
    end
    local q = l < 0.5 and l * (1 + s) or l + s - l * s
    local p = 2 * l - q
    return f(p, q, h + 1 / 3), f(p, q, h), f(p, q, h - 1 / 3)
end

--- Pastel colour for speaker n as {r,g,b} 0..255.
function M.speaker_rgb(n, o)
    o = o or M.defaults
    local r, g, b = hsl_to_rgb((o.hue_offset or 200) + n * GOLDEN_ANGLE, o.saturation or 0.7, o.lightness or 0.82)
    local function c(x) return math.floor(x * 255 + 0.5) end
    return { c(r), c(g), c(b) }
end

--- ASS colour string &HAABBGGRR from {r,g,b}.
function M.ass_color(rgb, alpha)
    return string.format("&H%02X%02X%02X%02X", alpha or 0, rgb[3], rgb[2], rgb[1])
end

function M.timestamp(t, round_up)
    if t < 0 then t = 0 end
    local cs = round_up and math.ceil(t * 100 - 1e-6) or math.floor(t * 100 + 1e-6)
    local h = math.floor(cs / 360000)
    local m = math.floor(cs / 6000) % 60
    local s = math.floor(cs / 100) % 60
    return string.format("%d:%02d:%02d.%02d", h, m, s, cs % 100)
end

function M.escape(text)
    text = text:gsub("\\", "＼")
    text = text:gsub("{", "\\{"):gsub("}", "\\}")
    text = text:gsub("\r\n", "\n"):gsub("\n", "\\N")
    return text
end

--- Wrap text into balanced lines of about line_chars (in Latin-width units; CJK
-- counts double). Existing newlines are kept.
function M.wrap(text, line_chars, nospace)
    line_chars = line_chars or 42
    if text:find("\n") then return text end
    local total = tu.width(text)
    if total <= line_chars then return text end
    if not nospace and tu.mostly_nospace(text) then nospace = true end
    local nlines = math.ceil(total / line_chars)
    local target = total / nlines
    local lines, cur, curlen = {}, {}, 0
    if nospace then
        local cs = tu.chars(text)
        local i = 1
        while i <= #cs do
            cur[#cur + 1] = cs[i]; curlen = curlen + tu.width(cs[i])
            local remaining_lines = nlines - #lines
            if remaining_lines > 1 and curlen >= target then
                -- prefer breaking right after punctuation within a few chars
                local brk = i
                for j = i, math.min(#cs - 1, i + 3) do
                    if tu.is_punct(cs[j]) then brk = j; break end
                end
                for j = i + 1, brk do cur[#cur + 1] = cs[j] end
                -- don't start the next line with closing punctuation
                while brk < #cs and tu.is_punct(cs[brk + 1]) do brk = brk + 1; cur[#cur + 1] = cs[brk] end
                i = brk
                lines[#lines + 1] = table.concat(cur); cur, curlen = {}, 0
            end
            i = i + 1
        end
        if #cur > 0 then lines[#lines + 1] = table.concat(cur) end
        return table.concat(lines, "\n")
    end
    local words = {}
    for w in text:gmatch("%S+") do words[#words + 1] = w end
    for _, w in ipairs(words) do
        local wl = tu.width(w)
        local add = curlen == 0 and wl or curlen + 1 + wl
        if curlen > 0 and (nlines - #lines) > 1 and add > target and
            -- break before this word if that lands closer to the target
            math.abs(curlen - target) <= math.abs(add - target) then
            lines[#lines + 1] = table.concat(cur, " "); cur, curlen = {}, 0
            add = wl
        end
        cur[#cur + 1] = w; curlen = add
    end
    if #cur > 0 then lines[#lines + 1] = table.concat(cur, " ") end
    return table.concat(lines, "\n")
end

local STYLE_FORMAT = "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, " ..
    "BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, " ..
    "Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding"

local function style_line(name, o, primary, extra)
    extra = extra or {}
    local function num(x) return (string.format("%.2f", x):gsub("0+$", ""):gsub("%.$", "")) end
    local italic = extra.italic
    if italic == nil then italic = o.italic end
    local margin_h = math.floor((extra.margin_h or o.margin_h) + 0.5)
    return string.format("Style: %s,%s,%s,%s,%s,%s,%s,%d,%d,0,0,100,100,%s,0,%d,%s,%s,%d,%d,%d,%d,1",
        name, (tostring(o.font):gsub(",", " ")), num(extra.size or o.font_size), primary, primary,
        o.outline_color, o.back_color, o.bold and -1 or 0, italic and -1 or 0, num(o.spacing),
        o.border_style, num(o.outline), num(o.shadow), extra.align or 2,
        margin_h, margin_h, math.floor((extra.margin_v or o.margin_v) + 0.5))
end

local STYLE_KEYS = { "font", "font_size", "bold", "italic", "outline", "shadow", "outline_color", "back_color",
    "primary", "border_style", "spacing", "margin_h", "margin_v", "play_res_x", "blur", "speaker_colors",
    "lightness", "saturation", "hue_offset", "wrap2", "caption_position", "ocr2" }

--- Short string identifying the visual style; stored in the file so stale renders can be detected.
function M.style_signature(o)
    local opts = {}
    for k, v in pairs(M.defaults) do opts[k] = v end
    for k, v in pairs(o or {}) do opts[k] = v end
    local parts = {}
    for _, k in ipairs(STYLE_KEYS) do parts[#parts + 1] = k .. "=" .. tostring(opts[k]) end
    return require("hash").fnv64(table.concat(parts, ";"))
end

--- Signature stored in an existing ASS document (or nil).
function M.read_signature(doc)
    return doc and doc:match("; style: (%x+)")
end

--- Render cues to an ASS document.
-- cues: { start, end_, text, speaker?, kind? ("dialogue"|"sign"|"caption"), pos? {x,y} 0..1,
--         box? {x,y,w,h} 0..1: where the original text is in the picture }
function M.render(cues, o)
    local opts = {}
    for k, v in pairs(M.defaults) do opts[k] = v end
    for k, v in pairs(o or {}) do opts[k] = v end

    local speakers, maxs = {}, -1
    if opts.speaker_colors then
        for _, c in ipairs(cues) do
            if c.speaker ~= nil and (c.kind == nil or c.kind == "dialogue") then
                speakers[c.speaker] = true
                if c.speaker > maxs then maxs = c.speaker end
            end
        end
    end

    local play_res_x = math.max(1, math.floor((opts.play_res_x or 1920) + 0.5))
    local out = {
        "[Script Info]",
        "; Generated by auto-sub-translate",
        "; style: " .. M.style_signature(opts),
        "Title: " .. ((opts.title or "auto-sub-translate"):gsub("[\r\n]", " ")),
        "ScriptType: v4.00+",
        "PlayResX: " .. play_res_x,
        "PlayResY: 1080",
        "WrapStyle: 0",
        "ScaledBorderAndShadow: yes",
        "",
        "[V4+ Styles]",
        STYLE_FORMAT,
        style_line("Default", opts, opts.primary),
        style_line("Sign", opts, opts.primary,
            { italic = true, size = opts.font_size * 0.8, align = 8, margin_v = opts.margin_v * 0.75 }),
    }
    for n = 0, maxs do
        if speakers[n] then
            out[#out + 1] = style_line("S" .. n, opts, M.ass_color(M.speaker_rgb(n, opts)))
        end
    end
    out[#out + 1] = ""
    out[#out + 1] = "[Events]"
    out[#out + 1] = "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"

    local blur = (opts.blur or 0) > 0 and string.format("{\\blur%.2f}", opts.blur) or ""
    -- Space-separated text is left to libass's smart wrapping (WrapStyle 0), exactly like
    -- mpv's own text subtitles. Text without spaces (CJK, Thai...) may not be breakable by
    -- libass, so wrap it here to the width available at this font size (wide glyph ≈ 1 em).
    local avail_units = math.max(12, math.floor((play_res_x - 2 * opts.margin_h) / opts.font_size * 2 * 0.9))
    local function layout(text)
        if opts.nospace or tu.mostly_nospace(text) then return M.wrap(text, avail_units, true) end
        return text
    end

    -- Estimated size of rendered text (a Latin letter is about half an em wide).
    local function text_size(text, size)
        local avail, widest, lines = play_res_x - 2 * opts.margin_h, 0, 0
        for line in (text .. "\n"):gmatch("(.-)\n") do
            local w = tu.width(line) * size * 0.5
            widest, lines = math.max(widest, math.min(w, avail)), lines + math.max(1, math.ceil(w / avail))
        end
        return widest, lines * size
    end
    -- Place a translation next to (or over) the text it translates.
    local function place(c, text)
        local b, size = c.box, opts.font_size * (c.kind == "sign" and 0.8 or 1)
        -- keep it inside the picture
        local half = math.min(play_res_x / 2, text_size(text, size) / 2 + opts.margin_h)
        local x = math.max(half, math.min(play_res_x - half, (b.x + b.w / 2) * play_res_x))
        local top, bottom = b.y * 1080, (b.y + b.h) * 1080
        local y, align
        if c.kind == "caption" and opts.caption_position == "cover" then
            y, align = (top + bottom) / 2, 5
        elseif (c.kind == "caption" and top > size * 2.5) or bottom > 1080 * 0.8 then
            y, align = top - 6, 2
        else
            y, align = bottom + 6, 8
        end
        return string.format("{\\an%d\\pos(%d,%d)}", align, math.floor(x + 0.5), math.floor(y + 0.5))
    end
    -- Opaque rectangle over the original caption, large enough for the translation as well.
    local function cover(c, text)
        local b, pad = c.box, 10
        local w, h = text_size(text, opts.font_size)
        local cx, cy = (b.x + b.w / 2) * play_res_x, (b.y + b.h / 2) * 1080
        w, h = math.max(w, b.w * play_res_x) / 2 + 2 * pad, math.max(h, b.h * 1080) / 2 + pad
        local x1, x2, y1, y2 = cx - w, cx + w, cy - h, cy + h
        return string.format("{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H101010&\\p1}m %.0f %.0f l %.0f %.0f %.0f %.0f %.0f %.0f{\\p0}",
            x1, y1, x2, y1, x2, y2, x1, y2)
    end

    -- Speech shown together with a burned-in caption goes above the caption and its translation.
    local captions = {}
    for _, c in ipairs(cues) do if c.kind == "caption" and c.box then captions[#captions + 1] = c end end
    local first = 1
    local function lift(c)
        local y
        while captions[first] and captions[first].end_ <= c.start - 60 do first = first + 1 end
        for i = first, #captions do
            local p = captions[i]
            if p.start >= c.end_ then break end
            if p.end_ > c.start then
                local _, h = text_size(layout(p.text or ""), opts.font_size)
                local top = p.box.y * 1080
                if tu.trim(p.text or "") == "" then h = 0 end
                if opts.caption_position == "cover" then top = math.min(top, (p.box.y + p.box.h / 2) * 1080 - h / 2) - 16
                else top = top - 6 - h - (h > 0 and 6 or 0) end
                y = math.min(y or top, top)
            end
        end
        return y and y > opts.font_size and string.format("{\\an2\\pos(%d,%d)}", math.floor(play_res_x / 2 + 0.5), math.floor(y + 0.5)) or ""
    end

    for _, c in ipairs(cues) do
        local text = c.text or ""
        if tu.trim(text) ~= "" then
            local style, prefix = "Default", blur
            if c.kind == "sign" or c.kind == "caption" then
                style = c.kind == "sign" and "Sign" or "Default"
                if c.box then
                    prefix = blur .. place(c, text)
                    if c.kind == "caption" and opts.caption_position == "cover" then
                        out[#out + 1] = string.format("Dialogue: 0,%s,%s,Default,,0,0,0,,%s",
                            M.timestamp(c.start), M.timestamp(c.end_, true), cover(c, layout(text)))
                    end
                elseif c.pos then
                    prefix = blur .. string.format("{\\an5\\pos(%d,%d)}", math.floor(c.pos.x * play_res_x + 0.5),
                        math.floor(c.pos.y * 1080 + 0.5))
                end
            else
                if c.speaker ~= nil and speakers[c.speaker] then style = "S" .. c.speaker end
                if #captions > 0 then prefix = blur .. lift(c) end
            end
            out[#out + 1] = string.format("Dialogue: 1,%s,%s,%s,,0,0,0,,%s%s",
                M.timestamp(c.start), M.timestamp(c.end_, true), style, prefix,
                M.escape(layout(text)))
        end
    end
    return table.concat(out, "\n") .. "\n"
end

return M
