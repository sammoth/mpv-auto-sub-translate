-- Compact progress panel drawn with an ASS OSD overlay. Reads only job.stages
-- and a few job fields, so new stages/sources appear automatically.
local mp = require "mp"

local M = {}

-- Virtual canvas: always 720 high, and as wide as the window's aspect ratio makes it
-- (see update_canvas), so positions and glyphs scale alike in portrait windows too.
local RES_X, RES_Y = 1280, 720
local MARGIN = 14
local SPIN = { "◐", "◓", "◑", "◒" }

-- colours given as RGB, converted to ASS BGR
local function bgr(rgb) return rgb:sub(5, 6) .. rgb:sub(3, 4) .. rgb:sub(1, 2) end
local C = {}
for k, v in pairs({
    text = "FFFFFF", dim = "9A9A9A", ok = "A8E69E", run = "8FD8FF", err = "FF8C8C", warn = "FFD37F",
    head = "FFFFFF", bar = "8FD8FF", bar_bg = "4A4A4A",
}) do C[k] = bgr(v) end

-- Approximate rendered width of a string in units of font size (monospace UI font;
-- CJK and other wide glyphs count wider). Override tags {...} are ignored.
local function text_width(s)
    s = tostring(s or ""):gsub("{[^}]*}", "")
    local w = 0
    for ch in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        local b = ch:byte(1)
        if b < 128 then w = w + 0.61
        elseif b >= 0xE3 and #ch == 3 and not ch:match("^\226") then w = w + 1.0 -- CJK etc.
        else w = w + 0.61 end
    end
    return w
end

