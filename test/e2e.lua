-- End-to-end driver: run alongside the plugin, e.g.
--   mpv --vo=null --ao=null --pause --keep-open=always \
--       --script=scripts/auto-sub-translate --script=test/e2e.lua FILE
-- E2E_ACTIONS: comma-separated sequence run one after another, each waiting for the
-- previous job to finish: generate | regenerate | generate:<lang>[:<mode>] | cancel_after:<secs>[:<mode>]
--   | rebuild-ass:<lang>[:<mode>] | save:<lang>
-- Prints the sub track list after each step and quits at the end.
local msg = require "mp.msg"
local actions = {}
for a in (os.getenv("E2E_ACTIONS") or "generate"):gmatch("[^,]+") do actions[#actions + 1] = a end
local i = 0
local waiting = false

local function tracks()
    for _, t in ipairs(mp.get_property_native("track-list")) do
        if t.type == "sub" then
            print(string.format("  sub %d %s lang=%s title=%s %s", t.id, t.selected and "*" or " ",
                tostring(t.lang), tostring(t.title), tostring(t["external-filename"])))
        end
    end
end

local next_action
local function finished(why)
    if not waiting then return end
    waiting = false
    print("<< " .. why)
    tracks()
    mp.add_timeout(0.5, next_action)
end

next_action = function()
    i = i + 1
    local a = actions[i]
    if not a then print("E2E END"); mp.command("quit"); return end
    print(">> " .. a)
    local cmd, arg, mode = a:match("^([^:]+):?([^:]*):?(.*)$")
    if cmd == "cancel_after" then
        waiting = true
        mp.commandv("script-message-to", "auto_sub_translate", "regenerate", "", mode)
        mp.add_timeout(tonumber(arg) or 2, function()
            mp.commandv("script-message-to", "auto_sub_translate", "cancel")
            mp.add_timeout(1, function() finished("cancel sent") end)
        end)
        return
    end
    waiting = true
    mp.commandv("script-message-to", "auto_sub_translate", cmd, arg, mode)
    if not cmd:match("generate$") then mp.add_timeout(1.5, function() finished(cmd .. " sent") end) end
end

mp.enable_messages("info")
mp.register_event("log-message", function(e)
    if e.prefix ~= "auto_sub_translate" then return end
    print(string.format("   [%s] %s", e.level, e.text:gsub("\n$", "")))
    if e.text:match("^job done") then finished("done")
    elseif e.text:match("^loaded from cache") then finished("cache hit")
    elseif e.level == "error" then finished("error") end
end)

-- cache hits don't start a job; detect via the OSD-free path: a selected auto track appears
mp.observe_property("current-tracks/sub", "native", function(_, t)
    if waiting and t and tostring(t.title):match("%(auto%)$") and actions[i] and actions[i]:match("^generate") then
        mp.add_timeout(1.0, function() if waiting then finished("track selected") end end)
    end
end)

mp.register_event("file-loaded", function()
    if i == 0 then mp.add_timeout(0.3, next_action) end
end)
mp.add_timeout(600, function() print("E2E TIMEOUT"); mp.command("quit 2") end)
