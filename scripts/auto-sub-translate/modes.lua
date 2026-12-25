-- What the modes contain, and how one stored translation per file serves all of them:
-- lines are always translated together with everything else known about the file, and
-- modes with fewer kinds of lines are extracted from that. Pure module (no mp.*).
local hash = require "hash"

local M = {}

M.LIST = { "speech", "text", "speech+signs", "speech+text" } -- fewest kinds of lines first
M.NAMES = { speech = "speech", text = "signs + captions", ["speech+signs"] = "speech + signs",
    ["speech+text"] = "speech + signs + captions" }
M.CONTENTS = {
    ["speech"] = { speech = true },
    ["text"] = { sign = true, caption = true },
    ["speech+signs"] = { speech = true, sign = true },
    ["speech+text"] = { speech = true, sign = true, caption = true },
}

function M.has_speech(mode) return M.CONTENTS[mode].speech == true end
function M.has_text(mode) return M.CONTENTS[mode].sign == true end

--- True if a set of line kinds has everything the mode needs.
function M.covers(have, mode)
    for kind in pairs(M.CONTENTS[mode]) do if not have[kind] then return false end end
    return true
end

--- The smallest mode containing both.
function M.union(a, b)
    for _, m in ipairs(M.LIST) do
        if M.covers(M.CONTENTS[m], a) and M.covers(M.CONTENTS[m], b) then return m end
    end
end

--- Cues of one source ("speech" or "text") with keys that identify each line across modes,
-- and a fingerprint that tells whether a stored translation was made from these very cues.
function M.source(name, cues, lang)
    local parts = {}
    for i, c in ipairs(cues) do
        c.key = name:sub(1, 1) .. i
        parts[i] = string.format("%.2f|%.2f|%s|%s", c.start, c.end_, c.kind or "", c.text)
    end
    return { cues = cues, lang = lang, fingerprint = hash.fnv64(table.concat(parts, "\n")) }
end

--- One list of (copied) cues for a mode, ordered by time and numbered. sources: { speech?, text? }
function M.combine(mode, sources)
    local all = {}
    for _, name in ipairs({ "speech", "text" }) do
        for _, c in ipairs(sources[name] and sources[name].cues or {}) do
            if M.CONTENTS[mode][c.kind or "speech"] then
                local copy = { order = #all }
                for k, v in pairs(c) do copy[k] = v end
                all[#all + 1] = copy
            end
        end
    end
    table.sort(all, function(a, b)
        if a.start ~= b.start then return a.start < b.start end
        return a.order < b.order
    end)
    for i, c in ipairs(all) do c.id, c.order = i, nil end
    return all
end

--- Put the stored texts { texts = { key -> text }, repeats? = { key -> true } } into a mode's cues.
-- hide_repeats: blank on-screen lines that only repeat the speech, if the mode shows the speech.
function M.fill(mode, cues, stored, hide_repeats)
    local hide = hide_repeats and M.has_speech(mode) and stored.repeats or {}
    for _, c in ipairs(cues) do c.text = hide[c.key] and "" or stored.texts[c.key] or c.text end
end

--- Kinds of lines a stored translation { mode, sources = { name -> fingerprint } } is still valid for.
function M.valid(stored, sources)
    local have = {}
    for kind in pairs(stored and M.CONTENTS[stored.mode] or {}) do
        local name = kind == "speech" and "speech" or "text"
        if sources[name] and stored.sources[name] == sources[name].fingerprint then have[kind] = true end
    end
    return have
end

--- What a request will do. p: { mode, force, stored?, sources = { speech?, text? } (cached ones),
--   usable = fn(mode), same = fn(lang) (is it the target language?) }
-- Returns { mode, load = true } or
--   { mode, work (mode that is translated and stored), transcribe, read, translate, replaces? }
function M.plan(p)
    if not p.force and M.covers(M.valid(p.stored, p.sources), p.mode) then return { mode = p.mode, load = true } end
    local work = p.stored and M.union(p.stored.mode, p.mode) or p.mode
    if not p.usable(work) then work = p.mode end
    local speech, text = p.sources.speech, p.sources.text
    local plan = { mode = p.mode, work = work, replaces = p.stored and p.stored.mode, translate = true }
    plan.transcribe = M.has_speech(work) and (not speech or (p.force and M.has_speech(p.mode))) or false
    plan.read = M.has_text(work) and (not text or (p.force and M.has_text(p.mode))) or false
    if work == "speech" and not plan.transcribe and p.same(speech.lang) then plan.translate = false end
    return plan
end

return M
