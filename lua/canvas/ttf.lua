--- OpenType font parsing in Lua for `canvas.font.truetype`: TrueType
--- (`glyf`) outlines here, and CFF outlines through `canvas.cff`.

local Cff = require 'canvas.cff'
local Path = require 'canvas.path'

local M = {}

local function need(s, pos, size)
  if pos < 0 or pos + size > #s then error('font.truetype: truncated font data', 0) end
end

--- @param s string
--- @param pos integer 0-based byte offset
--- @return integer
local function u16(s, pos)
  need(s, pos, 2)
  local a, b = s:byte(pos + 1, pos + 2)
  return a * 256 + b
end

--- @param s string
--- @param pos integer
--- @return integer
local function i16(s, pos)
  local v = u16(s, pos)
  return v >= 32768 and v - 65536 or v
end

--- @param s string
--- @param pos integer
--- @return integer
local function u32(s, pos)
  need(s, pos, 4)
  local a, b, c, d = s:byte(pos + 1, pos + 4)
  return ((a * 256 + b) * 256 + c) * 256 + d
end

--- @param s string
--- @param pos integer
--- @return integer
local function u8(s, pos)
  need(s, pos, 1)
  return s:byte(pos + 1)
end

--- @param s string
--- @param pos integer
--- @return integer
local function i8(s, pos)
  local v = u8(s, pos)
  return v >= 128 and v - 256 or v
end

--- @param flags integer
--- @param bit integer Power of two.
--- @return boolean
local function has_bit(flags, bit) return flags % (bit * 2) >= bit end

--- @class canvas.TtfPoint
--- @field x number
--- @field y number
--- @field on boolean Whether the point is on-curve.

--- @class canvas.TtfFont
--- @field _s string Font bytes.
--- @field _tables table<string, integer> Table directory offsets by tag.
--- @field units_per_em integer
--- @field index_to_loc integer `loca` format: 0 short, 1 long.
--- @field num_glyphs integer
--- @field ascent integer
--- @field descent integer Negative.
--- @field line_gap integer
--- @field num_hmetrics integer
--- @field _adv_cache table<integer, integer>
--- @field _simple_cache table<integer, any> Decoded simple glyphs, or false for none.
--- @field _cmap integer?
--- @field _cmap_format integer
--- @field _seg_count integer
--- @field _end_code integer
--- @field _start_code integer
--- @field _id_delta integer
--- @field _id_range integer
--- @field _n_groups integer
--- @field _groups integer
--- @field _kern table<integer, integer>
--- @field _gpos canvas.TtfPairPos[][] Each kern lookup's PairPos subtables.
--- @field _cff canvas.Cff? The CFF outlines, when the font has no `glyf` table.
local Font = {}
Font.__index = Font

--- @param s string
--- @param index integer
--- @return integer
local function face_offset(s, index)
  if s:sub(1, 4) == 'ttcf' then
    local count = u32(s, 8)
    if index >= count then
      error(
        ('font.truetype: face index %d out of range (collection has %d faces)'):format(index, count),
        0
      )
    end
    return u32(s, 12 + index * 4)
  elseif index ~= 0 then
    error('font.truetype: face index given but the font is not a collection', 0)
  end
  return 0
end

--- @param s string
--- @param index integer
--- @return integer face
--- @return table<string, integer> tables
local function face_tables(s, index)
  local face = face_offset(s, index)
  local tables = {} --- @type table<string, integer>
  local num = u16(s, face + 4)
  for i = 0, num - 1 do
    local rec = face + 12 + i * 16
    tables[s:sub(rec + 1, rec + 4)] = u32(s, rec + 8)
  end
  return face, tables
end

