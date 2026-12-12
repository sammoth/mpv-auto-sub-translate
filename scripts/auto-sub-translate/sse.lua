-- Incremental parser for OpenRouter/OpenAI chat-completions SSE streams.
-- Pure module: the JSON decoder is injected.
local M = {}
M.__index = M

function M.new(json_decode)
    return setmetatable({
        decode = json_decode,
        buf = "",
        parts = {},
        content_len = 0,
        reasoning_len = 0,
        usage = nil,
        error = nil,
        finish_reason = nil,
        done = false,
        events = 0,
    }, M)
end

function M:_line(line)
    line = line:gsub("\r$", "")
    if line:sub(1, 6) ~= "data: " then return end -- comments (": OPENROUTER PROCESSING"), blank lines
    local payload = line:sub(7)
    if payload == "[DONE]" then self.done = true; return end
    local ev = self.decode(payload)
    if type(ev) ~= "table" then return end
    self.events = self.events + 1
    if ev.error then self.error = ev.error end
    if ev.usage then self.usage = ev.usage end
    local ch = ev.choices and ev.choices[1]
    if ch then
        local d = ch.delta or {}
        if type(d.content) == "string" and d.content ~= "" then
            self.parts[#self.parts + 1] = d.content
            self.content_len = self.content_len + #d.content
        end
        local r = d.reasoning
        if type(r) == "string" then self.reasoning_len = self.reasoning_len + #r end
        if type(d.reasoning_details) == "table" and type(r) ~= "string" then
            for _, rd in ipairs(d.reasoning_details) do
                if type(rd.text) == "string" then self.reasoning_len = self.reasoning_len + #rd.text end
            end
        end
        if ch.finish_reason and ch.finish_reason ~= "" then self.finish_reason = ch.finish_reason end
        if ch.error then self.error = ch.error end
    end
end

--- Feed raw bytes; complete lines are processed, the remainder is buffered.
function M:feed(chunk)
    if not chunk or chunk == "" then return end
    self.buf = self.buf .. chunk
    while true do
        local nl = self.buf:find("\n", 1, true)
        if not nl then break end
        self:_line(self.buf:sub(1, nl - 1))
        self.buf = self.buf:sub(nl + 1)
    end
end

--- Process any trailing unterminated line.
function M:finish()
    if self.buf ~= "" then self:_line(self.buf); self.buf = "" end
end

function M:content()
    if #self.parts > 1 then self.parts = { table.concat(self.parts) } end
    return self.parts[1] or ""
end

return M
