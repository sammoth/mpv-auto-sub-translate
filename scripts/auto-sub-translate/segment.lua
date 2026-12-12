-- Transcript handling: merge chunked MAI responses and build subtitle cues
-- from word timestamps. Pure module (no mp.*).
local tu = require "textutil"
local langcodes = require "langcodes"

local M = {}

M.defaults = {
    max_gap = 0.6,          -- start a new cue when the pause before a word exceeds this
    max_chars = 84,         -- ~2 lines of 42
    max_duration = 6.0,
    min_sentence = 1.2,     -- break after sentence-final punctuation once the cue is this long
    clause_ratio = 0.6,     -- break after a comma once the cue reaches this fraction of max_chars
    min_duration = 0.8,
    tail = 0.3,             -- linger after the last word
    min_gap_between = 0.05, -- keep cues from touching
}

local function opt(o, k) return (o and o[k] ~= nil) and o[k] or M.defaults[k] end

--- Merge transcription chunks into one transcript.
-- chunks: array of { offset = seconds, keep_from = abs seconds, keep_to = abs seconds|nil,
--                    data = MAI verbose_json table }
-- Words whose (absolute) start lies in [keep_from, keep_to) are kept. Speakers are
-- namespaced per chunk then renumbered 0..n in order of first appearance.
function M.merge_chunks(chunks)
    local out = { words = {}, language = nil, duration = 0 }
    local langs = {}
    for ci, ch in ipairs(chunks) do
        local d = ch.data or {}
        if d.language then langs[d.language] = (langs[d.language] or 0) + (d.duration or 1) end
        local off = ch.offset or 0
        local words = d.words
        if (not words or #words == 0) and d.segments then
            -- no word timestamps: treat each segment as one "word"
            words = {}
            for _, s in ipairs(d.segments) do
                words[#words + 1] = { word = s.text, start = s.start, ["end"] = s["end"], speaker = s.speaker }
            end
        end
        for _, w in ipairs(words or {}) do
            local s = (w.start or 0) + off
            if s >= (ch.keep_from or -math.huge) and (ch.keep_to == nil or s < ch.keep_to) then
                out.words[#out.words + 1] = {
                    word = w.word or "",
                    start = s,
                    ["end"] = (w["end"] or w.start or 0) + off,
                    speaker = w.speaker ~= nil and (ci .. ":" .. tostring(w.speaker)) or nil,
                }
            end
        end
        local cend = off + (d.duration or 0)
        if cend > out.duration then out.duration = cend end
    end
    table.sort(out.words, function(a, b) return a.start < b.start end)
    -- renumber speakers by first appearance
    local map, n = {}, 0
    for _, w in ipairs(out.words) do
        if w.speaker ~= nil then
            if map[w.speaker] == nil then map[w.speaker] = n; n = n + 1 end
            w.speaker = map[w.speaker]
        end
    end
    out.speaker_count = n
    local best, bw = nil, -1
    for l, wgt in pairs(langs) do if wgt > bw then best, bw = l, wgt end end
    out.language = best
    return out
end

--- Build cues from a merged transcript (or a single MAI response).
-- Returns array of { id, start, end_, speaker, text }.
function M.build_cues(tr, o)
    local words = tr.words
    if not words then
        tr = M.merge_chunks({ { offset = 0, data = tr } })
        words = tr.words
    end
    local nospace = langcodes.no_space(tr.language)
    local max_gap, max_chars, max_dur = opt(o, "max_gap"), opt(o, "max_chars"), opt(o, "max_duration")
    local min_sentence, clause_ratio = opt(o, "min_sentence"), opt(o, "clause_ratio")

    -- A cue under construction is a list of tokens {t, s, e, sp, sep}.
    local cues, cur = {}, nil
    local function text_of(toks, from, to)
        local b = {}
        for i = from or 1, to or #toks do b[#b + 1] = (i == (from or 1) and "" or toks[i].sep) .. toks[i].t end
        return table.concat(b)
    end
    local function emit(toks, from, to)
        local text = tu.trim(text_of(toks, from, to))
        if text == "" then return end
        local s, e, sp = toks[from].s, toks[from].e, nil
        for i = from, to do
            if toks[i].e > e then e = toks[i].e end
            if sp == nil then sp = toks[i].sp end
        end
        cues[#cues + 1] = { start = s, end_ = e, speaker = sp, text = text }
    end
    local function flush()
        if cur and #cur > 0 then emit(cur, 1, #cur) end
        cur = nil
    end
    local function cur_text() return text_of(cur) end
    local function cur_dur() local e = cur[1].e; for _, t in ipairs(cur) do if t.e > e then e = t.e end end; return e - cur[1].s end
    local function cur_end() local e = cur[1].e; for _, t in ipairs(cur) do if t.e > e then e = t.e end end; return e end

    -- Hard limit hit: split at the last sentence/clause boundary inside cur (so the
    -- tail doesn't become an orphan), else flush everything.
    local function split_at(k)
        emit(cur, 1, k)
        local rest = {}
        for i = k + 1, #cur do rest[#rest + 1] = cur[i] end
        rest[1].sep = ""
        cur = rest
    end
    local function split_overflow(next_tok)
        -- 1) latest sentence end whose remainder (+ the incoming word) still fits
        for k = #cur - 1, 1, -1 do
            if tu.ends_sentence(text_of(cur, 1, k)) then
                local rest = text_of(cur, k + 1) .. next_tok.sep .. next_tok.t
                if tu.width(tu.trim(rest)) <= max_chars and (next_tok.e - cur[k + 1].s) <= max_dur then
                    return split_at(k)
                end
            end
        end
        -- 2) latest sentence or clause boundary
        for k = #cur - 1, 1, -1 do
            local head = text_of(cur, 1, k)
            if tu.ends_sentence(head) or tu.ends_clause(head) then return split_at(k) end
        end
        flush()
    end

    for _, w in ipairs(words) do
        local text = tu.trim(w.word or "")
        if text ~= "" then
            local punct = tu.is_punct(text)
            local tight = punct or nospace or (cur ~= nil and tu.join_tight(cur[#cur].t, text))
            local tok = { t = text, s = w.start, e = w["end"] or w.start, sp = w.speaker,
                sep = tight and "" or " " }
            if cur and not punct then
                local gap = w.start - cur_end()
                local speaker_change = w.speaker ~= nil and cur[1].sp ~= nil and w.speaker ~= cur[1].sp
                local ct = cur_text()
                if gap > max_gap or speaker_change
                    or (tu.ends_sentence(ct) and cur_dur() >= min_sentence)
                    or (tu.ends_clause(ct) and tu.width(ct) >= max_chars * clause_ratio) then
                    flush()
                elseif tu.width(ct .. tok.sep .. text) > max_chars or (tok.e - cur[1].s) > max_dur then
                    split_overflow(tok)
                end
            end
            if not cur then
                if punct and #cues > 0 and (w.start - cues[#cues].end_) <= max_gap then
                    -- stray punctuation right after a flushed cue: attach to it
                    cues[#cues].text = cues[#cues].text .. text
                else
                    tok.sep = ""
                    cur = { tok }
                end
            else
                cur[#cur + 1] = tok
            end
        end
    end
    flush()

    -- timing polish: minimum duration + tail, never overlapping the next cue
    local min_dur, tail, mg = opt(o, "min_duration"), opt(o, "tail"), opt(o, "min_gap_between")
    for i, c in ipairs(cues) do
        local limit = cues[i + 1] and (cues[i + 1].start - mg) or math.huge
        local want = math.max(c.end_ + tail, c.start + min_dur)
        if want > c.end_ then c.end_ = math.max(c.end_, math.min(want, limit)) end
        if c.end_ <= c.start then c.end_ = c.start + 0.1 end
        c.id = i
    end
    return cues
end

return M
