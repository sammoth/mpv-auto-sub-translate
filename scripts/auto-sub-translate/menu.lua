-- uosc integration: builds the menu and control-bar button data. Pure module (no mp.*).
local modes = require "modes"

local M = {}

M.TYPE = "auto_sub_translate"

local function cmd(...) return { "script-message-to", "auto_sub_translate", ... } end

local function upper(s) return s:sub(1, 1):upper() .. s:sub(2) end

local function line(title, hint, icon)
    return { title = title, hint = hint, icon = icon, selectable = false, muted = true, value = "ignore" }
end

--- Submenu that spells out what a plan (modes.plan) will do before anything is started.
local function steps(st, plan, action)
    local items = {}
    local function add(item) items[#items + 1] = item end
    if modes.has_speech(plan.work) then
        if plan.transcribe then add(line("Upload the audio and transcribe it", "paid", "cloud_upload"))
        else add(line("Use the saved transcript", "free", "check")) end
    end
    if modes.has_text(plan.work) then
        if plan.read then
            add(line((st.online and "Download the video and read" or "Read") .. " its signs + captions on this Mac", "free", "document_scanner"))
        else add(line("Use the saved signs + captions", "free", "check")) end
    end
    if plan.translate then
        local note = plan.work == "speech" and plan.transcribe and "paid, unless already " .. st.target_name or "paid"
        add(line("Translate " .. modes.NAMES[plan.work] .. (modes.has_speech(plan.work) and modes.has_text(plan.work) and " together" or ""), note, "translate"))
    else
        add(line("No translation: the speech is " .. st.target_name, "free", "check"))
    end
    if plan.replaces then
        add(line("Replaces the saved " .. modes.NAMES[plan.replaces] .. " translation", nil, "sync"))
    end
    if plan.work ~= plan.mode then
        add(line("Shows only " .. modes.NAMES[plan.mode] .. ", saves all of it", nil, "info"))
    end
    items[#items].separator = true
    local paid = plan.transcribe or plan.translate
    add({ title = "Start", hint = paid and "paid" or "free", icon = "play_arrow", bold = true,
        value = cmd(action, st.target, plan.mode) })
    return items, paid and "paid…" or "free…"
end

--- st: { error, target, target_name, online,
--        stored (mode of the saved translation), shown (mode of the subtitle on screen),
--        plans = { modes.plan() for each mode usable here },
--        current (mode that save, style and regenerate act on), current_ready, regenerate = plan,
--        can_save, saved = nil|"same"|"different",
--        running (a job that Cancel would stop), running_here (a job for the current file) }
function M.build(st)
    local items = {}
    local function add(item) items[#items + 1] = item end

    if st.running then
        add({ title = "Cancel", icon = "cancel", value = cmd("cancel") })
        add({ title = "Show/hide progress", icon = "visibility", value = cmd("toggle-progress"), separator = true })
    end

    if st.error then
        add({ title = st.error, icon = "error", selectable = false, muted = true, value = "ignore" })
        return { type = M.TYPE, title = "Auto subtitles", items = items }
    end

    local function status(title, icon)
        add({ title = title, icon = icon, selectable = false, bold = true, separator = true, value = "ignore" })
    end
    if st.running_here then
        status("Generating subtitles…", "auto_awesome")
    elseif st.stored then
        status("Saved in " .. st.target_name .. ": " .. modes.NAMES[st.stored], "check")
    else
        status("Nothing saved in " .. st.target_name .. " yet", "close")
    end

    for _, plan in ipairs(st.plans or {}) do
        local item = { id = "mode-" .. plan.mode, title = upper(modes.NAMES[plan.mode]), active = plan.mode == st.shown }
        if plan.load then
            item.hint, item.icon = plan.mode == st.shown and "showing" or "ready, free", "subtitles"
            item.value = cmd("generate", st.target, plan.mode)
            add(item)
        elseif not st.running_here then
            item.items, item.hint = steps(st, plan, "generate")
            item.icon = "auto_awesome"
            add(item)
        end
    end

    if st.current_ready then
        items[#items].separator = true
        local what = modes.NAMES[st.current]
        if not st.can_save then
            add({ title = "Save next to video", hint = "local files only", icon = "save",
                selectable = false, muted = true, value = "ignore" })
        elseif st.saved == "same" then
            add({ title = "Saved next to video", hint = what, icon = "check", selectable = false, muted = true, value = "ignore" })
        elseif st.saved == "different" then
            add({ title = "Save next to video", hint = what .. ", overwrites existing file", icon = "save",
                value = cmd("save", st.target, "overwrite", st.current) })
        else
            add({ title = "Save next to video", hint = what, icon = "save", value = cmd("save", st.target, "", st.current) })
        end
        add({ title = "Re-apply subtitle style", hint = "free", icon = "palette", value = cmd("rebuild-ass", st.target, st.current) })
        if not st.running_here and st.regenerate then
            local sub, hint = steps(st, st.regenerate, "regenerate")
            add({ id = "regenerate", title = "Regenerate " .. what .. " from scratch", hint = hint, icon = "refresh", items = sub })
        end
    end
    return { type = M.TYPE, title = "Auto subtitles", items = items }
end

function M.button(running)
    return { icon = "translate", active = running,
        tooltip = running and "Auto subtitles (running)" or "Auto subtitles", command = cmd("menu") }
end

return M
