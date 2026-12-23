-- Language code helpers: ISO-639-1 <-> ISO-639-2 <-> English names.
-- Pure module (no mp.*).
local M = {}

-- iso1 = { name, iso2 codes... }
local LANGS = {
    af = { "Afrikaans", "afr" }, ar = { "Arabic", "ara" }, bg = { "Bulgarian", "bul" },
    bn = { "Bengali", "ben" }, ca = { "Catalan", "cat" }, cs = { "Czech", "ces", "cze" },
    cy = { "Welsh", "cym", "wel" }, da = { "Danish", "dan" }, de = { "German", "deu", "ger" },
    el = { "Greek", "ell", "gre" }, en = { "English", "eng" }, es = { "Spanish", "spa" },
    et = { "Estonian", "est" }, eu = { "Basque", "eus", "baq" }, fa = { "Persian", "fas", "per" },
    fi = { "Finnish", "fin" }, fil = { "Filipino", "fil", "tgl" }, fr = { "French", "fra", "fre" },
    ga = { "Irish", "gle" }, gl = { "Galician", "glg" }, gu = { "Gujarati", "guj" },
    he = { "Hebrew", "heb" }, hi = { "Hindi", "hin" }, hr = { "Croatian", "hrv" },
    hu = { "Hungarian", "hun" }, hy = { "Armenian", "hye", "arm" }, id = { "Indonesian", "ind" },
    is = { "Icelandic", "isl", "ice" }, it = { "Italian", "ita" }, ja = { "Japanese", "jpn" },
    ka = { "Georgian", "kat", "geo" }, kk = { "Kazakh", "kaz" }, km = { "Khmer", "khm" },
    kn = { "Kannada", "kan" }, ko = { "Korean", "kor" }, lo = { "Lao", "lao" },
    lt = { "Lithuanian", "lit" }, lv = { "Latvian", "lav" }, mk = { "Macedonian", "mkd", "mac" },
    ml = { "Malayalam", "mal" }, mn = { "Mongolian", "mon" }, mr = { "Marathi", "mar" },
    ms = { "Malay", "msa", "may" }, my = { "Burmese", "mya", "bur" }, nb = { "Norwegian Bokmål", "nob" },
    ne = { "Nepali", "nep" }, nl = { "Dutch", "nld", "dut" }, no = { "Norwegian", "nor" },
    pa = { "Punjabi", "pan" }, pl = { "Polish", "pol" }, pt = { "Portuguese", "por" },
    ro = { "Romanian", "ron", "rum" }, ru = { "Russian", "rus" }, sk = { "Slovak", "slk", "slo" },
    sl = { "Slovenian", "slv" }, sq = { "Albanian", "sqi", "alb" }, sr = { "Serbian", "srp" },
    sv = { "Swedish", "swe" }, sw = { "Swahili", "swa" }, ta = { "Tamil", "tam" },
    te = { "Telugu", "tel" }, th = { "Thai", "tha" }, tr = { "Turkish", "tur" },
    uk = { "Ukrainian", "ukr" }, ur = { "Urdu", "urd" }, uz = { "Uzbek", "uzb" },
    vi = { "Vietnamese", "vie" }, zh = { "Chinese", "zho", "chi", "cmn", "yue" },
}

local BY_ISO2, BY_NAME = {}, {}
for iso1, t in pairs(LANGS) do
    for i = 2, #t do BY_ISO2[t[i]] = iso1 end
    BY_NAME[t[1]:lower()] = iso1
end

-- Languages written without spaces between words.
local NO_SPACE = { ja = true, zh = true, th = true, lo = true, km = true, my = true }

--- Normalise a language tag ("jpn", "ja", "ja-JP", "Japanese") to ISO-639-1, or nil.
function M.to_iso1(code)
    if type(code) ~= "string" or code == "" then return nil end
    local c = code:lower():gsub("_", "-")
    c = c:match("^([^-]+)") or c
    if LANGS[c] then return c end
    if BY_ISO2[c] then return BY_ISO2[c] end
    if BY_NAME[c] then return BY_NAME[c] end
    return nil
end

--- English name for a code, falling back to the code itself.
function M.name(code)
    local iso1 = M.to_iso1(code)
    return iso1 and LANGS[iso1][1] or tostring(code)
end

--- ISO-639-2 code (for track lang tags), falling back to the input.
function M.to_iso2(code)
    local iso1 = M.to_iso1(code)
    return iso1 and LANGS[iso1][2] or code
end

--- All known languages as { { code, name } }, sorted by name.
function M.list()
    local out = {}
    for iso1, t in pairs(LANGS) do out[#out + 1] = { code = iso1, name = t[1] } end
    table.sort(out, function(a, b) return a.name < b.name end)
    return out
end

function M.no_space(code)
    return NO_SPACE[M.to_iso1(code) or ""] == true
end

function M.same(a, b)
    local x, y = M.to_iso1(a), M.to_iso1(b)
    return x ~= nil and x == y
end

return M
