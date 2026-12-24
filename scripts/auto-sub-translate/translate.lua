-- Translation request building / validation. Pure module (no mp.*).
-- The model only ever sees and returns {id, text}; timing stays on our side.
local langcodes = require "langcodes"

local M = {}

-- `repeats`: also ask which on-screen cues only repeat the speech.
local function schema(repeats)
    local cue = {
        type = "object", additionalProperties = false, required = { "id", "text" },
        properties = {
            id = { type = "integer" },
            text = { type = "string", description = "The translated subtitle text for this cue." },
        },
    }
    if repeats then
        cue.required = { "id", "repeats_speech", "text" }
        cue.properties.repeats_speech = { type = "boolean",
            description = "True only for a caption or sign that just writes out what is being said. Always false for speech." }
    end
    return {
        type = "object",
        additionalProperties = false,
        required = { "glossary", "cues" },
        properties = {
            glossary = {
                type = "array",
                description = "Names and recurring terms with the rendering you will use consistently. " ..
                    "Write this BEFORE translating the cues.",
                items = {
                    type = "object", additionalProperties = false, required = { "source", "target" },
                    properties = { source = { type = "string" }, target = { type = "string" } },
                },
            },
            cues = {
                type = "array",
                description = "Exactly one entry per input cue, same ids, same order.",
                items = cue,
            },
        },
    }
end

local INPUT = {
    speech = "transcript of a video as numbered cues (automatic speech recognition, so it may contain mishearings) ",
    text = "on-screen text of a video as numbered cues (read from the picture by OCR, so it may contain " ..
        "misread characters) ",
    ["speech+signs"] = "transcript of a video as numbered cues (automatic speech recognition, so it may contain " ..
        "mishearings), together with signs and other text in the picture (read by OCR, so it may " ..
        "contain misread characters) ",
    ["speech+text"] = "transcript of a video as numbered cues (automatic speech recognition, so it may contain " ..
        "mishearings), together with all on-screen text (read by OCR, so it may " ..
        "contain misread characters) ",
}

local OCR_RULES = "- `kind` says where a cue comes from: \"speech\" is spoken; \"caption\" cues are captions burned into the picture; \"sign\" is any other text in " ..
    "the picture: titles, signs, labels, messages. Line breaks are as laid out on screen. Keep signs short.\n" ..
    "- Return an empty string for a caption or sign that needs no translation: text already in the target " ..
    "language, brand names and logos, isolated names or numbers, unreadable fragments and OCR noise.\n"

local REPEAT_RULES = "- Set `repeats_speech` to true for a caption or sign that only writes out what is said in the speech cues around " ..
    "the same time (compare the source texts and `t`). It still counts if it is shortened or tidied up, covers only part of a " ..
    "speech cue or spans several, or differs by recognition errors. Set it to false if it adds anything of its own: comments, " ..
    "jokes, reactions, explanations, names or titles, sound descriptions, or speech missing from the speech cues. If unsure, use false. " ..
    "Translate the cue by the other rules either way; the flag doesn't change its text.\n"

local MOVE = "- Words may move between ADJACENT cues when the target language's word order requires it, " ..
    "but every cue must still carry its share of the line.\n"
local MOVE_KINDS = "- Cues of different kinds are interleaved by time but are separate texts. When the target language's " ..
    "word order requires it, words may move between consecutive cues of the SAME kind (ignoring other kinds in between), " ..
    "but every cue must still carry its share of the line. Never move words between different kinds, or into or out of a sign.\n"

-- Can on-screen cues repeat speech cues in this mode?
local function has_both(mode) return mode == "speech+signs" or mode == "speech+text" end

local function system_prompt(src, tgt, mode, speech_done)
    local ocr = mode ~= nil and mode ~= "speech"
    return table.concat({
        "You are a professional subtitle translator. You receive the complete, chronologically ordered ",
        INPUT[mode] or INPUT.speech,
        "and translate it", src and (" from " .. langcodes.name(src)) or "", " into ", langcodes.name(tgt), ".\n\n",
        "Rules:\n",
        "- Return exactly one output cue for every input cue, with the same id, in the same order. ",
        "Never drop, merge, split or add ids.\n",
        ocr and MOVE_KINDS or MOVE,
        speech_done and "- The speech cues are already in " .. langcodes.name(tgt) ..
            " and are there as context only: return an empty string for each of them.\n" or "",
        "- Read the whole transcript first and use it as context: who is speaking (the speaker field), ",
        "running references, relationships and register. `t` is the cue start time, given only so you ",
        "can notice pauses and scene changes.\n",
        "- Write natural, idiomatic, concise subtitles that are easy to read quickly; don't pad or explain.\n",
        ocr and OCR_RULES or "",
        has_both(mode) and REPEAT_RULES or "",
        "- Silently fix obvious recognition errors when context makes the intended words clear.\n",
        "- Keep names consistent (fill the glossary first). Leave non-speech cues such as ♪ or [laughter] as they are.\n",
        "- Context cues (`context_before`), if present, are already translated: use them for continuity only, ",
        "do not output them.",
    })
end

local function hms(t)
    t = math.floor(t or 0)
    return string.format("%d:%02d:%02d", math.floor(t / 3600), math.floor(t / 60) % 60, t % 60)
end

