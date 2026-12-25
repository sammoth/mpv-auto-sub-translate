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
    caption_position = "cover", -- translations of burned-in captions: "above" them or "cover" them
    advance = nil,           -- fn(char) -> width in units of the font size, or nil if unknown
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
    "lightness", "saturation", "hue_offset", "wrap2", "caption_position", "ocr3" }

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

    local avail = math.max(1, play_res_x - 2 * opts.margin_h)
    local function line_width(text, size)
        local w = 0
        for _, ch in ipairs(tu.chars(text)) do
            w = w + (opts.advance and opts.advance(ch) or tu.width(ch) * 0.5) * size + opts.spacing
        end
        return w
    end
    -- Size of rendered text, wrapped at words like libass does.
    local function text_size(text, size)
        local widest, lines, space = 0, 0, line_width(" ", size)
        for line in (text .. "\n"):gmatch("(.-)\n") do
            local n, cur, total, longest = 1, 0, 0, 0
            for word in line:gmatch("%S+") do
                local w = line_width(word, size)
                if cur > 0 and cur + space + w > avail then n, cur = n + 1, 0 end
                cur = cur + (cur > 0 and space or 0) + w
                -- a word that is too long is only broken by libass if it has no spaces to use
                if cur > avail then n, cur = n + math.ceil(cur / avail) - 1, avail end
                total, longest = total + (total > 0 and space or 0) + w, math.max(longest, w)
            end
            -- libass balances the lines, so none is much longer than the average
            widest = math.max(widest, math.min(avail, n == 1 and total or math.max(longest, total / n * 1.2)))
            lines = lines + n
        end
        return widest, lines * size
    end

    -- Placement. Everything on screen is a rectangle { x1, y1, x2, y2, start, end_, owner }.
    local GAP = 6
    local function rect(c, x, y1, w, h)
        return { x1 = x - w / 2, x2 = x + w / 2, y1 = y1, y2 = y1 + h, start = c.start, end_ = c.end_, owner = c }
    end
    -- Rectangles in list (ordered by start) shown together with c for more than a moment.
    local function during(c, list)
        local found, least = {}, math.min(0.2, (c.end_ - c.start) / 2)
        for i = list.first or 1, #list do
            local r = list[i]
            if r.start >= c.end_ then break end
            if r.start + list.longest <= c.start then list.first = i + 1
            elseif r.owner ~= c and math.min(r.end_, c.end_) - math.max(r.start, c.start) > least then
                found[#found + 1] = r
            end
        end
        return found
    end
    local function add(list, r)
        list[#list + 1] = r
        list.longest = math.max(list.longest or 0, r.end_ - r.start)
    end
    -- The first of the candidate rectangles that is free, else the one with the least in its way.
    local function choose(candidates, blockers)
        local best, least
        for _, r in ipairs(candidates) do
            local w, h = r.x2 - r.x1, r.y2 - r.y1
            local bad = w * (math.max(0, -r.y1) + math.max(0, r.y2 - 1080)) -- outside the picture
            for _, b in ipairs(blockers) do
                bad = bad + math.max(0, math.min(r.x2, b.x2) - math.max(r.x1, b.x1)) *
                    math.max(0, math.min(r.y2, b.y2) - math.max(r.y1, b.y1))
            end
            if not least or bad < least - w * h * 0.001 then best, least = r, bad end
            if bad == 0 then break end
        end
        return best, least
    end

    -- First the text in the picture: originals and the translations that go with them.
    local originals, captions, signs, placed = {}, {}, {}, {} -- placed: cue -> { prefix, cover? }
    for _, c in ipairs(cues) do
        -- the original of a caption is kept readable even if it has no translation; other text
        -- without one (logos, noise) doesn't matter
        if c.box and (c.kind == "caption" or tu.trim(c.text or "") ~= "") then
            add(originals, rect(c, (c.box.x + c.box.w / 2) * play_res_x, c.box.y * 1080, c.box.w * play_res_x, c.box.h * 1080))
        end
    end
    local function place(c)
        local mine = c.kind == "sign" and signs or captions
        local text, size = c.text or "", opts.font_size * (c.kind == "sign" and 0.8 or 1)
        if tu.trim(text) == "" then return end
        local w, h = text_size(layout(text), size)
        if not c.box then
            if c.pos then add(mine, rect(c, c.pos.x * play_res_x, c.pos.y * 1080 - h / 2, w, h)) end
            return
        end
        local b = c.box
        local half = math.min(play_res_x / 2, w / 2 + opts.margin_h) -- keep it inside the picture
        local x = math.max(half, math.min(play_res_x - half, (b.x + b.w / 2) * play_res_x))
        local top, bottom = b.y * 1080, (b.y + b.h) * 1080
        if c.kind == "caption" and opts.caption_position == "cover" then
            -- opaque rectangle over the original, large enough for the translation as well
            local y1, pad = math.max(0, math.min(1080 - h, (top + bottom - h) / 2)), 10
            local r = rect(c, x, y1, w, h)
            r.x1, r.x2 = math.min(r.x1, b.x * play_res_x) - 2 * pad, math.max(r.x2, (b.x + b.w) * play_res_x) + 2 * pad
            r.y1, r.y2 = math.min(r.y1, top) - pad, math.max(r.y2, bottom) + pad
            add(mine, r)
            placed[c] = {
                prefix = string.format("{\\an5\\pos(%d,%d)}", math.floor(x + 0.5), math.floor(y1 + h / 2 + 0.5)),
                cover = string.format("{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H101010&\\p1}m %.0f %.0f l %.0f %.0f %.0f %.0f %.0f %.0f{\\p0}",
                    r.x1, r.y1, r.x2, r.y1, r.x2, r.y2, r.x1, r.y2),
            }
            return
        end
        local above, below = rect(c, x, top - GAP - h, w, h), rect(c, x, bottom + GAP, w, h)
        local blockers = during(c, originals)
        for _, list in ipairs({ captions, signs }) do
            for _, r in ipairs(during(c, list)) do blockers[#blockers + 1] = r end
        end
        local up = c.kind == "caption" or bottom > 1080 * 0.8
        local r = choose(up and { above, below } or { below, above }, blockers)
        add(mine, r)
        placed[c] = { prefix = string.format("{\\an%d\\pos(%d,%d)}", r == above and 2 or 8, math.floor(x + 0.5),
            math.floor((r == above and r.y2 or r.y1) + 0.5)) }
    end
    -- captions first: signs have more freedom to get out of the way
    for _, c in ipairs(cues) do if c.kind == "caption" then place(c) end end
    captions.first, originals.first = nil, nil
    for _, c in ipairs(cues) do if c.kind == "sign" then place(c) end end
    local screen = {}
    for _, list in ipairs({ originals, captions, signs }) do
        for _, r in ipairs(list) do add(screen, r) end
    end
    table.sort(screen, function(p, q) return p.start < q.start end)

    -- Speech stays at the bottom if that is free. Otherwise it goes, in this order, a bit lower
    -- (between the text in the way and the edge of the picture), or up to the lowest free place.
    -- In narrow pictures, where it wraps to many lines, it is rather made a bit smaller than moved up.
    local speech = {}
    local function place_speech(c, text)
        if #screen == 0 then return "" end
        local x, normal, lowest = play_res_x / 2, 1080 - opts.margin_v, 1080 - math.min(opts.margin_v, 16)
        local blockers, others = during(c, screen), during(c, speech)
        local natural = #blockers == 0 -- libass stacks simultaneous lines itself, unless one has a \pos
        for _, r in ipairs(others) do
            blockers[#blockers + 1] = r
            if r.fixed then natural = false end
        end
        local function try(size, up)
            local w, h = text_size(text, size)
            local lower, higher = {}, {}
            for _, b in ipairs(blockers) do
                for _, y in ipairs({ b.y1 - GAP, b.y2 + GAP + h }) do
                    if y > normal and y <= lowest then lower[#lower + 1] = y
                    elseif up and y < normal and y >= h then higher[#higher + 1] = y end
                end
            end
            table.sort(lower)
            table.sort(higher, function(p, q) return p > q end)
            local candidates = { rect(c, x, normal - h, w, h) }
            for _, list in ipairs({ lower, higher }) do
                for _, y in ipairs(list) do candidates[#candidates + 1] = rect(c, x, y - h, w, h) end
            end
            local r, bad = choose(candidates, blockers)
            r.fixed = not natural and (r ~= candidates[1] or #others > 0)
            return r, bad
        end
        local r = try(opts.font_size, true)
        local resize = ""
        if r.y2 < normal - 0.5 and not natural and play_res_x < 1080 then
            for _, scale in ipairs({ 0.9, 0.8, 0.7 }) do
                local size = math.floor(opts.font_size * scale + 0.5)
                local small, bad = try(size, false)
                if bad == 0 then
                    r, resize = small, "\\fs" .. size
                    r.fixed = true
                    break
                end
            end
        end
        add(speech, r)
        return r.fixed and string.format("{\\an2\\pos(%d,%d)%s}", math.floor(x + 0.5), math.floor(r.y2 + 0.5), resize) or ""
    end

    for _, c in ipairs(cues) do
        local text = c.text or ""
        if tu.trim(text) ~= "" then
            local style, prefix = "Default", blur
            if c.kind == "sign" or c.kind == "caption" then
                style = c.kind == "sign" and "Sign" or "Default"
                if placed[c] then
                    prefix = blur .. placed[c].prefix
                    if placed[c].cover then
                        out[#out + 1] = string.format("Dialogue: 0,%s,%s,Default,,0,0,0,,%s",
                            M.timestamp(c.start), M.timestamp(c.end_, true), placed[c].cover)
                    end
                elseif c.pos then
                    prefix = blur .. string.format("{\\an5\\pos(%d,%d)}", math.floor(c.pos.x * play_res_x + 0.5),
                        math.floor(c.pos.y * 1080 + 0.5))
                end
            else
                if c.speaker ~= nil and speakers[c.speaker] then style = "S" .. c.speaker end
                prefix = blur .. place_speech(c, layout(text))
            end
            out[#out + 1] = string.format("Dialogue: 1,%s,%s,%s,,0,0,0,,%s%s",
                M.timestamp(c.start), M.timestamp(c.end_, true), style, prefix,
                M.escape(layout(text)))
        end
    end
    return table.concat(out, "\n") .. "\n"
end

return M
