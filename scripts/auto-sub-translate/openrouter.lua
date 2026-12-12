-- OpenRouter client over curl subprocesses: multipart transcription upload with
-- progress, and streaming chat completions (SSE) with incremental parsing.
local mp = require "mp"
local utils = require "mp.utils"
local msg = require "mp.msg"
local tools = require "tools"
local cache = require "cache"
local SSE = require "sse"

local M = {}

M.BASE = "https://openrouter.ai/api/v1"
M.opts = nil -- set by main: { api_key_file, curl_path }

local curl_caps

local function curl()
    return tools.find(M.opts.curl_path or "curl")
end

local function detect_curl()
    if curl_caps then return curl_caps end
    local r = mp.command_native({ name = "subprocess", args = { curl(), "--version" }, capture_stdout = true,
        playback_only = false })
    local ver = r and r.stdout and r.stdout:match("^curl (%d+%.%d+)") or "0.0"
    local maj, min = ver:match("(%d+)%.(%d+)")
    curl_caps = { ok = r and r.status == 0, version = ver,
        variables = (tonumber(maj) or 0) > 8 or ((tonumber(maj) or 0) == 8 and (tonumber(min) or 0) >= 3) }
    return curl_caps
end

function M.api_key()
    local k = os.getenv("OPENROUTER_API_KEY")
    if k and k ~= "" then return k end
    if M.opts.api_key_file and M.opts.api_key_file ~= "" then
        local p = mp.command_native({ "expand-path", M.opts.api_key_file })
        local s = cache.read_file(p)
        if s then
            s = s:gsub("^%s+", ""):gsub("%s+$", "")
            if s ~= "" then return s end
        end
    end
    return nil
end