--- Estimate an output token budget for a list of cues.
function M.max_tokens(cues, cap)
    local chars = 0
    for _, c in ipairs(cues) do chars = chars + #c.text end
    -- bytes/2 is generous for both Latin (≈4 bytes/token) and CJK (≈3 bytes/char)
    local est = math.floor(chars / 2) + 24 * #cues + 8000
    return math.max(4096, math.min(est, cap or 65536))
end

--- Build the chat-completions body for translating `cues`.
-- ctx: { src = "ja"|nil, tgt = "en", title = string|nil, glossary = {...}|nil,
--        context_before = { {id,text,translation} }|nil, timing_hint = bool,
--        mode = "speech"|"text"|"speech+signs"|"speech+text",
--        speech_done = the speech is in the target language already (its cues are marked `done`), model, reasoning, max_output_tokens, encode = json encoder for the user message }
function M.build_body(cues, ctx)
    local items = {}
    for _, c in ipairs(cues) do
        local it = { id = c.id, text = c.text }
        if ctx.timing_hint ~= false then
            it.t = hms(c.start)
            if c.speaker ~= nil then it.speaker = c.speaker end
        end
        if ctx.mode ~= nil and ctx.mode ~= "speech" then it.kind = c.kind or "speech" end
        items[#items + 1] = it
    end
    local input = {
        source_language = ctx.src or "auto-detect",
        target_language = langcodes.to_iso1(ctx.tgt) or ctx.tgt,
        title = ctx.title,
        glossary = ctx.glossary,
        context_before = ctx.context_before,
        cues = items,
    }
    local body = {
        model = ctx.model,
        stream = true,
        max_tokens = M.max_tokens(cues, ctx.max_output_tokens),
        messages = {
            { role = "system", content = system_prompt(ctx.src, ctx.tgt, ctx.mode, ctx.speech_done) },
            { role = "user", content = ctx.encode and ctx.encode(input) or input },
        },
        response_format = { type = "json_schema",
            json_schema = { name = "subtitle_translation", strict = true, schema = schema(has_both(ctx.mode)) } },
        provider = { require_parameters = true },
    }
    if ctx.reasoning and ctx.reasoning ~= "" and ctx.reasoning ~= "default" then
        body.reasoning = { effort = ctx.reasoning }
    end
    return body
end

--- On-screen text may be left out by the translator (logos, noise, already in the target language).
function M.may_be_empty(cue) return cue.done or cue.kind == "caption" or cue.kind == "sign" end

--- Validate a parsed model response against the input cues.
-- Returns translations (id -> text), missing (array of ids), glossary,
-- repeats (id -> true for on-screen cues that only repeat the speech)
function M.validate(cues, result)
    local got, flagged = {}, {}
    if type(result) == "table" and type(result.cues) == "table" then
        for _, c in ipairs(result.cues) do
            local id = tonumber(type(c) == "table" and c.id)
            if id and got[id] == nil and type(c.text) == "string" then
                got[id], flagged[id] = c.text, c.repeats_speech == true
            end
        end
    end
    local tr, missing, repeats = {}, {}, {}
    for _, c in ipairs(cues) do
        local t = got[c.id]
        if t == nil or (t:match("^%s*$") and not c.text:match("^%s*$") and not M.may_be_empty(c)) then
            missing[#missing + 1] = c.id
        else
            tr[c.id] = t
            if flagged[c.id] and (c.kind == "caption" or c.kind == "sign") then repeats[c.id] = true end
        end
    end
    local glossary = type(result) == "table" and type(result.glossary) == "table" and result.glossary or nil
    return tr, missing, glossary, repeats
end

--- Highest cue id that appears in (partial) streamed JSON content, for progress display.
-- `from` lets callers rescan only the tail.
function M.last_id_in(content, from)
    local last
    for id in content:sub(from or 1):gmatch('"id"%s*:%s*(%d+)') do last = tonumber(id) end
    return last
end

--- Split cues into translation batches. Returns array of arrays.
function M.plan_batches(cues, single_max, batch_size)
    if #cues <= (single_max or 1500) then return { cues } end
    local batches, cur = {}, {}
    for _, c in ipairs(cues) do
        cur[#cur + 1] = c
        if #cur >= (batch_size or 700) then batches[#batches + 1] = cur; cur = {} end
    end
    if #cur > 0 then
        -- avoid a tiny final batch
        if #cur < (batch_size or 700) / 4 and #batches > 0 then
            for _, c in ipairs(cur) do table.insert(batches[#batches], c) end
        else
            batches[#batches + 1] = cur
        end
    end
    return batches
end

--- Context for a repair request: the missing cues plus up to `radius` neighbours
-- before each (already translated) as read-only context.
function M.repair_context(all_cues, missing_ids, translations, radius)
    radius = radius or 20
    local want = {}
    for _, id in ipairs(missing_ids) do want[id] = true end
    local idx = {}
    for i, c in ipairs(all_cues) do idx[c.id] = i end
    local first = math.huge
    for id in pairs(want) do first = math.min(first, idx[id] or math.huge) end
    local before = {}
    if first ~= math.huge then
        for i = math.max(1, first - radius), first - 1 do
            local c = all_cues[i]
            if translations[c.id] then
                before[#before + 1] = { id = c.id, text = c.text, translation = translations[c.id] }
            end
        end
    end
    local todo = {}
    for _, c in ipairs(all_cues) do if want[c.id] then todo[#todo + 1] = c end end
    return todo, before
end

return M
