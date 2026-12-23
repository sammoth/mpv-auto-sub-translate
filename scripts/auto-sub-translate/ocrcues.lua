-- Builds subtitle cues from on-screen text observations (helper/vision-ocr.swift):
-- follows each piece of text across frames, votes on its best reading, drops
-- clutter, and tells burned-in captions from signs. Pure module (no mp.*).
local tu = require "textutil"

local M = {}

M.defaults = {
    min_conf = 0.3,           -- ignore single readings below this
    max_gap = 1.25,           -- text may go unread this long (s) and still be the same cue
    min_similarity = 0.6,     -- two readings this alike are the same text
    caption_min_duration = 0.4,
    sign_min_duration = 1.0,
    sign_min_height = 0.03,   -- of the picture height; smaller scene text is clutter
    watermark_min = 60,       -- text on screen at least this long in total (s) ...
    watermark_share = 0.25,   -- ... and for this share of the video is a logo, not a cue
}

-- Letters and digits only, lower case: what readings are compared by.
local function key_chars(text)
    local out = {}
    for _, c in ipairs(tu.chars(text:lower())) do
        if not c:match("^[%s%p%c]$") and not tu.is_punct(c) then out[#out + 1] = c end
    end
    return out
end

local function distance(a, b)
    local prev, cur = {}, {}
    for j = 0, #b do prev[j] = j end
    for i = 1, #a do
        cur[0] = i
        for j = 1, #b do
            local d = prev[j - 1] + (a[i] == b[j] and 0 or 1)
            if prev[j] + 1 < d then d = prev[j] + 1 end
            if cur[j - 1] + 1 < d then d = cur[j - 1] + 1 end
            cur[j] = d
        end
        prev, cur = cur, prev
    end
    return prev[#b]
end

local function similarity_keys(a, b)
    local n = math.max(#a, #b)
    if n == 0 then return 1 end
    if math.min(#a, #b) / n < 0.3 then return 0 end
    return 1 - distance(a, b) / n
end

--- 0..1 similarity of two readings, ignoring case, spaces and punctuation.
function M.similarity(a, b)
    if a == b then return 1 end
    return similarity_keys(key_chars(a), key_chars(b))
end

local function join(a, b) return a .. (tu.join_tight(a, b) and "" or " ") .. b end

local function union(a, b)
    local x, y = math.min(a.x, b.x), math.min(a.y, b.y)
    return { x = x, y = y, w = math.max(a.x + a.w, b.x + b.w) - x, h = math.max(a.y + a.h, b.y + b.h) - y }
end

-- One sample's raw lines -> { text, conf, box }, with pieces of one row joined.
local function sample_lines(raw, aspect, o)
    local lines = {}
    for _, l in ipairs(raw) do
        if l[2] >= o.min_conf and tu.trim(l[1]) ~= "" then
            lines[#lines + 1] = { text = tu.trim(l[1]), conf = l[2], box = { x = l[3], y = l[4], w = l[5], h = l[6] } }
        end
    end
    table.sort(lines, function(a, b)
        if a.box.x ~= b.box.x then return a.box.x < b.box.x end
        return a.box.y < b.box.y
    end)
    local out = {}
    for _, l in ipairs(lines) do
        local into
        for _, p in ipairs(out) do
            local a, b = p.box, l.box
            local gap = (b.x - (a.x + a.w)) * aspect -- in picture heights, like h
            local h = math.min(a.h, b.h)
            if math.abs((a.y + a.h / 2) - (b.y + b.h / 2)) < h * 0.3 and math.max(a.h, b.h) < h * 1.5
                and gap > -h * 0.5 and gap < h * 4 then into = p end
        end
        if into then
            into.text, into.conf = join(into.text, l.text), math.min(into.conf, l.conf)
            into.box = union(into.box, l.box)
        else
            out[#out + 1] = l
        end
    end
    return out
end

local function centre(b) return b.x + b.w / 2, b.y + b.h / 2 end

local function median(t)
    table.sort(t)
    return t[math.floor(#t / 2) + 1]
end

-- Follow text across samples.
local function track(samples, aspect, o)
    local active, finished = {}, {}
    for i, s in ipairs(samples) do
        for k = #active, 1, -1 do
            if s.t - active[k].last > o.max_gap then
                finished[#finished + 1] = table.remove(active, k)
            end
        end
        local prev_t = samples[i - 1] and samples[i - 1].t or s.t
        local next_t = samples[i + 1] and samples[i + 1].t or s.t
        local taken = {}
        for _, l in ipairs(sample_lines(s.l, aspect, o)) do
            local keys = key_chars(l.text)
            if #keys > 0 then
                local cx, cy = centre(l.box)
                local best, best_sim
                for _, t in ipairs(active) do
                    local tx, ty = centre(t.box)
                    if not taken[t] and math.abs(ty - cy) < 0.08 and math.abs(tx - cx) < 0.15 then
                        local sim = math.max(l.text == t.text and 1 or similarity_keys(keys, t.keys),
                            similarity_keys(keys, t.top_keys))
                        if sim >= o.min_similarity and (not best or sim > best_sim) then best, best_sim = t, sim end
                    end
                end
                if not best then
                    best = { first = s.t, start = (prev_t + s.t) / 2, n = 0, readings = {}, xs = {}, ys = {}, top_score = 0 }
                    active[#active + 1] = best
                end
                taken[best] = true
                local r = best.readings[l.text]
                if not r then r = { score = 0, boxes = {} }; best.readings[l.text] = r end
                -- longer readings win ties: OCR loses characters more often than it invents them
                r.score = r.score + l.conf * (1 + #keys * 0.02)
                r.boxes[#r.boxes + 1] = l.box
                if r.score > best.top_score then best.top, best.top_score, best.top_keys = l.text, r.score, keys end
                best.text, best.keys, best.box = l.text, keys, l.box
                best.last, best.end_ = s.t, (s.t + next_t) / 2
                best.n = best.n + 1
                best.conf = math.max(best.conf or 0, l.conf)
                best.xs[best.n], best.ys[best.n] = cx, cy
            end
        end
    end
    for _, t in ipairs(active) do finished[#finished + 1] = t end
    for _, t in ipairs(finished) do
        local boxes = t.readings[t.top].boxes
        local function mid(k)
            local v = {}
            for i, b in ipairs(boxes) do v[i] = b[k] end
            return median(v)
        end
        t.box = { x = mid("x"), y = mid("y"), w = mid("w"), h = mid("h") }
        local mx, my, still = median({ unpack(t.xs) }), median({ unpack(t.ys) }), 0
        for i = 1, t.n do
            -- a caption's centre can shift when an end of it is misread, its height can't
            if math.abs(t.ys[i] - my) < 0.015 and math.abs(t.xs[i] - mx) < 0.08 then still = still + 1 end
        end
        t.static = still / t.n >= 0.8
    end
    return finished
end

local function letters(text)
    local n = 0
    for _, c in ipairs(key_chars(text)) do if not c:match("^%d$") then n = n + 1 end end
    return n
end

local function is_caption(t)
    local cx, cy = centre(t.box)
    return t.static and math.abs(cx - 0.5) < 0.08 and cy > 0.7 and t.box.h < 0.12
end

--- samples: { { t, l = { {text, conf, x, y, w, h}, ... } }, ... } ordered by time.
-- ctx: { aspect, duration, + overrides of M.defaults }
-- Returns cues { id, start, end_, text, kind = "caption"|"sign", box = {x,y,w,h} } ordered by time.
function M.build(samples, ctx)
    local o = setmetatable(ctx or {}, { __index = M.defaults })
    local aspect = o.aspect or 16 / 9
    local duration = o.duration or (#samples > 0 and samples[#samples].t) or 0
    local tracks = track(samples, aspect, o)

    -- logos: the same text in the same place for much of the video, even if interrupted
    local totals = {}
    local function place(t)
        local cx, cy = centre(t.box)
        return string.format("%s|%d|%d", table.concat(key_chars(t.top)), math.floor(cx * 10 + 0.5), math.floor(cy * 10 + 0.5))
    end
    for _, t in ipairs(tracks) do totals[place(t)] = (totals[place(t)] or 0) + t.end_ - t.start end

    local kept = {}
    for _, t in ipairs(tracks) do
        local caption = is_caption(t)
        local length, total = t.last - t.first, totals[place(t)]
        local ok = t.n >= 3 and t.conf >= 0.5 and letters(t.top) >= 2
            and not (total >= o.watermark_min and total >= duration * o.watermark_share)
        if caption then ok = ok and length >= o.caption_min_duration
        else ok = ok and length >= o.sign_min_duration and t.box.h >= o.sign_min_height end
        if ok then
            kept[#kept + 1] = { start = t.start, end_ = t.end_, text = t.top, kind = caption and "caption" or "sign",
                box = t.box, line_h = t.box.h }
        end
    end

    -- lines of one block: shown together, stacked, similar size
    table.sort(kept, function(a, b)
        if a.box.y ~= b.box.y then return a.box.y < b.box.y end
        return a.start < b.start
    end)
    local cues = {}
    for _, c in ipairs(kept) do
        local into
        for _, p in ipairs(cues) do
            local overlap = math.min(p.end_, c.end_) - math.max(p.start, c.start)
            local span = math.max(p.end_ - p.start, c.end_ - c.start)
            local h = math.min(p.line_h, c.line_h)
            local xo = math.min(p.box.x + p.box.w, c.box.x + c.box.w) - math.max(p.box.x, c.box.x)
            local gap = c.box.y - (p.box.y + p.box.h)
            if p.kind == c.kind and overlap > span * 0.7 and math.max(p.line_h, c.line_h) < h * 1.6
                and gap > -h * 0.5 and gap < h and xo > math.min(p.box.w, c.box.w) * 0.5 then into = p; break end
        end
        if into then
            into.text = into.text .. "\n" .. c.text
            into.box = union(into.box, c.box)
            into.start, into.end_ = math.min(into.start, c.start), math.max(into.end_, c.end_)
        else
            cues[#cues + 1] = c
        end
    end
    table.sort(cues, function(a, b)
        if a.start ~= b.start then return a.start < b.start end
        return a.box.y < b.box.y
    end)
    for i, c in ipairs(cues) do c.id, c.line_h = i, nil end
    return cues
end

--- Parse helper output (JSON lines). Returns samples, footer (nil if incomplete).
function M.parse(doc, parse_json)
    local samples, footer = {}, nil
    for line in (doc or ""):gmatch("[^\n]+") do
        local o = parse_json(line)
        if type(o) == "table" then
            if o.done then footer = o elseif o.t and type(o.l) == "table" then samples[#samples + 1] = o end
        end
    end
    return samples, footer
end

return M