--- curl args + env carrying the API key without putting it in argv.
local function auth(job)
    local key = M.api_key()
    if not key then return nil, "no API key: set OPENROUTER_API_KEY or api_key_file" end
    local caps = detect_curl()
    if not caps.ok then return nil, "curl not found (set curl_path)" end
    if caps.variables then
        local env = {}
        for _, e in ipairs(utils.get_env_list()) do
            if not e:match("^OPENROUTER_API_KEY=") then env[#env + 1] = e end
        end
        env[#env + 1] = "OPENROUTER_API_KEY=" .. key
        return { "--variable", "%OPENROUTER_API_KEY", "--expand-header",
            "Authorization: Bearer {{OPENROUTER_API_KEY}}" }, env
    end
    -- older curl: header file in the job's private temp dir
    local hf = utils.join_path(job.tmp, "auth.header")
    cache.write_file(hf, "Authorization: Bearer " .. key .. "\n")
    return { "-H", "@" .. hf }, nil
end

local COMMON = { "--connect-timeout", "20", "-H", "X-Title: mpv auto-sub-translate" }

local function append(t, xs) for _, x in ipairs(xs) do t[#t + 1] = x end return t end

local RETRYABLE_HTTP = { [408] = true, [409] = true, [425] = true, [429] = true, [500] = true, [502] = true,
    [503] = true, [504] = true, [520] = true, [522] = true, [524] = true, [529] = true }
-- curl exit codes worth retrying: resolve/connect failures, timeouts, send/recv errors, empty reply
local RETRYABLE_CURL = { [5] = true, [6] = true, [7] = true, [16] = true, [18] = true, [28] = true, [35] = true,
    [52] = true, [55] = true, [56] = true, [92] = true }

local function error_message(body, code)
    local j = body and utils.parse_json(body)
    local m = j and j.error and (j.error.message or j.error.code)
    if type(m) ~= "string" then m = nil end
    if j and j.error and j.error.metadata and j.error.metadata.raw then
        m = (m or "") .. " (" .. tostring(j.error.metadata.raw):sub(1, 160) .. ")"
    end
    return string.format("HTTP %s%s", tostring(code), m and (": " .. m) or "")
end

--- Run `attempt(cb)` with retries. attempt calls cb(err, retryable, result...).
local function with_retries(job, label, attempt, on_retry, cb)
    local delays = { 2, 6, 15 }
    local n = 0
    local function go()
        attempt(function(err, retryable, a, b)
            if err and retryable and n < #delays then
                n = n + 1
                msg.warn(string.format("%s failed (%s), retry %d/%d in %ds", label, err, n, #delays, delays[n]))
                if on_retry then on_retry(err, n, #delays) end
                job:after(delays[n], go)
                return
            end
            cb(err, a, b)
        end)
    end
    go()
end

--- Upload progress (0..1) from a curl --progress-bar stderr file.
local function read_curl_progress(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    f:seek("set", math.max(0, size - 400))
    local s = f:read("*a") or ""
    f:close()
    local last
    for pct in s:gmatch("(%d+%.?%d*)%%") do last = tonumber(pct) end
    return last and last / 100 or nil
end

--- Transcribe an audio file.
-- p: { file, model, language?, diarize, keyterms = {..}?, progress_file,
--      on_progress(frac, phase), on_retry(err, n, max) }
-- cb(err, response_table)
function M.transcribe(job, p, cb)
    local auth_args, env = auth(job)
    if not auth_args then return cb(env) end
    local function attempt(done)
        os.remove(p.progress_file)
        local args = append({ curl(), "-#", "--stderr", p.progress_file, "--max-time", "1200",
            "-w", "\n%{http_code}" }, COMMON)
        append(args, auth_args)
        append(args, { "--form-string", "model=" .. p.model, "--form-string", "response_format=verbose_json",
            "--form-string", "timestamp_granularities[]=word" })
        if p.diarize then append(args, { "--form-string", "diarize=true" }) end
        if p.language then append(args, { "--form-string", "language=" .. p.language }) end
        for _, kt in ipairs(p.keyterms or {}) do append(args, { "--form-string", "keyterms[]=" .. kt }) end
        append(args, { "-F", 'file=@"' .. p.file .. '";type=audio/ogg', M.BASE .. "/audio/transcriptions" })

        local stop = job:every(0.25, function()
            local frac = read_curl_progress(p.progress_file)
            if p.on_progress then p.on_progress(frac, (frac or 0) >= 0.999 and "waiting" or "uploading") end
        end)
        job:subprocess(args, { env = env }, function(res)
            stop()
            if res.error and res.status == nil then return done("could not run curl: " .. res.error, false) end
            local out = res.stdout or ""
            local body, code = out:match("^(.*)\n(%d%d%d)$")
            code = tonumber(code)
            if res.status ~= 0 then
                local errtext = (cache.read_file(p.progress_file) or ""):match("curl: %(%d+%)[^\r\n]*") or
                    ("curl exit " .. tostring(res.status))
                return done(errtext, RETRYABLE_CURL[res.status] == true)
            end
            if code ~= 200 then return done(error_message(body, code), RETRYABLE_HTTP[code] == true) end
            local j = utils.parse_json(body or "")
            if type(j) ~= "table" then return done("invalid JSON from transcription API", true) end
            done(nil, false, j)
        end)
    end
    with_retries(job, "transcribe", attempt, p.on_retry, cb)
end

--- Streaming chat completion.
-- p: { body (table), sse_file, on_progress(sse) , on_retry }
-- cb(err, content_string, sse)  -- err set for HTTP/stream errors and truncation
function M.chat_stream(job, p, cb)
    local auth_args, env = auth(job)
    if not auth_args then return cb(env) end
    local payload, jerr = utils.format_json(p.body)
    if not payload then return cb("could not encode request: " .. tostring(jerr)) end

    local function attempt(done)
        os.remove(p.sse_file)
        local sse = SSE.new(utils.parse_json)
        local offset = 0
        local function pump()
            local f = io.open(p.sse_file, "rb")
            if not f then return end
            f:seek("set", offset)
            local chunk = f:read("*a")
            f:close()
            if chunk and #chunk > 0 then
                -- the file may be a plain JSON error body; only SSE lines are parsed by sse
                offset = offset + #chunk
                sse:feed(chunk)
                if p.on_progress then p.on_progress(sse) end
            end
        end
        local args = append({ curl(), "-sS", "-N", "--max-time", "1800", "-o", p.sse_file,
            "-w", "%{http_code}" }, COMMON)
        append(args, auth_args)
        append(args, { "-H", "Content-Type: application/json", "--data-binary", "@-", M.BASE .. "/chat/completions" })
        local stop = job:every(0.25, pump)
        job:subprocess(args, { env = env, stdin = payload }, function(res)
            stop()
            if res.error and res.status == nil then return done("could not run curl: " .. res.error, false) end
            pump()
            sse:finish()
            if res.status ~= 0 then
                return done((res.stderr or ""):match("curl: %(%d+%)[^\r\n]*") or ("curl exit " .. tostring(res.status)),
                    RETRYABLE_CURL[res.status] == true)
            end
            local code = tonumber((res.stdout or ""):match("(%d%d%d)%s*$"))
            if code ~= 200 then
                return done(error_message(cache.read_file(p.sse_file), code), RETRYABLE_HTTP[code] == true)
            end
            if sse.error then
                local m = type(sse.error) == "table" and (sse.error.message or sse.error.code) or sse.error
                return done("stream error: " .. tostring(m), true)
            end
            if sse.finish_reason == "length" then
                return done("output truncated (max_tokens)", false, nil, sse)
            end
            local content = sse:content()
            if content == "" then return done("empty response", true) end
            done(nil, false, content, sse)
        end)
    end
    with_retries(job, "chat", attempt, p.on_retry, cb)
end

return M