--- @param cp integer
--- @return string
local function utf8_of(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
  elseif cp < 0x10000 then
    return string.char(
      0xE0 + math.floor(cp / 4096),
      0x80 + math.floor(cp / 64) % 64,
      0x80 + cp % 64
    )
  end
  cp = cp - 0x10000
  return string.char(
    0xF0 + math.floor(cp / 262144),
    0x80 + math.floor(cp / 4096) % 64,
    0x80 + math.floor(cp / 64) % 64,
    0x80 + cp % 64
  )
end

--- @param s string
--- @param pos integer
--- @param len integer
--- @return string
local function utf16be(s, pos, len)
  local out = {}
  local i = 0
  while i + 1 < len do
    local unit = u16(s, pos + i)
    i = i + 2
    local cp
    if unit >= 0xD800 and unit < 0xDC00 and i + 1 < len then
      local low = u16(s, pos + i)
      if low >= 0xDC00 and low < 0xE000 then
        cp = 0x10000 + (unit - 0xD800) * 1024 + (low - 0xDC00)
        i = i + 2
      end
    end
    out[#out + 1] = utf8_of(cp or unit)
  end
  return table.concat(out)
end

--- A face's names: family (the typographic family when the font has
--- one), subfamily, and full name.
--- @class canvas.TtfNames
--- @field family? string
--- @field subfamily? string
--- @field full? string

--- The names in one `name` table. Windows records win over Unicode
--- records, which win over Mac records; the English (language 0x409)
--- record wins within Windows records.
--- @param s string The `name` table's bytes.
--- @return canvas.TtfNames
local function parse_names(s)
  local want = { [1] = 'family', [2] = 'subfamily', [4] = 'full', [16] = 'typographic' }
  local found, best = {}, {} --- @type table<string, string>, table<string, integer>
  local strings = u16(s, 4)
  for i = 0, u16(s, 2) - 1 do
    local rec = 6 + i * 12
    local key = want[u16(s, rec + 6)]
    local platform, lang = u16(s, rec), u16(s, rec + 4)
    local score = platform == 3 and (lang == 0x409 and 4 or 3)
      or platform == 0 and 2
      or platform == 1 and 1
      or 0
    if key and score > (best[key] or -1) then
      local len, off = u16(s, rec + 8), strings + u16(s, rec + 10)
      need(s, off, len)
      found[key] = platform == 1 and s:sub(off + 1, off + len) or utf16be(s, off, len)
      best[key] = score
    end
  end
  return {
    family = found.typographic or found.family,
    subfamily = found.subfamily,
    full = found.full,
  }
end

--- The names of every face in an open font file, one entry per face in
--- collection order. It reads only the header, each face's table
--- directory, and its `name` table, because a scan of the installed
--- fonts would otherwise load every file whole.
--- @param file file
--- @return canvas.TtfNames[]
function M.read_names(file)
  local function read(pos, len)
    file:seek('set', pos)
    local s = file:read(len)
    if not s or #s < len then error('font.truetype: truncated font data', 0) end
    return s
  end
  local faces = { 0 }
  local header = read(0, 12)
  if header:sub(1, 4) == 'ttcf' then
    local count = u32(header, 8)
    local offsets = read(12, 4 * count)
    for i = 0, count - 1 do
      faces[i + 1] = u32(offsets, i * 4)
    end
  end
  local out = {} --- @type canvas.TtfNames[]
  for i, face in ipairs(faces) do
    local num = u16(read(face + 4, 2), 0)
    local dir = read(face + 12, num * 16)
    out[i] = {}
    for t = 0, num - 1 do
      if dir:sub(t * 16 + 1, t * 16 + 4) == 'name' then
        out[i] = parse_names(read(u32(dir, t * 16 + 8), u32(dir, t * 16 + 12)))
      end
    end
  end
  return out
end

--- @param bytes string
--- @param index integer Face index within a collection, 0 for a plain font.
--- @return canvas.TtfFont
function M.parse(bytes, index)
  local s = bytes
  local face = face_offset(s, index)
  local version = s:sub(face + 1, face + 4)
  if version ~= '\0\1\0\0' and version ~= 'true' and version ~= 'typ1' and version ~= 'OTTO' then
    error('font.truetype: not a TrueType font', 0)
  end
  local _, tables = face_tables(s, index)
  if not tables.glyf and not tables['CFF '] then
    if tables.CFF2 then error('font.truetype: CFF2 outlines are not supported', 0) end
    error('font.truetype: not a TrueType font', 0)
  end
  local head = tables.head
  local f = setmetatable({
    _s = s,
    _tables = tables,
    units_per_em = u16(s, head + 18),
    index_to_loc = i16(s, head + 50),
    num_glyphs = u16(s, tables.maxp + 4),
    _adv_cache = {},
    _simple_cache = {},
    _cff = not tables.glyf and Cff.parse(s, tables['CFF ']) or nil,
  }, Font)
  local hhea = tables.hhea
  f.ascent = i16(s, hhea + 4)
  f.descent = i16(s, hhea + 6)
  f.line_gap = i16(s, hhea + 8)
  f.num_hmetrics = u16(s, hhea + 34)
  f:_parse_cmap()
  f:_parse_kern_table()
  f:_parse_gpos_kern()
  return f
end

function Font:_parse_cmap()
  local s, cmap = self._s, self._tables.cmap
  if not cmap then
    self._cmap_format = 0
    return
  end
  local n = u16(s, cmap + 2)
  local best, best_score = nil, -1
  for i = 0, n - 1 do
    local rec = cmap + 4 + i * 8
    local platform, encoding = u16(s, rec), u16(s, rec + 2)
    local off = cmap + u32(s, rec + 4)
    local format = u16(s, off)
    local score = (platform == 3 and encoding == 10 and format == 12) and 4
      or (platform == 0 and format == 12) and 3
      or (platform == 3 and encoding == 1 and format == 4) and 2
      or (platform == 0 and format == 4) and 1
      or -1
    if score > best_score then
      best, best_score = off, score
      self._cmap_format = format
    end
  end
  self._cmap = best
  if not best then
    self._cmap_format = 0
  elseif self._cmap_format == 4 then
    local seg2 = u16(s, best + 6)
    self._seg_count = math.floor(seg2 / 2)
    self._end_code = best + 14
    self._start_code = self._end_code + seg2 + 2
    self._id_delta = self._start_code + seg2
    self._id_range = self._id_delta + seg2
  elseif self._cmap_format == 12 then
    self._n_groups = u32(s, best + 12)
    self._groups = best + 16
  else
    self._cmap_format = 0
  end
end

--- @param cp integer
--- @return integer
function Font:glyph_index(cp)
  local s = self._s
  if self._cmap_format == 4 then
    for i = 0, self._seg_count - 1 do
      local end_code = u16(s, self._end_code + i * 2)
      if cp <= end_code then
        local start_code = u16(s, self._start_code + i * 2)
        if cp < start_code then return 0 end
        local delta = i16(s, self._id_delta + i * 2)
        local range_off = u16(s, self._id_range + i * 2)
        if range_off == 0 then return (cp + delta) % 65536 end
        local gid = u16(s, self._id_range + i * 2 + range_off + (cp - start_code) * 2)
        return gid ~= 0 and (gid + delta) % 65536 or 0
      end
    end
    return 0
  elseif self._cmap_format == 12 then
    local lo, hi = 0, self._n_groups - 1
    while lo <= hi do
      local mid = math.floor((lo + hi) / 2)
      local g = self._groups + mid * 12
      local start = u32(s, g)
      if cp < start then
        hi = mid - 1
      elseif cp > u32(s, g + 4) then
        lo = mid + 1
      else
        return u32(s, g + 8) + (cp - start)
      end
    end
  end
  return 0
end

function Font:_parse_kern_table()
  self._kern = {}
  local s, kern = self._s, self._tables.kern
  if not kern then return end
  if u16(s, kern) ~= 0 then return end
  local off = kern + 4
  for _ = 1, u16(s, kern + 2) do
    local length = u16(s, off + 2)
    if math.floor(u16(s, off + 4) / 256) % 256 == 0 then
      for i = 0, u16(s, off + 6) - 1 do
        local p = off + 14 + i * 6
        self._kern[u16(s, p) * 65536 + u16(s, p + 2)] = i16(s, p + 4)
      end
    end
    off = off + length
  end
end

--- @param s string
--- @param pos integer
--- @return table<integer, integer>
local function parse_coverage(s, pos)
  local out = {} --- @type table<integer, integer>
  local format = u16(s, pos)
  if format == 1 then
    for i = 0, u16(s, pos + 2) - 1 do
      out[u16(s, pos + 4 + i * 2)] = i
    end
  elseif format == 2 then
    for i = 0, u16(s, pos + 2) - 1 do
      local rec = pos + 4 + i * 6
      local start, stop, base = u16(s, rec), u16(s, rec + 2), u16(s, rec + 4)
      for g = start, stop do
        out[g] = base + (g - start)
      end
    end
  end
  return out
end

--- Class 0 is the default for glyphs a format-2 range list does not mention.
--- @param s string
--- @param pos integer
--- @return table<integer, integer>
local function parse_classdef(s, pos)
  local out = {} --- @type table<integer, integer>
  local format = u16(s, pos)
  if format == 1 then
    local start = u16(s, pos + 2)
    for i = 0, u16(s, pos + 4) - 1 do
      out[start + i] = u16(s, pos + 6 + i * 2)
    end
  elseif format == 2 then
    for i = 0, u16(s, pos + 2) - 1 do
      local rec = pos + 4 + i * 6
      local start, stop, cls = u16(s, rec), u16(s, rec + 2), u16(s, rec + 4)
      for g = start, stop do
        out[g] = cls
      end
    end
  end
  return out
end

--- @param format integer
--- @return integer size
--- @return integer? xadvance_offset
local function value_layout(format)
  local size, xadv = 0, nil
  local f = format
  local bit = 1
  while f > 0 do
    if f % 2 == 1 then
      if bit == 4 then xadv = size end
      size = size + 2
    end
    f = math.floor(f / 2)
    bit = bit * 2
  end
  return size, xadv
end

function Font:_parse_gpos_kern()
  self._gpos = {}
  local s, gpos = self._s, self._tables.GPOS
  if not gpos then return end
  local feature_list = gpos + u16(s, gpos + 6)
  local kern_lookups, seen = {}, {} --- @type integer[], table<integer, true>
  for i = 0, u16(s, feature_list) - 1 do
    local rec = feature_list + 2 + i * 6
    if s:sub(rec + 1, rec + 4) == 'kern' then
      local feature = feature_list + u16(s, rec + 4)
      for j = 0, u16(s, feature + 2) - 1 do
        local li = u16(s, feature + 4 + j * 2)
        if not seen[li] then
          seen[li] = true
          kern_lookups[#kern_lookups + 1] = li
        end
      end
    end
  end
  local lookup_list = gpos + u16(s, gpos + 8)
  for _, li in ipairs(kern_lookups) do
    local lookup = lookup_list + u16(s, lookup_list + 2 + li * 2)
    local count = u16(s, lookup + 4)
    local function subtable(si) return lookup + u16(s, lookup + 6 + si * 2) end
    -- An extension lookup (type 9) wraps subtables of one other type, each
    -- behind a 32-bit offset; only wrapped PairPos (type 2) kerns.
    local kind = u16(s, lookup)
    local extended = kind == 9 and count > 0 and u16(s, subtable(0) + 2) == 2
    if kind == 2 or extended then
      local subtables = {} --- @type canvas.TtfPairPos[]
      for si = 0, count - 1 do
        local sub = subtable(si)
        if extended then sub = sub + u32(s, sub + 4) end
        subtables[#subtables + 1] = self:_parse_pairpos(sub)
      end
      self._gpos[#self._gpos + 1] = subtables
    end
  end
end

--- A format 1 PairPos subtable: the first glyph's x advance for each
--- listed pair, in `sets` by coverage index and then second glyph.
--- @class canvas.TtfPairSets
--- @field format 1
--- @field coverage table<integer, integer>
--- @field sets table<integer, table<integer, integer>>

--- A format 2 PairPos subtable: the first glyph's x advance for each pair
--- of glyph classes, in `values` at `c1 * n2 + c2`.
--- @class canvas.TtfPairClasses
--- @field format 2
--- @field coverage table<integer, integer>
--- @field class1 table<integer, integer>
--- @field class2 table<integer, integer>
--- @field n2 integer
--- @field values table<integer, integer>

--- @alias canvas.TtfPairPos canvas.TtfPairSets|canvas.TtfPairClasses

--- @param sub integer Absolute offset of the subtable.
--- @return canvas.TtfPairPos?
function Font:_parse_pairpos(sub)
  local s = self._s
  local format = u16(s, sub)
  if format ~= 1 and format ~= 2 then return nil end
  local vf1, vf2 = u16(s, sub + 4), u16(s, sub + 6)
  local size1, xadv1 = value_layout(vf1)
  local size2 = value_layout(vf2)
  local coverage = parse_coverage(s, sub + u16(s, sub + 2))
  if format == 1 then
    local sets = {} --- @type table<integer, table<integer, integer>>
    for i = 0, u16(s, sub + 8) - 1 do
      local set = sub + u16(s, sub + 10 + i * 2)
      local pairs = {} --- @type table<integer, integer>
      for j = 0, u16(s, set) - 1 do
        local rec = set + 2 + j * (2 + size1 + size2)
        pairs[u16(s, rec)] = xadv1 and i16(s, rec + 2 + xadv1) or 0
      end
      sets[i] = pairs
    end
    return { format = 1, coverage = coverage, sets = sets }
  end
  local n1, n2 = u16(s, sub + 12), u16(s, sub + 14)
  local values = {} --- @type table<integer, integer>
  for c1 = 0, n1 - 1 do
    for c2 = 0, n2 - 1 do
      local rec = sub + 16 + (c1 * n2 + c2) * (size1 + size2)
      values[c1 * n2 + c2] = xadv1 and i16(s, rec + xadv1) or 0
    end
  end
  return {
    format = 2,
    coverage = coverage,
    class1 = parse_classdef(s, sub + u16(s, sub + 8)),
    class2 = parse_classdef(s, sub + u16(s, sub + 10)),
    n2 = n2,
    values = values,
  }
end

--- The x advance `sub` gives the pair, or nil when it does not cover the
--- pair: a format 2 subtable covers every second glyph of a first glyph
--- it covers, through class 0.
--- @param sub canvas.TtfPairPos
--- @param g1 integer
--- @param g2 integer
--- @return integer?
local function pair_value(sub, g1, g2)
  local idx = sub.coverage[g1]
  if idx == nil then return nil end
  if sub.format == 1 then
    return (sub --[[@as canvas.TtfPairSets]]).sets[idx][g2]
  end
  local classes = sub --[[@as canvas.TtfPairClasses]]
  local c1, c2 = classes.class1[g1] or 0, classes.class2[g2] or 0
  return classes.values[c1 * classes.n2 + c2] or 0
end

--- Each kern lookup applies the first of its subtables that covers the
--- pair, and the lookups' adjustments add up. GPOS wins over the legacy
--- `kern` table when any kern lookup covers the pair.
--- @param g1 integer
--- @param g2 integer
--- @return integer
function Font:kern_pair(g1, g2)
  local total, found = 0, false
  for _, subtables in ipairs(self._gpos) do
    for _, sub in ipairs(subtables) do
      local v = pair_value(sub, g1, g2)
      if v then
        total, found = total + v, true
        break
      end
    end
  end
  if found then return total end
  return self._kern[g1 * 65536 + g2] or 0
end

--- @param glyph integer
--- @return integer
function Font:advance(glyph)
  local cached = self._adv_cache[glyph]
  if cached then return cached end
  local s = self._s
  local adv
  if glyph < self.num_hmetrics then
    adv = u16(s, self._tables.hmtx + glyph * 4)
  else
    adv = u16(s, self._tables.hmtx + (self.num_hmetrics - 1) * 4)
  end
  self._adv_cache[glyph] = adv
  return adv
end

function Font:_loca(glyph)
  local s, loca = self._s, self._tables.loca
  if self.index_to_loc == 0 then return u16(s, loca + glyph * 2) * 2 end
  return u32(s, loca + glyph * 4)
end

--- @param glyph integer
--- @return table? decoded {points=..., ends=...}
function Font:_decode_simple(glyph)
  local cached = self._simple_cache[glyph]
  if cached ~= nil then return cached or nil end
  local s = self._s
  local start = self:_loca(glyph)
  if start == self:_loca(glyph + 1) then
    self._simple_cache[glyph] = false
    return nil
  end
  local glyf = self._tables.glyf + start
  local ncontours = i16(s, glyf)
  if ncontours < 0 then
    self._simple_cache[glyph] = false
    return nil
  end
  local decoded = { points = {}, ends = {} }
  if ncontours == 0 then
    self._simple_cache[glyph] = decoded
    return decoded
  end
  local endpts = {}
  for i = 0, ncontours - 1 do
    local e = u16(s, glyf + 10 + i * 2)
    endpts[#endpts + 1] = e
    decoded.ends[#decoded.ends + 1] = e + 1
  end
  local total = endpts[#endpts] + 1
  local pos = glyf + 10 + ncontours * 2
  pos = pos + 2 + u16(s, pos)
  local flags = {} --- @type integer[]
  while #flags < total do
    local flag = u8(s, pos)
    pos = pos + 1
    local rep = 1
    if has_bit(flag, 8) then
      rep = u8(s, pos) + 1
      pos = pos + 1
    end
    for _ = 1, rep do
      flags[#flags + 1] = flag
    end
  end
  local xs, x = {}, 0
  for i = 1, total do
    local flag = flags[i]
    if has_bit(flag, 2) then
      local d = u8(s, pos)
      pos = pos + 1
      x = x + (has_bit(flag, 16) and d or -d)
    elseif not has_bit(flag, 16) then
      x = x + i16(s, pos)
      pos = pos + 2
    end
    xs[i] = x
  end
  local ys, y = {}, 0
  for i = 1, total do
    local flag = flags[i]
    if has_bit(flag, 4) then
      local d = u8(s, pos)
      pos = pos + 1
      y = y + (has_bit(flag, 32) and d or -d)
    elseif not has_bit(flag, 32) then
      y = y + i16(s, pos)
      pos = pos + 2
    end
    ys[i] = y
  end
  for i = 1, total do
    decoded.points[i] = { x = xs[i], y = ys[i], on = has_bit(flags[i], 1) }
  end
  self._simple_cache[glyph] = decoded
  return decoded
end

--- @param p canvas.TtfPoint
--- @param m? table
--- @return canvas.TtfPoint
local function map_point(p, m)
  if not m then return p end
  return { x = m.a * p.x + m.b * p.y + m.e, y = m.c * p.x + m.d * p.y + m.f, on = p.on }
end

--- @param glyph integer
--- @param m? table
--- @param depth integer
--- @return canvas.TtfPoint[]
function Font:_raw_points(glyph, m, depth)
  local s = self._s
  local start = self:_loca(glyph)
  if start == self:_loca(glyph + 1) then return {} end
  local glyf = self._tables.glyf + start
  if i16(s, glyf) >= 0 then
    local decoded = self:_decode_simple(glyph)
    if not decoded then return {} end
    local out = {}
    for i, p in ipairs(decoded.points) do
      out[i] = map_point(p, m)
    end
    return out
  end
  local out = {}
  for _, comp in ipairs(self:_components(glyph, depth)) do
    for _, p in ipairs(self:_raw_points(comp.glyph, comp.m, depth + 1)) do
      out[#out + 1] = map_point(p, m)
    end
  end
  return out
end

--- The components of a composite glyph with their transforms resolved
--- (anchor matching against `base_raw`, the points accumulated so far in
--- glyph space).
--- @param glyph integer
--- @param depth integer
--- @return {glyph: integer, m: table}[]
function Font:_components(glyph, depth)
  if depth > 16 then error('font.truetype: composite glyphs nested too deeply', 0) end
  local base_raw = {} --- @type canvas.TtfPoint[]
  local s = self._s
  local glyf = self._tables.glyf + self:_loca(glyph)
  local pos = glyf + 10
  local comps = {}
  while true do
    local flags = u16(s, pos)
    local comp = u16(s, pos + 2)
    pos = pos + 4
    local a1, a2
    if has_bit(flags, 1) then
      a1, a2 = i16(s, pos), i16(s, pos + 2)
      pos = pos + 4
    elseif has_bit(flags, 2) then
      a1, a2 = i8(s, pos), i8(s, pos + 1)
      pos = pos + 2
    else
      a1, a2 = u8(s, pos), u8(s, pos + 1)
      pos = pos + 2
    end
    --- @type {a: number, b: number, c: number, d: number, e: number, f: number}
    local cm = { a = 1.0, b = 0.0, c = 0.0, d = 1.0, e = 0.0, f = 0.0 }
    if has_bit(flags, 128) then
      cm.a = i16(s, pos) / 16384
      cm.c = i16(s, pos + 2) / 16384
      cm.b = i16(s, pos + 4) / 16384
      cm.d = i16(s, pos + 6) / 16384
      pos = pos + 8
    elseif has_bit(flags, 64) then
      cm.a = i16(s, pos) / 16384
      cm.d = i16(s, pos + 2) / 16384
      pos = pos + 4
    elseif has_bit(flags, 8) then
      local sc = i16(s, pos) / 16384
      pos = pos + 2
      cm.a, cm.d = sc, sc
    end
    if has_bit(flags, 2) then
      cm.e, cm.f = a1, a2
    else
      local base_pt = base_raw[a1 + 1]
      local scale_only = { a = cm.a, b = cm.b, c = cm.c, d = cm.d, e = 0, f = 0 }
      local comp_pt = self:_raw_points(comp, scale_only, depth + 1)[a2 + 1]
      if not base_pt or not comp_pt then
        error('font.truetype: composite anchor point out of range', 0)
      end
      cm.e = base_pt.x - comp_pt.x
      cm.f = base_pt.y - comp_pt.y
    end
    comps[#comps + 1] = { glyph = comp, m = cm }
    for _, p in ipairs(self:_raw_points(comp, cm, depth + 1)) do
      base_raw[#base_raw + 1] = p
    end
    if not has_bit(flags, 32) then break end
  end
  return comps
end

--- Expand one contour with implied on-curve midpoints between consecutive
--- off-curve points (cyclically), rotated to start on-curve.
--- @param raw canvas.TtfPoint[]
--- @return canvas.TtfPoint[]
local function expand_contour(raw)
  local n = #raw
  if n == 0 then return raw end
  local out = {}
  for i = 1, n do
    local p = raw[i]
    local q = raw[i % n + 1]
    out[#out + 1] = p
    if not p.on and not q.on then
      out[#out + 1] = { x = (p.x + q.x) / 2, y = (p.y + q.y) / 2, on = true }
    end
  end
  local first = 1
  for i, p in ipairs(out) do
    if p.on then
      first = i
      break
    end
  end
  local rotated = {}
  for i = 0, #out - 1 do
    rotated[#rotated + 1] = out[(first - 1 + i) % #out + 1]
  end
  return rotated
end

--- @param glyph integer
--- @param m? table Transform applied to every point.
--- @param depth integer
--- @return canvas.TtfPoint[][]
function Font:_outline_glyph(glyph, m, depth)
  local decoded = self:_decode_simple(glyph)
  if decoded then
    local contours = {}
    local first = 1
    for _, last in ipairs(decoded.ends) do
      local raw = {}
      for i = first, last do
        raw[#raw + 1] = map_point(decoded.points[i], m)
      end
      contours[#contours + 1] = expand_contour(raw)
      first = last + 1
    end
    return contours
  end
  if self:_loca(glyph) == self:_loca(glyph + 1) then return {} end
  local contours = {}
  for _, comp in ipairs(self:_components(glyph, depth)) do
    for _, contour in ipairs(self:_outline_glyph(comp.glyph, comp.m, depth + 1)) do
      contours[#contours + 1] = contour
    end
  end
  if m then
    for _, contour in ipairs(contours) do
      for i, p in ipairs(contour) do
        contour[i] = map_point(p, m)
      end
    end
  end
  return contours
end

--- The glyph's outline in font units, y up. A TrueType contour starts
--- on-curve, and each off-curve point is the control point of a quadratic
--- that ends at the next point.
--- @param glyph integer
--- @return canvas.Path
function Font:glyph_path(glyph)
  if self._cff then return Cff.glyph_path(self._cff, glyph) end
  local p = Path.new()
  for _, contour in ipairs(self:_outline_glyph(glyph, nil, 0)) do
    if #contour > 0 then
      p:_move(contour[1].x, contour[1].y)
      local i = 2
      while i <= #contour do
        local pt = contour[i]
        if pt.on then
          p:_line(pt.x, pt.y)
          i = i + 1
        else
          local nxt = contour[i % #contour + 1]
          p:_quad(pt.x, pt.y, nxt.x, nxt.y)
          i = i + 2
        end
      end
      p:_close()
    end
  end
  return p
end

return M