-- Shorten a string to max font-size units, ending in "…". Override tags are kept.
local function truncate(s, max)
    if text_width(s) <= max then return s end
    local out, w, i = {}, 0, 1
    while i <= #s do
        local tag = s:match("^{[^}]*}", i)
        local ch = tag or s:match("^\\[{}]", i) or s:match("^[%z\1-\127\194-\244][\128-\191]*", i) or s:sub(i, i)
        if not tag then
            w = w + text_width((ch:gsub("^\\", "")))
            if w > max - 0.61 then break end
        end
        out[#out + 1] = ch
        i = i + #ch
    end
    return (table.concat(out):gsub("%s+$", "")) .. "…"
end

-- Break plain text into at most max_lines lines of max font-size units.
local function wrap(s, max, max_lines)
    local lines, cur = {}, ""
    for word in tostring(s or ""):gmatch("%S+") do
        local joined = cur == "" and word or (cur .. " " .. word)
        if cur == "" or #lines + 1 >= max_lines or text_width(joined) <= max then cur = joined
        else lines[#lines + 1] = cur; cur = word end
    end
    lines[#lines + 1] = cur
    return lines
end

local state = {
    opts = nil,
    overlay = nil,
    timer = nil,
    job = nil,            -- job in focus
    background = 0,       -- number of other running jobs
    hidden = false,
    flash = nil,          -- { text, color, until_t }
    linger_until = nil,   -- keep a finished job on screen until this time
}

local function esc(s)
    s = tostring(s or "")
    return (s:gsub("\\", "＼"):gsub("{", "\\{"):gsub("}", "\\}"):gsub("\n", " "))
end

local function fmt_time(t)
    t = math.max(0, math.floor(t or 0))
    if t >= 3600 then
        return string.format("%d:%02d:%02d", math.floor(t / 3600), math.floor(t / 60) % 60, t % 60)
    end
    return string.format("%d:%02d", math.floor(t / 60), t % 60)
end
M.fmt_time = fmt_time

local function bar(frac, width)
    frac = math.max(0, math.min(1, frac or 0))
    local n = math.floor(frac * width + 0.5)
    return string.format("{\\1c&H%s&}%s{\\1c&H%s&}%s", C.bar, string.rep("█", n), C.bar_bg,
        string.rep("█", width - n))
end

local LABEL_COL, DETAIL_COL = 1.3, 7.2 -- column offsets in units of font size
local PAD = 0.7                        -- panel padding, likewise
local STACK_BELOW = 40                 -- canvases narrower than this put details below the labels
local STACKED_MIN_SCALE = 0.7          -- how far the font may then shrink before text is cut off

-- Match the canvas to the window. Returns true if it is narrow enough for the stacked layout.
local function update_canvas()
    local w, h = mp.get_osd_size()
    if w and h and w > 0 and h > 0 then RES_X = math.max(1, math.floor(RES_Y * w / h + 0.5)) end
    return RES_X < STACK_BELOW * state.opts.progress_font_size
end

-- Space a row takes besides its main text, in font-size units.
local function row_extra(r)
    local right = r.right and r.right ~= "" and (text_width(r.right) + 1.2) or 0
    if r.kind == "stage" then return DETAIL_COL + right end
    if r.kind == "detail" then return LABEL_COL end
    return right
end

local function row_need(r, stacked)
    if r.kind == "sub" then
        -- in a narrow window a long title is cut off rather than shrinking everything else
        return stacked and 0 or text_width(r.left) * 0.85
    end
    return row_extra(r) + text_width(r.detail or r.left)
end

-- Widest panel content (font-size units) that can be shown on this canvas.
local function max_inner(stacked)
    local fs = state.opts.progress_font_size * (stacked and STACKED_MIN_SCALE or 1)
    return (RES_X - 2 * MARGIN) / fs - 2 * PAD
end

local function layout(need, stacked)
    local inner = math.max(1, math.min(need, max_inner(stacked)))
    local fs = math.min(state.opts.progress_font_size, (RES_X - 2 * MARGIN) / (inner + 2 * PAD))
    fs = math.max(1, math.floor(fs * 10) / 10)
    return fs, math.floor(fs * PAD), math.floor((inner + 2 * PAD) * fs), math.floor(fs * 1.35), inner
end

local function origin(w, h)
    local pos = state.opts.progress_position
    local m = MARGIN
    if pos == "bottom-left" then return m, RES_Y - h - 70 end
    if pos == "bottom-right" then return RES_X - w - m, RES_Y - h - 70 end
    -- progress_top_padding is in window pixels; convert to our virtual canvas
    local top = m
    local _, osd_h = mp.get_osd_size()
    if osd_h and osd_h > 0 then
        top = top + math.max(0, state.opts.progress_top_padding or 0) * RES_Y / osd_h
    end
    top = math.floor(math.max(m, math.min(top, RES_Y - h - m)) + 0.5) -- keep it on screen in tiny windows
    if pos == "top-right" then return RES_X - w - m, top end
    return m, top
end

local function stage_row(st, now, spin, bar_width)
    local icon, color = "·", C.dim
    if st.state == "running" then icon, color = spin, C.run
    elseif st.state == "done" or st.state == "cached" then icon, color = "✓", C.ok
    elseif st.state == "failed" then icon, color = "✕", C.err
    elseif st.state == "skipped" then icon, color = "–", C.dim end

    local detail = ""
    if st.state == "running" then
        if st.total and st.total > 0 and st.done then
            detail = bar(st.done / st.total, bar_width) .. "{\\1c&H" .. C.text .. "&}  "
            if st.unit == "%" then
                detail = detail .. string.format("%d%%", math.floor(100 * st.done / st.total))
            elseif st.unit == "s" then
                detail = detail .. string.format("%s / %s", fmt_time(st.done), fmt_time(st.total))
            else
                detail = detail .. string.format("%d/%d%s", st.done, st.total, st.unit and (" " .. st.unit) or "")
            end
            if st.note then detail = detail .. " · " .. esc(st.note) end
        else
            detail = "{\\1c&H" .. C.text .. "&}" .. esc(st.note or st.detail or "")
        end
    else
        local d = st.detail or (st.state == "cached" and "cached" or "")
        if st.state == "cached" and st.detail then d = st.detail .. " · cached" end
        detail = "{\\1c&H" .. (st.state == "failed" and C.err or C.dim) .. "&}" .. esc(d)
    end

    local t = ""
    if st.started then t = fmt_time((st.finished or now) - st.started) end
    if st.state == "cached" or st.state == "skipped" then t = "" end
    return icon, color, st.label, detail, t
end

local function render()
    if not state.overlay then return end
    local job = state.job
    local now = mp.get_time()
    local o = state.opts

    if state.flash and now > state.flash.until_t then state.flash = nil end
    local show_job = job and not state.hidden and
        (job.state == "running" or (state.linger_until and now < state.linger_until))
    if not show_job and not state.flash then
        state.overlay:remove()
        if state.timer and not (job and job.state == "running") then state.timer:kill(); state.timer = nil end
        return
    end

    local stacked = update_canvas()
    local rows = {}
    local function add_foot(text, color)
        for _, line in ipairs(wrap(text, max_inner(stacked), 4)) do
            rows[#rows + 1] = { kind = "foot", left = line, color = color }
        end
    end
    if show_job then
        local spin = SPIN[math.floor(now * 6) % #SPIN + 1]
        local head = "AutoSub"
        if job.header then head = head .. "  " .. job.header end
        if state.background > 0 then head = head .. string.format("  (+%d)", state.background) end
        rows[#rows + 1] = { kind = "head", left = head, right = fmt_time(job:elapsed()) }
        if job.subtitle then rows[#rows + 1] = { kind = "sub", left = job.subtitle } end
        for _, st in ipairs(job.stages) do
            local icon, color, label, detail, t = stage_row(st, now, spin, stacked and 6 or 10)
            rows[#rows + 1] = { kind = "stage", icon = icon, color = color, label = label,
                detail = stacked and "" or detail, right = t }
            if stacked and text_width(detail) > 0 then rows[#rows + 1] = { kind = "detail", detail = detail } end
        end
        if job.state ~= "running" then
            local color = job.state == "done" and C.ok or (job.state == "failed" and C.err or C.warn)
            local text = job.message or job.state
            if job.state == "done" and job.cost > 0 then
                text = text .. (job.cost < 0.005 and " · <$0.01" or string.format(" · $%.2f", job.cost))
            end
            add_foot(text, color)
        end
    end
    if state.flash then
        add_foot(state.flash.text, state.flash.color)
    end

    local need = stacked and 16 or 20 -- minimum width in font-size units
    for _, r in ipairs(rows) do need = math.max(need, row_need(r, stacked)) end
    -- never shrink while the same job is shown, so the panel doesn't jitter
    if show_job and state.wjob == job and state.wstacked == stacked then need = math.max(need, state.wmax) end
    state.wjob, state.wmax, state.wstacked = show_job and job or nil, need, stacked
    local fs, pad, w, lh, inner = layout(need, stacked)
    local h = pad * 2 + lh * #rows
    local x0, y0 = origin(w, h)
    local base = string.format("\\bord0\\shad0\\fn%s\\fs%.1f\\q2", o.progress_font, fs)
    local ev = {}
    ev[#ev + 1] = string.format("{\\an7\\pos(%d,%d)\\bord0\\shad0\\1c&H000000&\\1a&H40&\\p1}m 0 0 l %d 0 %d %d 0 %d{\\p0}",
        x0, y0, w, w, h, h)
    local col_icon = x0 + pad
    local col_label = x0 + pad + math.floor(fs * LABEL_COL)
    local col_detail = x0 + pad + math.floor(fs * DETAIL_COL)
    local xr = x0 + w - pad
    for i, r in ipairs(rows) do
        local y = y0 + pad + (i - 1) * lh
        local avail = inner - row_extra(r) + 0.01
        if r.kind == "head" then
            ev[#ev + 1] = string.format("{\\an7\\pos(%d,%d)%s\\b1\\1c&H%s&}%s", col_icon, y, base, C.head,
                truncate(esc(r.left), avail))
            ev[#ev + 1] = string.format("{\\an9\\pos(%d,%d)%s\\1c&H%s&}%s", xr, y, base, C.dim, r.right)
        elseif r.kind == "sub" then
            ev[#ev + 1] = string.format("{\\an7\\pos(%d,%d)%s\\1c&H%s&\\fs%.1f}%s", col_icon, y + 2, base, C.dim,
                fs * 0.85, truncate(esc(r.left), avail / 0.85))
        elseif r.kind == "stage" then
            ev[#ev + 1] = string.format("{\\an7\\pos(%d,%d)%s\\1c&H%s&}%s", col_icon, y, base, r.color, r.icon)
            ev[#ev + 1] = string.format("{\\an7\\pos(%d,%d)%s\\1c&H%s&}%s", col_label, y, base,
                r.color == C.dim and C.dim or C.text, esc(r.label))
            if r.detail ~= "" then
                ev[#ev + 1] = string.format("{\\an7\\pos(%d,%d)%s}%s", col_detail, y, base, truncate(r.detail, avail))
            end
            if r.right ~= "" then
                ev[#ev + 1] = string.format("{\\an9\\pos(%d,%d)%s\\1c&H%s&}%s", xr, y, base, C.dim, r.right)
            end
        elseif r.kind == "detail" then
            ev[#ev + 1] = string.format("{\\an7\\pos(%d,%d)%s}%s", col_label, y, base, truncate(r.detail, avail))
        else
            ev[#ev + 1] = string.format("{\\an7\\pos(%d,%d)%s\\1c&H%s&}%s", col_icon, y, base, r.color,
                truncate(esc(r.left), avail))
        end
    end
    state.overlay.res_x, state.overlay.res_y = RES_X, RES_Y
    state.overlay.data = table.concat(ev, "\n")
    state.overlay:update()
end

local function ensure_timer()
    if not state.timer then state.timer = mp.add_periodic_timer(0.2, render) end
end

function M.init(opts)
    state.opts = opts
    state.overlay = mp.create_osd_overlay("ass-events")
    state.overlay.z = 50
end

--- Focus a job (most recent wins). bg = number of other running jobs.
function M.show(job, bg)
    state.job = job
    state.background = bg or 0
    state.hidden = false
    state.linger_until = nil
    if state.opts.progress_ui == "overlay" then ensure_timer(); render() end
end

function M.job_changed(job)
    if job ~= state.job then return end
    if job.state ~= "running" then
        state.linger_until = mp.get_time() + (job.state == "failed" and 10 or 4)
        mp.add_timeout((job.state == "failed" and 10 or 4) + 0.1, render)
    end
    if state.opts.progress_ui == "osd" then
        local st
        for _, s in ipairs(job.stages) do if s.state == "running" then st = s end end
        local text = job.state == "running" and ("AutoSub: " .. (st and st.label or "…") ..
            ((st and st.total and st.done) and string.format(" %d%%", math.floor(100 * st.done / st.total)) or ""))
            or ("AutoSub: " .. (job.message or job.state))
        mp.osd_message(text, job.state == "running" and 2 or 5)
        return
    end
    if state.opts.progress_ui == "overlay" then ensure_timer(); render() end
end

function M.set_background(n) state.background = n end

function M.toggle()
    state.hidden = not state.hidden
    ensure_timer(); render()
end

--- Short one-line message (cache hits, errors outside a job).
function M.flash(text, kind, duration)
    duration = duration or 3
    if state.opts.progress_ui ~= "overlay" then
        if state.opts.progress_ui == "osd" or kind == "error" then mp.osd_message("AutoSub: " .. text, duration) end
        return
    end
    state.flash = { text = text, color = kind == "error" and C.err or (kind == "ok" and C.ok or C.text),
        until_t = mp.get_time() + duration }
    ensure_timer(); render()
end

function M.refresh() render() end

return M
