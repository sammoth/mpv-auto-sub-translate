-- Test runner for the pure modules. Runs inside mpv for its LuaJIT + JSON:
--   mpv --no-config --idle=once --vo=null --ao=null --msg-level=all=no,run=info --script=test/run.lua
-- Writes rendered .ass files for the fixtures to $TEST_OUT (if set) for inspection.
local utils = require "mp.utils"

local script_dir = mp.get_script_directory and mp.get_script_directory() or nil
local root = os.getenv("TEST_ROOT") or "."
package.path = root .. "/scripts/auto-sub-translate/?.lua;" .. package.path

local segment = require "segment"
local ass = require "ass"
local hash = require "hash"
local langcodes = require "langcodes"
local translate = require "translate"
local SSE = require "sse"
local tu = require "textutil"

local failures, passes = 0, 0
local function check(cond, msg)
    if cond then passes = passes + 1 else failures = failures + 1; print("FAIL: " .. msg) end
end
local function eq(a, b, msg) check(a == b, msg .. " (got " .. tostring(a) .. ", want " .. tostring(b) .. ")") end

local function load_fixture(name)
    local f = assert(io.open(root .. "/test/fixtures/" .. name))
    local s = f:read("*a"); f:close()
    return assert(utils.parse_json(s))
end

local function dump_cues(name, cues)
    print(("--- %s: %d cues"):format(name, #cues))
    for _, c in ipairs(cues) do
        print(("  %3d [%7.2f-%7.2f] s%s %s"):format(c.id, c.start, c.end_, tostring(c.speaker), c.text))
    end
end

-- langcodes
eq(langcodes.to_iso1("jpn"), "ja", "jpn->ja")
eq(langcodes.to_iso1("ja-JP"), "ja", "ja-JP->ja")
eq(langcodes.to_iso1("ger"), "de", "ger->de")
eq(langcodes.to_iso1("Japanese"), "ja", "name->ja")
eq(langcodes.to_iso1("und"), nil, "und->nil")
eq(langcodes.name("fr"), "French", "fr name")
eq(langcodes.to_iso2("en"), "eng", "en->eng")
check(langcodes.no_space("ja") and not langcodes.no_space("en"), "no_space")

-- textutil
eq(tu.len("日本語abc"), 6, "utf8 len")
check(tu.is_punct("?") and tu.is_punct("！") and tu.is_punct("。") and not tu.is_punct("a?"), "is_punct")
check(tu.ends_sentence("down.") and tu.ends_sentence("行こう！") and not tu.ends_sentence("and,"), "ends_sentence")
check(tu.ends_sentence('he said "stop."'), "ends_sentence through quote")

-- hash
eq(hash.fnv64(""), hash.fnv64(""), "fnv deterministic")
check(hash.fnv64("a") ~= hash.fnv64("b"), "fnv differs")
eq(#hash.fnv64("hello"), 16, "fnv64 length")
-- FNV-1a 32 of "a" is 0xe40c292c
eq(hash.fnv64("a"):sub(1, 8), "e40c292c", "fnv1a32 known vector")
local k1 = hash.file_key(root .. "/test/fixtures/eng1_mai.json")
local k2 = hash.file_key(root .. "/test/fixtures/eng2_mai.json")
check(k1 and k2 and k1 ~= k2, "file keys differ: " .. tostring(k1) .. " " .. tostring(k2))

-- ass helpers
eq(ass.timestamp(3661.239), "1:01:01.23", "timestamp floor")
eq(ass.timestamp(3661.231, true), "1:01:01.24", "timestamp ceil")
eq(ass.timestamp(1.2, true), "0:00:01.20", "timestamp exact ceil")
eq(ass.escape("a{b}c\\d\ne"), "a\\{b\\}c＼d\\Ne", "escape")
eq(ass.wrap("short line", 42), "short line", "no wrap")
local w = ass.wrap("If the rain stops before lunch, we should walk down to the harbour together.", 42)
check(w:find("\n") and not w:find("\n.*\n"), "wrap two lines: " .. w)
local l1, l2 = w:match("^(.-)\n(.*)$")
check(math.abs(tu.len(l1) - tu.len(l2)) <= 12, "wrap balanced: " .. w)
local wj = ass.wrap("今日は友達と海に行って写真を撮ろうよ、天気がいいから絶対に楽しいはずだよ！早く行こう！", 20, true)
check(wj:find("\n"), "cjk wrap: " .. wj)
local rgb = ass.speaker_rgb(0)
check(rgb[1] > 150 and rgb[2] > 150 and rgb[3] > 150, "pastel is light")
local c0, c1 = ass.ass_color(ass.speaker_rgb(0)), ass.ass_color(ass.speaker_rgb(1))
check(c0 ~= c1, "speaker colours differ")
check(c0:match("^&H00%x%x%x%x%x%x$"), "ass colour format " .. c0)
local pdoc = ass.render({
    { start = 0, end_ = 1, text = "hi" },
    { start = 1, end_ = 2, text = "sign", kind = "sign", pos = { x = 0.5, y = 0.25 } },
}, { play_res_x = 608, margin_h = 30 })
check(pdoc:find("PlayResX: 608\n", 1, true), "portrait PlayResX")
check(pdoc:find("PlayResY: 1080\n", 1, true), "portrait PlayResY")
check(pdoc:find(",30,30,55,1\n", 1, true), "margin_h in style")
check(pdoc:find("{\\an5\\pos(304,270)}sign", 1, true), "sign pos uses PlayResX")
check(ass.style_signature({ play_res_x = 608 }) ~= ass.style_signature({ play_res_x = 1920 }), "signature tracks play_res_x")
check(ass.style_signature({ margin_h = 30 }) ~= ass.style_signature({ margin_h = 80 }), "signature tracks margin_h")

-- segmentation on fixtures
local out_dir = os.getenv("TEST_OUT")
local function render_fixture(name, opts)
    local tr = segment.merge_chunks({ { offset = 0, data = load_fixture(name .. "_mai.json") } })
    local cues = segment.build_cues(tr, opts)
    dump_cues(name, cues)
    for i, c in ipairs(cues) do
        check(c.end_ > c.start, name .. " cue " .. i .. " positive duration")
        check(c.end_ - c.start <= 8.5, name .. " cue " .. i .. " not too long (" .. (c.end_ - c.start) .. ")")
        if cues[i + 1] then check(c.end_ <= cues[i + 1].start, name .. " cue " .. i .. " no overlap") end
        check(tu.len(c.text) <= 84 + 2, name .. " cue " .. i .. " length")
    end
    local doc = ass.render(cues, { title = name, nospace = langcodes.no_space(tr.language) })
    if out_dir then
        local f = io.open(out_dir .. "/" .. name .. ".ass", "w"); f:write(doc); f:close()
    end
    return cues, tr, doc
end

local eng1 = render_fixture("eng1")
check(#eng1 >= 6, "eng1 cue count")
-- speaker change splits "Whoever does it," (spk2) from earlier lines
local speakers = {}
for _, c in ipairs(eng1) do speakers[c.speaker or -1] = true end
check(speakers[0] and speakers[1] and speakers[2] and speakers[3], "eng1 has 4 speakers")

local jp = render_fixture("jp1")
eq(#jp, 2, "jp1 splits at the pause")
eq(jp[1].text, "明日の朝は早いよ！", "jp1 joined without spaces, punctuation attached")

local fr = render_fixture("fr_synthetic")
check(#fr >= 8, "fr cue count")

local long, ltr = render_fixture("long12min")
-- The MAI segment before 36.2 spans a long silence; cues must not.
for _, c in ipairs(long) do
    check(not (c.start < 20 and c.end_ > 34), "long12min: no cue spanning the silence before 36s")
end
local found
for _, c in ipairs(long) do if c.text == "Wait a second." or c.text:match("^Wait a second") then found = c; break end end
check(found and found.start > 36 and found.start < 36.4, "long12min: 'Wait a second' starts at ~36.2")
-- detected language is English, but the Japanese part must still be joined without spaces
local jp_in_long
for _, c in ipairs(long) do if c.text:find("弁", 1, true) then jp_in_long = c; break end end
check(jp_in_long and not jp_in_long.text:find(" ", 1, true), "mixed-language CJK joined tightly: " .. tostring(jp_in_long and jp_in_long.text))

-- display width / CJK wrapping
eq(tu.width("abc日本"), 7, "width counts CJK double")
check(tu.join_tight("本", "を") and not tu.join_tight("dream", "を") and not tu.join_tight("a", "b"), "join_tight")
local cj = ass.wrap("今日は友達と海に行って、一緒に写真を撮ろうよね", 42)
check(cj:find("\n") ~= nil, "CJK line of 23 chars (width 46) wraps at 42: " .. cj)
local bad = false
for _, p in ipairs({ "、", "。", "！", "？" }) do if cj:find("\n" .. p, 1, true) then bad = true end end
check(not bad, "no line starts with closing punctuation: " .. cj)
local cj2 = ass.wrap("天気がいいから絶対に楽しいはずだよね、早く行こう", 20)
bad = false
for _, p in ipairs({ "、", "。", "！", "？" }) do if cj2:find("\n" .. p, 1, true) then bad = true end end
check(cj2:find("\n") and not bad, "punctuation kept on the previous line: " .. cj2)

-- merge_chunks: overlap handling + speaker renumbering
local a = { language = "en", duration = 10, words = {
    { word = "one", start = 1, ["end"] = 1.5, speaker = 1 },
    { word = "two", start = 8.5, ["end"] = 9, speaker = 0 } } }
local b = { language = "en", duration = 10, words = {
    { word = "two", start = 0.5, ["end"] = 1, speaker = 0 },
    { word = "three", start = 3, ["end"] = 3.5, speaker = 0 } } }
local m = segment.merge_chunks({ { offset = 0, keep_from = 0, keep_to = 9, data = a },
                                  { offset = 8, keep_from = 9, data = b } })
eq(#m.words, 3, "merge keeps 3 words")
eq(m.words[2].word, "two", "merge seam word from first chunk")
eq(m.words[1].speaker, 0, "renumber first speaker -> 0")
eq(m.words[3].speaker, 2, "chunk-2 speaker is distinct")
eq(m.duration, 18, "merged duration")

-- translate
local body = translate.build_body(eng1, { src = "en", tgt = "ja", model = "m", reasoning = "low",
    encode = utils.format_json })
check(type(body.messages[2].content) == "string", "user content encoded")
local decoded = utils.parse_json(body.messages[2].content)
eq(#decoded.cues, #eng1, "all cues sent")
eq(decoded.cues[1].t, "0:00:00", "timing hint")
check(decoded.cues[1].start == nil and decoded.cues[1].end_ == nil, "no raw timestamps sent")
eq(body.reasoning.effort, "low", "reasoning")
local res = { glossary = {}, cues = {} }
for i, c in ipairs(eng1) do if i ~= 3 then res.cues[#res.cues + 1] = { id = c.id, text = "T" .. c.id } end end
res.cues[#res.cues + 1] = { id = 999, text = "extra" }
local tr, missing = translate.validate(eng1, res)
eq(#missing, 1, "one missing")
eq(missing[1], eng1[3].id, "missing id")
eq(tr[eng1[1].id], "T" .. eng1[1].id, "translation mapped")
local todo, before = translate.repair_context(eng1, missing, tr, 2)
eq(#todo, 1, "repair todo"); eq(#before, 2, "repair context before")
eq(translate.last_id_in('{"glossary":[],"cues":[{"id":1,"text":"a"},{"id": 12,"te'), 12, "last_id_in")
local many = {}
for i = 1, 3200 do many[i] = { id = i, text = "x", start = i } end
local batches = translate.plan_batches(many, 1500, 700)
eq(#batches, 5, "batches (4x700 + 400)")
eq(#batches[5], 400, "tail batch")
local b2 = translate.plan_batches(many, 1500, 1000)
eq(#b2, 3, "small tail merged"); eq(#b2[3], 1200, "tail merged size")
eq(#translate.plan_batches(eng1, 1500, 700), 1, "single batch")

-- SSE
local sse = SSE.new(utils.parse_json)
sse:feed(': OPENROUTER PROCESSING\n\ndata: {"choices":[{"delta":{"reasoning":"hmm"}}]}\n\ndata: {"choices":[{"delta":{"content":"{\\"cu')
sse:feed('es\\":[]}"}}]}\n\ndata: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"cost":0.01}}\n\ndata: [DONE]\n')
sse:finish()
eq(sse:content(), '{"cues":[]}', "sse content across chunk boundary")
eq(sse.reasoning_len, 3, "sse reasoning len")
eq(sse.finish_reason, "stop", "sse finish")
check(sse.usage and sse.usage.cost == 0.01, "sse usage")
check(sse.done, "sse done")

-- ytdl (pure helpers) against yt-dlp JSON (invented video)
local ytdl = require "ytdl"
local yinfo = load_fixture("ytdl_video.json")
eq(ytdl.format_id_from_title("251 - audio only (medium)"), "251", "format id from title")
eq(ytdl.format_id_from_title("251-drc - audio only (medium, DRC)"), "251-drc", "format id with suffix")
eq(ytdl.format_id_from_title("English"), nil, "no format id")
eq(ytdl.pick_format(yinfo, "251 - audio only (medium)").format_id, "251", "pick selected track's format")
eq(ytdl.pick_format(yinfo, "140 - audio only (medium)").ext, "m4a", "pick 140 is m4a")
eq(ytdl.pick_format(yinfo, nil).format_id, "258", "fallback: requested audio-only format")
eq(ytdl.pick_format({ format_id = "18", acodec = "mp4a", vcodec = "avc1" }, nil).format_id, "18", "single muxed format")
eq(ytdl.pick_format({ formats = {} }, nil), nil, "nothing -> nil (yt-dlp picks)")
eq(ytdl.cache_key(yinfo), "yt-Youtube-TESTvideo01", "cache key")
check(ytdl.matches(yinfo, "https://www.youtube.com/watch?v=TESTvideo01"), "matches watch url")
check(ytdl.matches(yinfo, "https://youtu.be/TESTvideo01?t=30"), "matches short url by id")
check(not ytdl.matches(yinfo, "https://youtu.be/OTHERvideo2"), "different video doesn't match")
check(not ytdl.is_live(yinfo) and ytdl.is_live({ live_status = "is_live" }), "is_live")
local ra = ytdl.raw_option_args({ cookies = "/x/c.txt", ["no-check-certificates"] = "" })
eq(table.concat(ra, " "), "--cookies /x/c.txt --no-check-certificates", "raw option args")

-- uosc menu
local menu = require "menu"
local function find_item(st, title)
    st.target, st.target_name = "en", "English"
    for _, it in ipairs(menu.build(st).items) do if it.title == title then return it end end
end
local SAVE, GENERATE, LOAD = "Save next to video", "Generate new subtitles", "Load existing subtitles"
check(find_item({}, "No English subtitles generated yet"), "menu: status when nothing cached")
check(find_item({}, GENERATE) and not find_item({}, LOAD), "menu: generate when nothing cached")
check(find_item({ cached = true }, "English subtitles already generated"), "menu: status when cached")
check(find_item({ cached = true }, LOAD) and not find_item({ cached = true }, GENERATE), "menu: load when cached")
check(not find_item({}, SAVE) and not find_item({}, "Cancel"), "menu: no save/cancel when idle and uncached")
check(not find_item({}, "Translate to…"), "menu: language list hidden")
local here = { running = true, running_here = true }
check(find_item(here, "Cancel") and find_item(here, "Generating subtitles…"), "menu: status and cancel while running")
check(not find_item(here, GENERATE), "menu: no generate while running")
check(find_item({ running = true }, GENERATE), "menu: generate while another file's job runs")
check(not find_item({ running = true, running_here = true, cached = true }, "Regenerate from scratch"), "menu: no regenerate while running")
eq(#find_item({ cached = true, can_save = true }, SAVE).value, 4, "menu: plain save doesn't overwrite")
eq(find_item({ cached = true, can_save = true, saved = "different" }, SAVE).value[5], "overwrite", "menu: overwrite is explicit")
eq(find_item({ cached = true, can_save = true, saved = "same" }, SAVE), nil, "menu: already saved")
eq(find_item({ cached = true }, SAVE).selectable, false, "menu: can't save URLs")
eq(find_item({ error = "nothing is playing" }, "nothing is playing").selectable, false, "menu: error state")

print(("%d passed, %d failed"):format(passes, failures))
mp.command(failures == 0 and "quit 0" or "quit 1")
