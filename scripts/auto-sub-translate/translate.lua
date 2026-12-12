-- Translation request building / validation. Pure module (no mp.*).
-- The model only ever sees and returns {id, text}; timing stays on our side.
local langcodes = require "langcodes"

local M = {}

M.SCHEMA = {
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
            items = {
                type = "object", additionalProperties = false, required = { "id", "text" },
                properties = {
                    id = { type = "integer" },
                    text = { type = "string", description = "The translated subtitle text for this cue." },
                },
            },
        },
    },
}

local function system_prompt(src, tgt)
    return table.concat({
        "You are a professional subtitle translator. You receive the complete, chronologically ordered ",
        "transcript of a video as numbered cues (automatic speech recognition, so it may contain mishearings) ",
        "and translate it", src and (" from " .. langcodes.name(src)) or "", " into ", langcodes.name(tgt), ".\n\n",
        "Rules:\n",
        "- Return exactly one output cue for every input cue, with the same id, in the same order. ",
        "Never drop, merge, split or add ids.\n",
        "- Words may move between ADJACENT cues when the target language's word order requires it, ",
        "but every cue must still carry its share of the line.\n",
        "- Read the whole transcript first and use it as context: who is speaking (the speaker field), ",
        "running references, relationships and register. `t` is the cue start time, given only so you ",
        "can notice pauses and scene changes.\n",
        "- Write natural, idiomatic, concise subtitles that are easy to read quickly; don't pad or explain.\n",
        "- Silently fix obvious speech-recognition errors when context makes the intended words clear.\n",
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
--        model, reasoning, max_output_tokens, encode = json encoder for the user message }
function M.build_body(cues, ctx)
    local items = {}
    for _, c in ipairs(cues) do
        local it = { id = c.id, text = c.text }
        if ctx.timing_hint ~= false then
            it.t = hms(c.start)
            if c.speaker ~= nil then it.speaker = c.speaker end
        end
        if c.kind and c.kind ~= "dialogue" then it.kind = c.kind end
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
            { role = "system", content = system_prompt(ctx.src, ctx.tgt) },
            { role = "user", content = ctx.encode and ctx.encode(input) or input },
        },
        response_format = { type = "json_schema",
            json_schema = { name = "subtitle_translation", strict = true, schema = M.SCHEMA } },
        provider = { require_parameters = true },
    }
    if ctx.reasoning and ctx.reasoning ~= "" and ctx.reasoning ~= "default" then
        body.reasoning = { effort = ctx.reasoning }
    end
    return body
end

--- Validate a parsed model response against the input cues.
-- Returns translations (id -> text), missing (array of ids), glossary
function M.validate(cues, result)
    local got = {}
    if type(result) == "table" and type(result.cues) == "table" then
        for _, c in ipairs(result.cues) do
            local id = tonumber(type(c) == "table" and c.id)
            if id and got[id] == nil and type(c.text) == "string" then got[id] = c.text end
        end
    end
    local tr, missing = {}, {}
    for _, c in ipairs(cues) do
        local t = got[c.id]
        if t == nil or (t:match("^%s*$") and not c.text:match("^%s*$")) then
            missing[#missing + 1] = c.id
        else
            tr[c.id] = t
        end
    end
    local glossary = type(result) == "table" and type(result.glossary) == "table" and result.glossary or nil
    return tr, missing, glossary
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
