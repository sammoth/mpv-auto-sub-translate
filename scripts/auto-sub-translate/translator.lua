-- Translation stage: streams batches through OpenRouter, shows a live cue
-- counter, validates ids, repairs gaps, and splits batches that fail.
local utils = require "mp.utils"
local msg = require "mp.msg"
local openrouter = require "openrouter"
local translate = require "translate"
local langcodes = require "langcodes"
local ui_fmt = require("ui").fmt_time

local M = {}

--- ctx: { cues, src, tgt, title, mode, speech_done, opts, tmp }
-- cb(err, translations (id->text), info { glossary, missing, model, repeats (id->true) })
function M.run(job, ctx, cb)
    local o = ctx.opts
    local cues = ctx.cues
    local total = #cues
    local translations, repeats, glossary = {}, {}, nil
    local done_before = 0      -- cues completed in finished batches
    local seq = 0
    local stage_started = job:stage("translate").started

    job:update("translate", { done = 0, total = total, unit = "lines", note = "sending" })

    local function base_ctx()
        return { src = ctx.src, tgt = ctx.tgt, title = ctx.title, mode = ctx.mode, speech_done = ctx.speech_done, model = o.translate_model,
            reasoning = o.translate_reasoning, timing_hint = o.include_timing_hint,
            max_output_tokens = o.max_output_tokens, encode = utils.format_json }
    end

    -- Translate one batch; cb(err) after merging results into `translations`.
    local function run_batch(batch, context_before, label, done_cb)
        seq = seq + 1
        local c = base_ctx()
        c.glossary = glossary
        c.context_before = context_before
        local body = translate.build_body(batch, c)
        local first_id = batch[1].id
        local scan_from = 1
        local last_seen = 0
        local t0 = require("mp").get_time()
        openrouter.chat_stream(job, {
            body = body,
            sse_file = utils.join_path(ctx.tmp, string.format("translate.%d.sse", seq)),
            on_progress = function(sse)
                local content = sse:content()
                local id = translate.last_id_in(content, math.max(1, scan_from - 32))
                scan_from = #content
                if id then last_seen = math.max(last_seen, id - first_id + 1) end
                local note
                if last_seen == 0 then
                    note = sse.content_len > 0 and "writing glossary" or
                        ("thinking " .. ui_fmt(require("mp").get_time() - t0))
                end
                if label then note = note and (label .. " · " .. note) or label end
                job:update("translate", { done = math.min(total, done_before + math.max(0, last_seen - 1)), note = note })
            end,
            on_retry = function(err, k, max)
                job:update("translate", { note = string.format("retry %d/%d: %s", k, max, err) })
            end,
        }, function(err, content, sse)
            if sse then job:add_cost(sse.usage) end
            if err then return done_cb(err) end
            local result = utils.parse_json(content)
            if type(result) ~= "table" then return done_cb("model returned invalid JSON") end
            local tr, missing, gl, rep = translate.validate(batch, result)
            for id, text in pairs(tr) do translations[id] = text end
            for id in pairs(rep) do repeats[id] = true end
            if gl and #gl > 0 then
                glossary = glossary or {}
                local seen = {}
                for _, g in ipairs(glossary) do seen[g.source] = true end
                for _, g in ipairs(gl) do
                    if type(g) == "table" and g.source and not seen[g.source] then glossary[#glossary + 1] = g end
                end
            end
            done_before = done_before + (#batch - #missing)
            job:update("translate", { done = done_before, note = label })
            done_cb(nil, missing)
        end)
    end

    -- Run a batch; on hard failure (truncation / invalid JSON), split it in halves.
    local function run_resilient(batch, context_before, label, depth, done_cb)
        run_batch(batch, context_before, label, function(err, missing)
            if err and #batch >= 60 and depth < 3 and not err:match("^HTTP 4[01]") and not err:match("no API key") then
                msg.warn(string.format("translation batch of %d failed (%s); splitting", #batch, err))
                local mid = math.floor(#batch / 2)
                local a, b = {}, {}
                for i, c in ipairs(batch) do if i <= mid then a[#a + 1] = c else b[#b + 1] = c end end
                return run_resilient(a, context_before, "split", depth + 1, function(e1, m1)
                    if e1 then return done_cb(e1) end
                    local ctxb = {}
                    for i = math.max(1, #a - 30), #a do
                        local c = a[i]
                        if translations[c.id] then ctxb[#ctxb + 1] = { id = c.id, text = c.text, translation = translations[c.id] } end
                    end
                    run_resilient(b, ctxb, "split", depth + 1, function(e2, m2)
                        if e2 then return done_cb(e2) end
                        local all = {}
                        for _, x in ipairs(m1 or {}) do all[#all + 1] = x end
                        for _, x in ipairs(m2 or {}) do all[#all + 1] = x end
                        done_cb(nil, all)
                    end)
                end)
            end
            done_cb(err, missing)
        end)
    end

    local batches = translate.plan_batches(cues, o.max_cues_single_pass, o.batch_size)
    local all_missing = {}

    local function finish()
        local function final(missing)
            for _, id in ipairs(missing) do
                -- leave the original text rather than an empty cue
                for _, c in ipairs(cues) do if c.id == id then translations[id] = c.text; break end end
            end
            local n_ok = total - #missing
            job:done_stage("translate", string.format("%d lines%s · %s", n_ok,
                #missing > 0 and string.format(" (%d untranslated)", #missing) or "",
                langcodes.name(ctx.tgt)))
            cb(nil, translations, { glossary = glossary, missing = missing, model = o.translate_model, repeats = repeats })
        end
        if #all_missing == 0 then return final({}) end
        -- one repair pass for missing/empty cues, with preceding context
        msg.warn(string.format("%d cues missing from translation; repairing", #all_missing))
        local todo, before = translate.repair_context(cues, all_missing, translations, 20)
        run_batch(todo, before, "repair", function(err, missing)
            if err then
                msg.warn("repair failed: " .. err)
                return final(all_missing)
            end
            final(missing or {})
        end)
    end

    local function next_batch(i)
        if i > #batches then return finish() end
        local batch = batches[i]
        local before = nil
        if i > 1 then
            before = {}
            local prev = batches[i - 1]
            for k = math.max(1, #prev - 30), #prev do
                local c = prev[k]
                if translations[c.id] then before[#before + 1] = { id = c.id, text = c.text, translation = translations[c.id] } end
            end
        end
        local label = #batches > 1 and string.format("batch %d/%d", i, #batches) or nil
        run_resilient(batch, before, label, 0, function(err, missing)
            if err then return job:fail("translate", err) end
            for _, id in ipairs(missing or {}) do all_missing[#all_missing + 1] = id end
            next_batch(i + 1)
        end)
    end
    next_batch(1)
end

return M
