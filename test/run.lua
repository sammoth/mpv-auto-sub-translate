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
    { start = 1, end_ = 2, text = "sign", kind = "text", box = { x = 0.4, y = 0.2, w = 0.2, h = 0.1 } },
}, { play_res_x = 608, margin_h = 30 })
check(pdoc:find("PlayResX: 608\n", 1, true), "portrait PlayResX")
check(pdoc:find("PlayResY: 1080\n", 1, true), "portrait PlayResY")
check(pdoc:find(",30,30,55,1\n", 1, true), "margin_h in style")
check(pdoc:find("{\\an5\\pos(304,270)}sign", 1, true), "text position uses PlayResX")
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

-- on-screen text: invented Korean captions with the kinds of misreadings real OCR output has
local ocrcues = require "ocrcues"
local function read(name) local f = assert(io.open(root .. "/test/fixtures/" .. name)); local s = f:read("*a"); f:close(); return s end
local samples, footer = ocrcues.parse(read("ko_captions_ocr.jsonl"), utils.parse_json)
eq(footer and footer.language, "ko", "ocr footer")
local ocr_cues = ocrcues.build(samples, { aspect = 16 / 9, duration = footer.duration })
dump_cues("ko_captions_ocr", ocr_cues)
local captions, title, by_text = {}, nil, {}
for _, c in ipairs(ocr_cues) do
    eq(c.kind, "text", "ocr: kind")
    if c.text == "Summer trip" then title = c elseif c.text ~= "CAFE MIRA" then captions[#captions + 1] = c end
    by_text[c.text] = (by_text[c.text] or 0) + 1
end
eq(#captions, 11, "ocr: one cue per caption")
for i, c in ipairs(captions) do
    check(c.end_ > c.start and (not captions[i + 1] or c.end_ <= captions[i + 1].start), "ocr: caption timing " .. i)
end
eq(by_text["조개를 줍다가 발견한 비밀 장소.jpg"], 1, "ocr: votes between flickering readings")
eq(by_text["배가 고프지만 식당이 멀어서 조금만 더 걷기로 했어요"], 1, "ocr: caption split into pieces is one cue")
eq(by_text["두 시간째 산책 중"], 1, "ocr: partial readings merged")
eq(by_text["도착..."], 1, "ocr: fade-in garbage dropped")
check(title and by_text["CAFE MIRA"], "ocr: title in mid-picture and sign are kept")
local t0 = {}
for _, c in ipairs(captions) do if c.text:find("^바람이") then t0 = c end end
check(t0.start and math.abs(t0.start - 25.6) < 0.15, "ocr: start located between main samples")

-- synthetic: two-line caption, logo, short clutter, digits
local syn = {}
for i = 0, 240 do
    local t, l = i * 0.5, { { "LOGO TV", 1, 0.85, 0.05, 0.1, 0.05 } }
    if t >= 10 and t <= 13 then
        l[#l + 1] = { "first line here", 1, 0.3, 0.78, 0.4, 0.05 }
        l[#l + 1] = { "and the second", 1, 0.35, 0.85, 0.3, 0.05 }
    end
    if t >= 20 and t <= 20.5 then l[#l + 1] = { "blink", 1, 0.1, 0.3, 0.1, 0.05 } end
    if t >= 30 and t <= 35 then l[#l + 1] = { "12345", 1, 0.1, 0.3, 0.1, 0.05 } end
    if t >= 40 and t <= 45 then l[#l + 1] = { "出口", 0.5, 0.1, 0.3, 0.1, 0.05 } end
    syn[#syn + 1] = { t = t, l = l }
end
local sc = ocrcues.build(syn, { aspect = 16 / 9, duration = 120 })
eq(#sc, 2, "ocr: logo, blink and digits dropped")
eq(sc[1] and sc[1].text, "first line here\nand the second", "ocr: two-line caption is one cue")
eq(sc[2] and sc[2].text, "出口", "ocr: sign kept")
eq(#ocrcues.build({}, {}), 0, "ocr: no samples")
check(ocrcues.similarity("영상. mov", "영상.mov") == 1, "ocr: similarity ignores spacing")
local _, no_footer = ocrcues.parse('{"t":1,"l":[]}\n', utils.parse_json)
eq(no_footer, nil, "ocr: incomplete output has no footer")

-- placement of on-screen text translations
local box = { x = 0.4, y = 0.85, w = 0.2, h = 0.05 }
local od = ass.render({ { start = 0, end_ = 1, text = "hello", kind = "text", box = box } }, { caption_position = "above" })
check(od:find(",Default,,0,0,0,,{\\an5\\pos(960,885)}hello", 1, true), "caption goes above the original")
od = ass.render({ { start = 0, end_ = 1, text = "hello", kind = "text", box = box } }, { caption_position = "cover" })
check(od:find("{\\an5\\pos(960,945)}hello", 1, true) and not od:find("\\p1", 1, true), "caption goes over the original, without a box")
for _, position in ipairs({ "above", "cover" }) do
    for _, y in ipairs({ 0, 0.01, 0.03, 0.5, 0.97 }) do
        od = ass.render({ { start = 0, end_ = 1, text = "a fairly long sign text", kind = "text", box = { x = 0, y = y, w = 0.05, h = 0.03 } } },
            { caption_position = position })
        local sx, sy = od:match("{\\an5\\pos%((%d+),(%d+)%)}")
        sx, sy = tonumber(sx), tonumber(sy)
        check(sx > 300 and sy - 27 >= 0 and sy + 27 <= 1080, "text stays inside the picture: " .. position .. " " .. y .. " -> " .. sy)
        if position == "above" then
            check(sy + 27 <= y * 1080 or sy - 27 >= (y + 0.03) * 1080, "above: the original stays visible: " .. y .. " -> " .. sy)
            check(y < 0.05 or sy < y * 1080, "above: only goes below if there's no room above: " .. y)
        end
    end
end
od = ass.render({ { start = 0, end_ = 1, text = "", kind = "text", box = box } }, { caption_position = "cover" })
check(not od:find("Dialogue:", 1, true), "text the translator left out isn't shown")

od = ass.render({ { start = 0, end_ = 2, text = "spoken" }, { start = 1, end_ = 3, text = "hello", kind = "text", box = box },
    { start = 4, end_ = 5, text = "later" } }, { caption_position = "above" })
check(od:find("{\\an2\\pos(960,1032)}spoken", 1, true), "speech goes below a caption if it fits")
check(od:find(",,later", 1, true), "other speech stays at the bottom")
do -- where speech goes: { y (nil = the normal place), whole document }
    local function speech_y(others, o, speech)
        local cues = { speech or { start = 1, end_ = 3, text = "spoken" } }
        for _, c in ipairs(others) do c.start, c.end_ = c.start or 0, c.end_ or 4; table.insert(cues, c.start < 1 and 1 or #cues + 1, c) end
        local doc = ass.render(cues, o or {})
        return tonumber(doc:match("\\an2\\pos%(%d+,(%d+)%)}spoken")), doc
    end
    local function at(kind, x, y, w, h, text) return { kind = kind, text = text or "hello", box = { x = x, y = y, w = w, h = h } } end
    eq(speech_y({ at("text", 0.3, 0.72, 0.4, 0.05) }), nil, "speech: stays at the bottom below a high caption")
    eq(speech_y({ at("text", 0.1, 0.7, 0.8, 0.03) }, { play_res_x = 608 }), nil, "speech: stays below a caption in a portrait video")
    local long = { start = 1, end_ = 3, text = "spoken " .. ("words "):rep(14) }
    local _, small = speech_y({ at("text", 0.1, 0.73, 0.8, 0.03) }, { play_res_x = 608 }, long)
    local sy = tonumber(small:match("pos%(304,(%d+)%)\\fs%d+}spoken"))
    check(sy and sy >= 1025, "speech: gets smaller to stay below in a portrait video: " .. tostring(sy))
    eq(speech_y({ at("text", 0.4, 0.9, 0.2, 0.05) }), 966, "speech: above a caption without room below")
    eq(speech_y({ at("text", 0.4, 0.88, 0.2, 0.08) }, { caption_position = "above" }), 884, "speech: above low text and its translation")
    eq(speech_y({ at("text", 0, 0.88, 0.1, 0.08) }), nil, "speech: a sign in the corner isn't in the way")
    eq(speech_y({ at("text", 0.4, 0.88, 0.2, 0.08, "") }), nil, "speech: untranslated signs don't matter")
    local brief = at("text", 0.4, 0.9, 0.2, 0.05); brief.start, brief.end_ = 2.9, 5
    eq(speech_y({ brief }), nil, "speech: a momentary overlap doesn't move it")
    local y, doc = speech_y({ at("text", 0.4, 0.9, 0.2, 0.05), { start = 2, end_ = 4, text = "reply" } })
    eq(y, 966, "speech: first of two lines")
    eq(tonumber(doc:match("pos%(%d+,(%d+)%)}reply")), 906, "speech: simultaneous moved lines don't overlap")
end
do -- captions close together, placed over their originals
    local function cap(y, text, s, e) return { start = s or 0, end_ = e or 4, kind = "text", text = text, box = { x = 0.3, y = y, w = 0.4, h = 0.03 } } end
    local function spots(cues)
        local t = {}
        for y, tags, text in ass.render(cues, {}):gmatch("\\an5\\pos%(%d+,(%d+)%)([^}]*)}([^\n]+)") do
            t[text] = { y = tonumber(y), size = tonumber(tags:match("\\fs(%d+)")) or 54 }
        end
        return t
    end
    local function apart(t) return t.two.y - t.one.y >= (t.one.size + t.two.size) / 2 - 1 end
    local t = spots({ cap(0.8, "one"), cap(0.84, "two") })
    check(apart(t) and t.one.size == t.two.size and t.one.size < 54, "captions: close ones get smaller alike")
    eq(t.one.y, 880, "captions: and stay over the originals")
    t = spots({ cap(0.8, "one"), cap(0.81, "two", 1, 3) })
    check(apart(t), "captions: moved apart if smaller isn't enough")
    t = spots({ cap(0.8, "one"), cap(0.87, "two") })
    check(t.one.size == 54 and t.two.size == 54, "captions: full size when there is room")
    t = spots({ cap(0.8, "one", 0, 2), cap(0.8, "two", 2, 4) })
    check(t.one.y == t.two.y and t.two.size == 54, "captions: consecutive ones don't affect each other")
end
do -- above: translations keep clear of each other and of all originals, whatever comes later
    local function text(y, s, e, t) return { start = s, end_ = e, kind = "text", text = t, box = { x = 0.4, y = y, w = 0.2, h = 0.05 } } end
    local cues = { text(0.3, 0, 4, "one"), text(0.36, 0, 4, "two"), text(0, 1, 3, "three"), text(0.8, 8, 9, "late") }
    local boxes = {}
    for y, tags in ass.render(cues, { caption_position = "above" }):gmatch("\\pos%(960,(%d+)%)([^}]*)}") do
        local h = tonumber(tags:match("\\fs(%d+)")) or 54
        boxes[#boxes + 1] = { tonumber(y) - h / 2, tonumber(y) + h / 2 }
    end
    eq(#boxes, 4, "above: all shown")
    for i = 1, 3 do for j = 1, 3 do
        local o = cues[j].box
        check(boxes[i][2] <= o.y * 1080 + 1 or boxes[i][1] >= (o.y + o.h) * 1080 - 1, "above: " .. i .. " is clear of original " .. j)
        check(i == j or boxes[i][2] <= boxes[j][1] + 1 or boxes[i][1] >= boxes[j][2] - 1, "above: " .. i .. " is clear of translation " .. j)
    end end
end
do
    local m = "speech+text"
    local p = translate.build_body(ocr_cues, { tgt = "en", model = "m", mode = m, encode = utils.format_json }).messages[1].content
    check(p:find("OCR", 1, true) and p:find("speech recognition", 1, true), "prompt describes both sources: " .. m)
end

-- translating on-screen text
local ob = translate.build_body(ocr_cues, { tgt = "en", model = "m", mode = "text", encode = utils.format_json })
check(ob.messages[1].content:find("OCR", 1, true) and not ob.messages[1].content:find("speech recognition", 1, true), "ocr prompt")
eq(utils.parse_json(ob.messages[2].content).cues[1].kind, ocr_cues[1].kind, "kind is sent")
check(not body.messages[1].content:find("OCR", 1, true), "speech prompt unchanged")
local vt, vm = translate.validate({ { id = 1, text = "SPAR", kind = "text" }, { id = 2, text = "hi" }, { id = 3, text = "x", kind = "text" } },
    { cues = { { id = 1, text = "" }, { id = 2, text = "" } } })
eq(vt[1], "", "empty sign accepted"); eq(table.concat(vm, ","), "2,3", "empty speech and absent sign are missing")

-- modes: one stored translation, extracted from or extended
local modes = require "modes"
local sp = modes.source("speech", { { start = 1, end_ = 2, text = "a", speaker = 0 }, { start = 5, end_ = 6, text = "b" } }, "ko")
local tx = modes.source("text", { { start = 1, end_ = 2, text = "sign", kind = "text" }, { start = 3, end_ = 4, text = "cap", kind = "text" } }, "ko")
local function texts(mode)
    local t = {}
    for i, c in ipairs(modes.combine(mode, { speech = sp, text = tx })) do eq(c.id, i, "combine numbers cues"); t[i] = c.key .. ":" .. c.text end
    return table.concat(t, " ")
end
eq(texts("speech"), "s1:a s2:b", "combine speech")
eq(texts("text"), "t1:sign t2:cap", "combine text")
eq(texts("speech+text"), "s1:a t1:sign t2:cap s2:b", "combine speech+text")
check(sp.cues[1].id == nil, "combine doesn't change its input")

local both = { speech = sp, text = tx }
local function stored(mode, stale)
    local fp = { speech = modes.has_speech(mode) and sp.fingerprint or nil, text = modes.has_text(mode) and tx.fingerprint or nil }
    if stale then fp[stale] = "old" end
    return { mode = mode, sources = fp }
end
local function mplan(mode, o)
    o = o or {}
    return modes.plan({ mode = mode, force = o.force, stored = o.stored, sources = o.sources or both,
        usable = o.usable or function() return true end, same = o.same or function() return false end })
end
local function plan(mode, o)
    local p = mplan(mode, o)
    if p.load then return "load" end
    return p.work .. (p.transcribe and " transcribe" or "") .. (p.read and " read" or "") .. (p.translate and " translate" or "")
end
for _, c in ipairs({
    -- stored, requested, result
    { "speech+text", "speech", "load" }, { "speech+text", "text", "load" }, { "speech+text", "speech+text", "load" },
    { "speech", "speech", "load" }, { "text", "text", "load" },
    { "speech", "text", "speech+text translate" }, { "text", "speech", "speech+text translate" },
    { "speech", "speech+text", "speech+text translate" }, { "text", "speech+text", "speech+text translate" },
}) do eq(plan(c[2], { stored = stored(c[1]) }), c[3], "plan: have " .. c[1] .. ", want " .. c[2]) end
eq(plan("speech", { sources = {} }), "speech transcribe translate", "plan: nothing cached")
eq(plan("speech+text", { sources = {} }), "speech+text transcribe read translate", "plan: nothing cached, everything")
eq(plan("speech", { stored = stored("text"), sources = { text = tx } }), "speech+text transcribe translate", "plan: text cached, speech wanted")
eq(plan("speech", { stored = stored("speech+text"), force = true }), "speech+text transcribe translate", "plan: regenerate keeps the rest")
eq(plan("text", { stored = stored("speech+text"), force = true }), "speech+text read translate", "plan: regenerate text")
eq(plan("speech", { stored = stored("speech+text", "speech") }), "speech+text translate", "plan: transcript changed")
eq(plan("text", { stored = stored("speech+text", "speech") }), "load", "plan: other source changed")
eq(plan("speech", { same = function() return true end }), "speech", "plan: speech in the target language is free")
eq(plan("speech", { stored = stored("text"), usable = function(m) return m == "speech" end }), "speech translate", "plan: union not usable here")

-- prompt for mixed kinds
local mixed = modes.combine("speech+text", both)
local mb = translate.build_body(mixed, { tgt = "en", model = "m", mode = "speech+text", encode = utils.format_json })
local mc = utils.parse_json(mb.messages[2].content).cues
eq(mc[1].kind .. " " .. mc[2].kind .. " " .. mc[3].kind, "speech text text", "every cue has its kind")
check(mb.messages[1].content:find("SAME kind", 1, true) and not mb.messages[1].content:find("ADJACENT", 1, true), "no moving words between kinds")
check(body.messages[1].content:find("ADJACENT", 1, true) and not body.messages[1].content:find("SAME kind", 1, true), "speech-only prompt unchanged")
check(not mb.messages[1].content:find("context only: return an empty", 1, true), "speech is translated")
mb = translate.build_body(mixed, { tgt = "en", model = "m", mode = "speech+text", speech_done = true, encode = utils.format_json })
check(mb.messages[1].content:find("already in English and are there as context only", 1, true), "speech as context only")
local _, dm = translate.validate({ { id = 1, text = "hi", done = true } }, { cues = { { id = 1, text = "" } } })
eq(#dm, 0, "empty context-only speech accepted")

-- on-screen text that only repeats the speech
local function cue_schema(b) return b.response_format.json_schema.schema.properties.cues.items end
check(mb.messages[1].content:find("repeats_speech", 1, true) and cue_schema(mb).properties.repeats_speech, "repeats are asked for with speech + text")
eq(table.concat(cue_schema(mb).required, ","), "id,repeats_speech,text", "strict schema requires the flag")
for name, b in pairs({ speech = body, text = ob }) do
    check(not b.messages[1].content:find("repeats_speech", 1, true) and not cue_schema(b).properties.repeats_speech, "no repeats asked for: " .. name)
end
local rt, rm, _, rep = translate.validate(mixed, { cues = { { id = 1, text = "A", repeats_speech = true },
    { id = 2, text = "SIGN", repeats_speech = false }, { id = 3, text = "CAP", repeats_speech = true }, { id = 4, text = "B", repeats_speech = false } } })
eq(#rm, 0, "repeats aren't missing"); eq(rt[3], "CAP", "repeats keep their translation")
check(rep[3] and not rep[1] and not rep[2] and not rep[4], "only on-screen text can be a repeat")
local function filled(mode, hide, repeats)
    local t, cues = {}, modes.combine(mode, both)
    modes.fill(mode, cues, { texts = { s1 = "A", s2 = "B", t1 = "SIGN", t2 = "CAP" }, repeats = repeats }, hide)
    for i, c in ipairs(cues) do t[i] = c.text end
    return table.concat(t, "|")
end
eq(filled("speech+text", true, { t2 = true }), "A|SIGN||B", "repeats are hidden next to speech")
eq(filled("speech+text", false, { t2 = true }), "A|SIGN|CAP|B", "repeats can be kept")
eq(filled("text", true, { t2 = true }), "SIGN|CAP", "text mode shows everything")
eq(filled("speech+text", true, nil), "A|SIGN|CAP|B", "older translations have no marks")

-- uosc menu
local menu = require "menu"
local function find_in(items, title)
    for _, it in ipairs(items or {}) do if it.title == title then return it end end
end
local function build(st)
    st.target, st.target_name = "en", "English"
    return menu.build(st).items
end
local function titles(item)
    local t = {}
    for i, it in ipairs(item and item.items or {}) do t[i] = it.title end
    return table.concat(t, " | ")
end
local m1 = build({ plans = { mplan("speech", { sources = {} }), mplan("speech+text", { sources = {} }) } })
check(find_in(m1, "Nothing saved in English yet"), "menu: status when nothing saved")
local item = find_in(m1, "Speech")
eq(item.value, nil, "menu: a paid choice doesn't start right away")
eq(item.hint, "paid…", "menu: paid is visible up front")
eq(titles(item), "Upload the audio and transcribe it | Translate speech | Start", "menu: speech steps")
eq(table.concat(find_in(item.items, "Start").value, " "), "script-message-to auto_sub_translate generate en speech", "menu: start command")
eq(titles(find_in(m1, "Speech + on-screen text")), "Upload the audio and transcribe it | Read its text on this Mac | " ..
    "Translate speech + on-screen text together | Start", "menu: speech+text steps")
local m2 = build({ stored = "text", shown = "text", current = "text", current_ready = true, can_save = true,
    plans = { mplan("speech", { stored = stored("text"), sources = { text = tx } }), mplan("text", { stored = stored("text") }) },
    regenerate = mplan("text", { stored = stored("text"), force = true }) })
check(find_in(m2, "Saved in English: on-screen text"), "menu: says what is saved")
eq(titles(find_in(m2, "Speech")), "Upload the audio and transcribe it | Use the saved on-screen text | " ..
    "Translate speech + on-screen text together | Replaces the saved on-screen text translation | " ..
    "Shows only speech, saves all of it | Start", "menu: combining with what's saved is spelled out")
eq(find_in(m2, "On-screen text").hint, "showing", "menu: marks what is showing")
check(find_in(m2, "On-screen text").value and find_in(m2, "On-screen text").active, "menu: free choices load right away")
eq(titles(find_in(m2, "Regenerate on-screen text from scratch")), "Read its text on this Mac | Translate on-screen text | " ..
    "Replaces the saved on-screen text translation | Start", "menu: regenerate steps")
local SAVE = "Save next to video"
check(find_in(m2, SAVE).value[5] ~= "overwrite", "menu: plain save doesn't overwrite")
local function saving(o)
    o.stored, o.current, o.current_ready, o.plans = "speech", "speech", true, { mplan("speech", { stored = stored("speech") }) }
    return build(o)
end
eq(find_in(saving({ can_save = true, saved = "different" }), SAVE).value[5], "overwrite", "menu: overwrite is explicit")
eq(find_in(saving({ can_save = true, saved = "same" }), SAVE), nil, "menu: already saved")
eq(find_in(saving({}), SAVE).selectable, false, "menu: can't save URLs")
check(not find_in(m1, SAVE) and not find_in(m1, "Cancel"), "menu: no save/cancel when idle and nothing saved")
local m3 = build({ running = true, running_here = true, plans = { mplan("speech", { sources = {} }) } })
check(find_in(m3, "Cancel") and find_in(m3, "Generating subtitles…") and not find_in(m3, "Speech"), "menu: while running")
eq(find_in(build({ error = "nothing is playing" }), "nothing is playing").selectable, false, "menu: error state")

print(("%d passed, %d failed"):format(passes, failures))
mp.command(failures == 0 and "quit 0" or "quit 1")
