-- Drives the progress panel with a simulated job (no API calls), for tuning the UI.
--   mpv --script=test/fake_job.lua FILE      (FAKE_FAIL=1 to end in an error)
local root = os.getenv("TEST_ROOT") or "."
package.path = root .. "/scripts/auto-sub-translate/?.lua;" .. package.path
local Job = require "job"
local ui = require "ui"

local opts = { progress_ui = "overlay", progress_position = os.getenv("FAKE_POS") or "top-left",
    progress_font = "Menlo", progress_font_size = 18 }
ui.init(opts)

local function run()
    local job = Job.new({ header = "ja → en", subtitle = "Some Film (2026) — 1080p", on_change = ui.job_changed })
    job:add_stage("audio", "audio")
    job:add_stage("transcribe", "transcribe")
    job:add_stage("translate", "translate")
    ui.show(job, 0)
    local dur = 6720
    local t = 0
    job:start("audio", { done = 0, total = dur, unit = "s" })
    job:every(0.1, function()
        t = t + 0.1
        if t < 3 then
            job:update("audio", { done = math.floor(dur * t / 3), note = t > 1.5 and "chunk 2/2" or "chunk 1/2" })
            if t > 1.5 and job:stage("transcribe").state == "pending" then job:start("transcribe", {}) end
            if t > 1.5 then job:update("transcribe", { done = 0, total = 2, unit = "chunks",
                note = string.format("uploading %d%%", math.floor((t - 1.5) / 1.5 * 100)) }) end
        elseif job:stage("audio").state == "running" then
            job:done_stage("audio", "1:52:00 · 26.9 MB · 2 chunks")
        elseif t < 5 then
            job:update("transcribe", { done = t > 4 and 1 or 0, total = 2, unit = "chunks", note = "waiting for MAI" })
        elseif job:stage("transcribe").state == "running" then
            job:done_stage("transcribe", "1380 lines · 6 speakers · Japanese")
            job:start("translate", { done = 0, total = 1380, unit = "lines", note = "thinking 0:00" })
        elseif t < 6.5 then
            job:update("translate", { note = string.format("thinking 0:%02d", math.floor(t - 5)) })
        elseif t < 10 then
            job:update("translate", { done = math.floor(1380 * (t - 6.5) / 3.5), note = false })
        else
            if os.getenv("FAKE_FAIL") then
                job:fail("translate", "HTTP 429: rate limited")
            else
                job:done_stage("translate", "1380 lines · English")
                job.cost = 0.37
                job:succeed("English subtitles ready")
            end
        end
    end)
end

mp.register_event("file-loaded", function() mp.add_timeout(0.2, run) end)
