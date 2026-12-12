-- Job / stage model. A job is an ordered list of stages; each stage carries
-- the progress fields the UI renders. Also owns subprocesses and timers so a
-- cancel stops everything.
local mp = require "mp"
local msg = require "mp.msg"

local M = {}
local Job = {}
Job.__index = Job

local next_id = 0

--- fields: { title, key, target, source_lang, on_change = fn(job) }
function M.new(fields)
    next_id = next_id + 1
    local job = setmetatable({
        id = next_id,
        token = {},
        stages = {},
        by_name = {},
        handles = {},
        timers = {},
        cancelled = false,
        state = "running",     -- running | done | failed | cancelled
        started = mp.get_time(),
        cost = 0,
        message = nil,
    }, Job)
    for k, v in pairs(fields or {}) do job[k] = v end
    return job
end

function Job:changed()
    if self.on_change then self.on_change(self) end
end

function Job:add_stage(name, label)
    local st = { name = name, label = label or name, state = "pending" }
    self.stages[#self.stages + 1] = st
    self.by_name[name] = st
    return st
end

function Job:stage(name) return self.by_name[name] end

local function apply(st, fields)
    for k, v in pairs(fields or {}) do st[k] = v end
end

function Job:start(name, fields)
    local st = self.by_name[name]
    st.state, st.started, st.finished = "running", mp.get_time(), nil
    st.done, st.total, st.detail, st.note = nil, nil, nil, nil
    apply(st, fields)
    self:changed()
end

function Job:update(name, fields)
    apply(self.by_name[name], fields)
    self:changed()
end

function Job:finish_stage(name, state, fields)
    local st = self.by_name[name]
    st.state = state
    st.finished = mp.get_time()
    if not st.started then st.started = st.finished end
    st.note = nil
    apply(st, fields)
    self:changed()
end

function Job:done_stage(name, detail) self:finish_stage(name, "done", { detail = detail }) end
function Job:cached_stage(name, detail) self:finish_stage(name, "cached", { detail = detail }) end
function Job:skip_stage(name, detail) self:finish_stage(name, "skipped", { detail = detail }) end

function Job:fail(name, err)
    if self.cancelled then return end
    err = tostring(err or "failed")
    msg.error(string.format("[%s] %s", name or "job", err))
    if name and self.by_name[name] then
        self:finish_stage(name, "failed", { detail = err })
    end
    self.state = "failed"
    self.message = (name and (name .. ": ") or "") .. err
    self:_teardown()
    self:changed()
    if self.on_end then self.on_end(self) end
end

function Job:succeed(message)
    if self.cancelled then return end
    self.state = "done"
    self.message = message
    self.ended = mp.get_time()
    msg.info(string.format("job done: %s (%.1fs, $%.4f)", tostring(message), self.ended - self.started, self.cost))
    self:_teardown()
    self:changed()
    if self.on_end then self.on_end(self) end
end

function Job:cancel()
    if self.state ~= "running" then return end
    self.cancelled = true
    self.state = "cancelled"
    self.message = "cancelled"
    self:_teardown()
    self:changed()
    if self.on_end then self.on_end(self) end
end

function Job:_teardown()
    for h in pairs(self.handles) do mp.abort_async_command(h) end
    self.handles = {}
    for t in pairs(self.timers) do t:kill() end
    self.timers = {}
    if self.cleanup then pcall(self.cleanup, self) end
    self.ended = self.ended or mp.get_time()
end

function Job:alive() return not self.cancelled and self.state == "running" end

--- Run a subprocess owned by this job. cb(res) with res = { status, stdout, stderr, killed, error }
-- Not called if the job has been cancelled.
function Job:subprocess(args, opts, cb)
    opts = opts or {}
    local cmd = {
        name = "subprocess",
        args = args,
        capture_stdout = true,
        capture_stderr = true,
        playback_only = false,
        stdin_data = opts.stdin,
        env = opts.env,
    }
    msg.debug("run: " .. table.concat(args, " "))
    local handle
    handle = mp.command_native_async(cmd, function(success, res, err)
        self.handles[handle] = nil
        if not self:alive() then return end
        res = res or {}
        if not success then res.error = err or res.error_string or "subprocess failed" end
        cb(res)
    end)
    self.handles[handle] = true
    return handle
end

--- Periodic timer owned by this job; returns a stop function.
function Job:every(interval, fn)
    local t
    t = mp.add_periodic_timer(interval, function()
        if not self:alive() then t:kill(); self.timers[t] = nil; return end
        fn()
    end)
    self.timers[t] = true
    return function() t:kill(); self.timers[t] = nil end
end

function Job:after(delay, fn)
    local t
    t = mp.add_timeout(delay, function()
        self.timers[t] = nil
        if self:alive() then fn() end
    end)
    self.timers[t] = true
end

function Job:add_cost(usage)
    if type(usage) == "table" and tonumber(usage.cost) then
        self.cost = self.cost + tonumber(usage.cost)
    end
end

function Job:elapsed()
    return (self.ended or mp.get_time()) - self.started
end

return M
