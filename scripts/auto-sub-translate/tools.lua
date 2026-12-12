-- Resolving external executables from options: a bare name is looked up in
-- mpv's PATH by the subprocess call; anything with a path separator is
-- expanded with mpv's path rules (so ~/ and ~~/ work).
local mp = require "mp"

local M = {}

function M.find(name)
    if name:find("[/\\]") then
        return mp.command_native({ "expand-path", name })
    end
    return name
end

return M
