-- uosc integration: builds the menu and control-bar button data. Pure module (no mp.*).
local M = {}

M.TYPE = "auto_sub_translate"

local function cmd(...) return { "script-message-to", "auto_sub_translate", ... } end

--- st: { error, target, target_name, cached, transcript, can_save, saved = nil|"same"|"different",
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
    else
        -- status line: are there generated subtitles for this file already?
        local function status(title, icon)
            add({ title = title, icon = icon, selectable = false, bold = true, separator = true, value = "ignore" })
        end
        if st.cached then
            status(st.target_name .. " subtitles already generated", "check")
            add({ title = "Load existing subtitles", hint = "free", icon = "subtitles",
                value = cmd("generate", st.target) })
        elseif st.running_here then
            status("Generating subtitles…", "auto_awesome")
        else
            status("No " .. st.target_name .. " subtitles generated yet", "close")
            add({ title = "Generate new subtitles",
                hint = st.transcript and "paid, translation only" or "paid, uploads audio",
                icon = "auto_awesome", value = cmd("generate", st.target) })
        end

        -- Language list, hidden: only the default target_lang is offered.
        -- To bring it back, also uncomment the st.languages lines in main.lua.
        -- local langs = {}
        -- for _, l in ipairs(st.languages) do
        --     langs[#langs + 1] = { title = l.name, hint = l.cached and "cached" or l.code,
        --         active = l.code == st.target, value = cmd("generate", l.code) }
        -- end
        -- add({ id = "languages", title = "Translate to…", items = langs, separator = true })

        if st.cached then
            if not st.can_save then
                add({ title = "Save next to video", hint = "local files only", icon = "save",
                    selectable = false, muted = true, value = "ignore" })
            elseif st.saved == "same" then
                add({ title = "Saved next to video", icon = "check", selectable = false, muted = true, value = "ignore" })
            elseif st.saved == "different" then
                add({ title = "Save next to video", hint = "overwrites existing file", icon = "save",
                    value = cmd("save", st.target, "overwrite") })
            else
                add({ title = "Save next to video", icon = "save", value = cmd("save", st.target) })
            end
            add({ title = "Re-apply subtitle style", icon = "palette", value = cmd("rebuild-ass", st.target) })
        end
        if st.cached and not st.running_here then
            add({ title = "Regenerate from scratch", hint = "paid, uploads audio again", icon = "refresh",
                value = cmd("regenerate", st.target) })
        end
    end

    return { type = M.TYPE, title = "Auto subtitles", items = items }
end

function M.button(running)
    return { icon = "translate", active = running,
        tooltip = running and "Auto subtitles (running)" or "Auto subtitles", command = cmd("menu") }
end

return M
