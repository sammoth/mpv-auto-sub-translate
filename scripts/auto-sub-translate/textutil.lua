-- Small UTF-8 / string helpers. Pure module (no mp.*).
local M = {}

local CHAR = "[%z\1-\127\194-\244][\128-\191]*"

function M.chars(s)
    local t = {}
    for c in s:gmatch(CHAR) do t[#t + 1] = c end
    return t
end

function M.len(s)
    local _, n = s:gsub(CHAR, "")
    return n
end

function M.trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Punctuation-only tokens (ASCII and common CJK / typographic punctuation).
local PUNCT = {
    ["。"] = true, ["、"] = true, ["！"] = true, ["？"] = true, ["，"] = true, ["："] = true,
    ["；"] = true, ["…"] = true, ["」"] = true, ["』"] = true, ["）"] = true, ["・"] = true,
    ["—"] = true, ["–"] = true, ["»"] = true, ["”"] = true, ["’"] = true,
}

function M.is_punct(s)
    if s == "" then return false end
    for _, c in ipairs(M.chars(s)) do
        if not (c:match("^[%p]$") or PUNCT[c]) then return false end
    end
    return true
end

local function codepoint(c)
    local b1, b2, b3, b4 = c:byte(1, 4)
    if not b1 then return 0 end
    if b1 < 0x80 then return b1 end
    if b1 < 0xE0 then return (b1 % 0x20) * 64 + (b2 or 0) % 64 end
    if b1 < 0xF0 then return (b1 % 0x10) * 4096 + ((b2 or 0) % 64) * 64 + (b3 or 0) % 64 end
    return (b1 % 0x08) * 262144 + ((b2 or 0) % 64) * 4096 + ((b3 or 0) % 64) * 64 + (b4 or 0) % 64
end

-- Scripts written without spaces between words (CJK, kana, Thai, Lao, Khmer, Myanmar)
-- plus CJK/fullwidth punctuation. Hangul is excluded: Korean uses spaces.
local function is_nospace_cp(cp)
    return (cp >= 0x3000 and cp <= 0x30FF) or (cp >= 0x3400 and cp <= 0x4DBF) or (cp >= 0x4E00 and cp <= 0x9FFF)
        or (cp >= 0xF900 and cp <= 0xFAFF) or (cp >= 0xFF00 and cp <= 0xFFEF) or (cp >= 0x20000 and cp <= 0x2FA1F)
        or (cp >= 0x0E00 and cp <= 0x0EFF) or (cp >= 0x1780 and cp <= 0x17FF) or (cp >= 0x1000 and cp <= 0x109F)
end

--- True if `a` followed by `b` should be joined without a space.
function M.join_tight(a, b)
    local ca, cb = M.chars(a), M.chars(b)
    if #ca == 0 or #cb == 0 then return false end
    return is_nospace_cp(codepoint(ca[#ca])) and is_nospace_cp(codepoint(cb[1]))
end

--- Display width in Latin-character units (CJK/fullwidth count 2).
function M.width(s)
    local w = 0
    for c in s:gmatch(CHAR) do
        local cp = codepoint(c)
        w = w + (((cp >= 0x1100 and cp <= 0x115F) or (cp >= 0x2E80 and cp <= 0xA4CF) or (cp >= 0xAC00 and cp <= 0xD7A3)
            or (cp >= 0xF900 and cp <= 0xFAFF) or (cp >= 0xFE30 and cp <= 0xFE4F) or (cp >= 0xFF00 and cp <= 0xFF60)
            or (cp >= 0xFFE0 and cp <= 0xFFE6) or (cp >= 0x20000 and cp <= 0x3FFFD)) and 2 or 1)
    end
    return w
end

--- True if the text is predominantly in a no-space script.
function M.mostly_nospace(s)
    local n, k = 0, 0
    for _, c in ipairs(M.chars(s)) do
        if not c:match("^%s$") then
            n = n + 1
            if is_nospace_cp(codepoint(c)) then k = k + 1 end
        end
    end
    return n > 0 and k / n > 0.5
end

local SENTENCE_END ={ ["."] = true, ["!"] = true, ["?"] = true, ["。"] = true, ["！"] = true,
    ["？"] = true, ["…"] = true }
local CLAUSE_END = { [","] = true, [";"] = true, [":"] = true, ["、"] = true, ["，"] = true,
    ["；"] = true, ["："] = true }

local function last_char(s)
    -- skip trailing closing quotes/brackets
    local cs = M.chars(s)
    for i = #cs, 1, -1 do
        local c = cs[i]
        if not (c == '"' or c == "'" or c == ")" or c == "」" or c == "』" or c == "”"
                or c == "’" or c == "»" or c == "）") then
            return c
        end
    end
    return ""
end

function M.ends_sentence(s) return SENTENCE_END[last_char(s)] == true end
function M.ends_clause(s) return CLAUSE_END[last_char(s)] == true end

return M
