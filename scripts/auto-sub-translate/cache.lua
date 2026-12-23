-- Cache layout and filesystem helpers.
--   <root>/<filekey>/meta.json
--   <root>/<filekey>/speech-*/transcript.json, ocr-*/ocr.jsonl     raw source data
--   <root>/<filekey>/translation-*/<lang>.json                     the translation
--   <root>/<filekey>/*/{source.ass, tr.<lang>.ass}                 renderings, per mode
--   <root>/bin/                            compiled OCR helper
--   <root>/tmp/<job-id>/...
local mp = require "mp"
local utils = require "mp.utils"
local msg = require "mp.msg"
local hash = require "hash"

local M = {}

M.SCHEMA = 1

local is_windows = package.config:sub(1, 1) == "\\"
M.is_windows = is_windows

local root_dir

function M.set_root(dir)
    root_dir = mp.command_native({ "expand-path", dir })
    if not root_dir or root_dir == "" then root_dir = dir end
    return root_dir
end

function M.root() return root_dir end

local function run_sync(args)
    return mp.command_native({ name = "subprocess", args = args, playback_only = false,
        capture_stdout = true, capture_stderr = true })
end

function M.exists(path) return utils.file_info(path) ~= nil end
function M.is_dir(path) local i = utils.file_info(path); return i ~= nil and i.is_dir end

function M.mkdirp(path)
    if M.is_dir(path) then return true end
    local r = is_windows and run_sync({ "cmd", "/d", "/c", "mkdir", path }) or run_sync({ "mkdir", "-p", path })
    if not M.is_dir(path) then
        msg.error("could not create directory " .. path .. ": " .. tostring(r and r.stderr))
        return false
    end
    return true
end

function M.rmtree(path)
    if not path or path == "" or not M.exists(path) then return end
    -- safety: only ever delete inside our root
    if not root_dir or path:sub(1, #root_dir) ~= root_dir then
        msg.warn("refusing to delete outside cache: " .. path)
        return
    end
    if is_windows then run_sync({ "cmd", "/d", "/c", "rmdir", "/s", "/q", path })
    else run_sync({ "rm", "-rf", path }) end
end

function M.read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

--- Write atomically: tmp file then rename.
function M.write_file(path, content)
    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "wb")
    if not f then return false, err end
    f:write(content)
    f:close()
    if is_windows then os.remove(path) end
    local ok, rerr = os.rename(tmp, path)
    if not ok then os.remove(tmp); return false, rerr end
    return true
end

function M.read_json(path)
    local s = M.read_file(path)
    if not s then return nil end
    return utils.parse_json(s)
end

function M.write_json(path, t)
    local s, err = utils.format_json(t)
    if not s then return false, err end
    return M.write_file(path, s)
end

--- Identity key for the media being played.
function M.media_key(path)
    if path:match("^%a[%w+.-]*://") then
        return hash.string_key("u", path)
    end
    local info = utils.file_info(path)
    if info and info.is_file then
        local key = hash.file_key(path)
        if key then return key end
    end
    return hash.string_key("p", path)
end

function M.entry_dir(key) return utils.join_path(root_dir, key) end

function M.source_dir(key, source_id) return utils.join_path(M.entry_dir(key), source_id) end

function M.paths(key, source_id, target)
    local sd = M.source_dir(key, source_id)
    local p = {
        entry = M.entry_dir(key),
        meta = utils.join_path(M.entry_dir(key), "meta.json"),
        dir = sd,
        transcript = utils.join_path(sd, "transcript.json"),
        cues = utils.join_path(sd, "cues.json"),
        source_ass = utils.join_path(sd, "source.ass"),
    }
    if target then
        p.tr_json = utils.join_path(sd, "tr." .. target .. ".json")
        p.tr_ass = utils.join_path(sd, "tr." .. target .. ".ass")
    end
    return p
end

function M.update_meta(key, fields)
    local path = utils.join_path(M.entry_dir(key), "meta.json")
    local meta = M.read_json(path) or { schema = M.SCHEMA, created = os.time() }
    for k, v in pairs(fields) do meta[k] = v end
    meta.updated = os.time()
    M.write_json(path, meta)
    return meta
end

--- True if the entry's schema is current (or the entry doesn't exist yet).
function M.schema_ok(key)
    local meta = M.read_json(utils.join_path(M.entry_dir(key), "meta.json"))
    return meta == nil or meta.schema == M.SCHEMA
end

function M.tmp_dir(job_id)
    local d = utils.join_path(utils.join_path(root_dir, "tmp"), string.format("%d-%d", os.time(), job_id))
    M.mkdirp(d)
    return d
end

--- Remove leftover temp dirs older than a day.
function M.sweep_tmp()
    local tmp = utils.join_path(root_dir, "tmp")
    local entries = utils.readdir(tmp, "dirs")
    if not entries then return end
    local now = os.time()
    for _, name in ipairs(entries) do
        local p = utils.join_path(tmp, name)
        local info = utils.file_info(p)
        if info and info.mtime and now - info.mtime > 86400 then M.rmtree(p) end
    end
end

return M
