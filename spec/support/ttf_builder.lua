--- Builds small TrueType and CFF fonts in memory, so a spec can state the exact
--- glyphs, components, and kerning it checks. Each font has 10 units per
--- em, ascent 20, and descent 0; at `size = 10`, one font unit is one pixel
--- and the baseline sits 20 pixels below the text's top.

local M = {}

--- @param v integer
--- @return string
local function u16(v)
  v = v % 65536
  return string.char(math.floor(v / 256), v % 256)
end

--- @param v integer
--- @return string
local function u32(v) return u16(math.floor(v / 65536)) .. u16(v % 65536) end

--- @param v integer
--- @return string
local function i8(v) return string.char(v % 256) end

--- @param v number
--- @return string
local function f2dot14(v) return u16(math.floor(v * 16384 + 0.5)) end

--- A box from `x0, y0` to `x1, y1` in font units, as one clockwise contour.
--- @param x0 integer
--- @param y0 integer
--- @param x1 integer
--- @param y1 integer
--- @return {[1]: integer, [2]: integer}[][]
function M.box(x0, y0, x1, y1) return { { { x0, y0 }, { x0, y1 }, { x1, y1 }, { x1, y0 } } } end

--- @param contours {[1]: integer, [2]: integer}[][]
--- @return string
local function simple_glyph(contours)
  local ends, flags, xs, ys = {}, {}, {}, {}
  local n, px, py = 0, 0, 0
  for _, contour in ipairs(contours) do
    for _, p in ipairs(contour) do
      n = n + 1
      flags[#flags + 1] = string.char(1)
      xs[#xs + 1] = u16(p[1] - px)
      ys[#ys + 1] = u16(p[2] - py)
      px, py = p[1], p[2]
    end
    ends[#ends + 1] = u16(n - 1)
  end
  return u16(#contours)
    .. u16(0):rep(4)
    .. table.concat(ends)
    .. u16(0)
    .. table.concat(flags)
    .. table.concat(xs)
    .. table.concat(ys)
end

--- One part of a composite glyph: the glyph it places, offset by `dx, dy`
--- font units, stored as words when `words` is set and as signed bytes
--- otherwise, and transformed by a two-by-two `matrix` when one is given.
--- The matrix is in file order: x scale, scale01, scale10, y scale.
--- @class canvas.spec.Component
--- @field glyph integer
--- @field dx integer
--- @field dy integer
--- @field words? boolean
--- @field matrix? number[]

--- @param components canvas.spec.Component[]
--- @return string
local function composite_glyph(components)
  local out = { u16(-1), u16(0):rep(4) }
  for i, c in ipairs(components) do
    local flags = 2
    if c.words then flags = flags + 1 end
    if c.matrix then flags = flags + 128 end
    if i < #components then flags = flags + 32 end
    out[#out + 1] = u16(flags) .. u16(c.glyph)
    out[#out + 1] = c.words and u16(c.dx) .. u16(c.dy) or i8(c.dx) .. i8(c.dy)
    for _, v in ipairs(c.matrix or {}) do
      out[#out + 1] = f2dot14(v)
    end
  end
  return table.concat(out)
end

--- @param glyphs integer[]
--- @return string
local function coverage(glyphs)
  local sorted = vim.deepcopy(glyphs)
  table.sort(sorted)
  local out = { u16(1), u16(#sorted) }
  for _, g in ipairs(sorted) do
    out[#out + 1] = u16(g)
  end
  return table.concat(out)
end

--- @param map table<integer, integer>
--- @return string
local function classdef(map)
  local glyphs = vim.tbl_keys(map)
  table.sort(glyphs)
  local first, last = glyphs[1], glyphs[#glyphs]
  local out = { u16(1), u16(first), u16(last - first + 1) }
  for g = first, last do
    out[#out + 1] = u16(map[g] or 0)
  end
  return table.concat(out)
end

--- Strings laid out one after another, each at the offset `offsets` gives
--- from the start of the block.
--- @param base integer Bytes that precede the first string.
--- @param parts string[]
--- @return integer[] offsets
local function offsets_after(base, parts)
  local out, at = {}, base
  for i, part in ipairs(parts) do
    out[i] = at
    at = at + #part
  end
  return out
end

--- A format 1 pair-kerning subtable: `pairs[first][second]` is the
--- first glyph's x advance.
--- @class canvas.spec.PairList
--- @field format 1
--- @field pairs table<integer, table<integer, integer>>

--- A format 2 pair-kerning subtable: glyphs sit in classes by `class1` and
--- `class2`, every glyph in `class1` is covered, and `values[c1][c2]` is
--- the first glyph's x advance.
--- @class canvas.spec.PairClasses
--- @field format 2
--- @field class1 table<integer, integer>
--- @field class2 table<integer, integer>
--- @field values table<integer, table<integer, integer>>

--- @alias canvas.spec.PairPos canvas.spec.PairList|canvas.spec.PairClasses

--- @param list canvas.spec.PairList
--- @return string
local function pair_list(list)
  local firsts = vim.tbl_keys(list.pairs)
  table.sort(firsts)
  local sets = {}
  for i, first in ipairs(firsts) do
    local seconds = vim.tbl_keys(list.pairs[first])
    table.sort(seconds)
    local set = { u16(#seconds) }
    for _, second in ipairs(seconds) do
      set[#set + 1] = u16(second) .. u16(list.pairs[first][second])
    end
    sets[i] = table.concat(set)
  end
  local blocks = vim.list_extend({ coverage(firsts) }, sets)
  local at = offsets_after(10 + 2 * #sets, blocks)
  local out = { u16(1), u16(at[1]), u16(4), u16(0), u16(#sets) }
  for i = 2, #at do
    out[#out + 1] = u16(at[i])
  end
  return table.concat(out) .. table.concat(blocks)
end

--- @param sub canvas.spec.PairClasses
--- @return string
local function pair_classes(sub)
  local n1, n2, covered = 0, 0, {}
  for g, c in pairs(sub.class1) do
    n1, covered[#covered + 1] = math.max(n1, c + 1), g
  end
  for _, c in pairs(sub.class2) do
    n2 = math.max(n2, c + 1)
  end
  local records = {}
  for c1 = 0, n1 - 1 do
    for c2 = 0, n2 - 1 do
      records[#records + 1] = u16((sub.values[c1] or {})[c2] or 0)
    end
  end
  local head = 16 + #records * 2
  local blocks = { coverage(covered), classdef(sub.class1), classdef(sub.class2) }
  local at = offsets_after(head, blocks)
  return u16(2)
    .. u16(at[1])
    .. u16(4)
    .. u16(0)
    .. u16(at[2])
    .. u16(at[3])
    .. u16(n1)
    .. u16(n2)
    .. table.concat(records)
    .. table.concat(blocks)
end

--- A GPOS table: `features` lists the lookup indices of each `kern`
--- feature record, and each lookup holds pair-kerning subtables, wrapped
--- in extension subtables when `extension` is set.
--- @class canvas.spec.Gpos
--- @field features integer[][]
--- @field lookups {extension?: boolean, subtables: canvas.spec.PairPos[]}[]

--- @param lookup {extension?: boolean, subtables: canvas.spec.PairPos[]}
--- @return string
local function gpos_lookup(lookup)
  local subs = {}
  for i, sub in ipairs(lookup.subtables) do
    subs[i] = sub.format == 1 and pair_list(sub --[[@as canvas.spec.PairList]])
      or pair_classes(sub --[[@as canvas.spec.PairClasses]])
    if lookup.extension then subs[i] = u16(1) .. u16(2) .. u32(8) .. subs[i] end
  end
  local at = offsets_after(6 + 2 * #subs, subs)
  local out = { u16(lookup.extension and 9 or 2), u16(0), u16(#subs) }
  for _, o in ipairs(at) do
    out[#out + 1] = u16(o)
  end
  return table.concat(out) .. table.concat(subs)
end

--- @param gpos canvas.spec.Gpos
--- @return string
local function gpos_table(gpos)
  local features = {}
  for i, lookups in ipairs(gpos.features) do
    local f = { u16(0), u16(#lookups) }
    for _, li in ipairs(lookups) do
      f[#f + 1] = u16(li)
    end
    features[i] = table.concat(f)
  end
  local feature_at = offsets_after(2 + 6 * #features, features)
  local feature_records = { u16(#features) }
  for _, o in ipairs(feature_at) do
    feature_records[#feature_records + 1] = 'kern' .. u16(o)
  end
  local feature_list = table.concat(feature_records) .. table.concat(features)

  local lookups = {}
  for i, lookup in ipairs(gpos.lookups) do
    lookups[i] = gpos_lookup(lookup)
  end
  local lookup_at = offsets_after(2 + 2 * #lookups, lookups)
  local lookup_offsets = { u16(#lookups) }
  for _, o in ipairs(lookup_at) do
    lookup_offsets[#lookup_offsets + 1] = u16(o)
  end
  local lookup_list = table.concat(lookup_offsets) .. table.concat(lookups)

  local script_list = u16(0)
  return u32(0x00010000)
    .. u16(10)
    .. u16(10 + #script_list)
    .. u16(10 + #script_list + #feature_list)
    .. script_list
    .. feature_list
    .. lookup_list
end

--- @param text string ASCII.
--- @return string
local function utf16(text) return (text:gsub('.', '\0%0')) end

--- @param family string ASCII.
--- @return string
local function name_table(family)
  local fam, style = utf16(family), utf16 'Regular'
  local function record(id, len, off)
    return u16(3) .. u16(1) .. u16(0x409) .. u16(id) .. u16(len) .. u16(off)
  end
  return u16(0)
    .. u16(3)
    .. u16(6 + 12 * 3)
    .. record(1, #fam, 0)
    .. record(2, #style, #fam)
    .. record(4, #fam, 0)
    .. fam
    .. style
end

--- A Type 2 charstring as written in a spec: numbers are operands, strings
--- are operators by their CFF names, and `{ raw = bytes }` is copied as is,
--- e.g. the mask bytes after `hintmask`.
--- @alias canvas.spec.Charstring (number|string|{raw: string})[]

--- @type table<string, string>
local CHARSTRING_OPS = {
  hstem = '\1',
  vstem = '\3',
  vmoveto = '\4',
  rlineto = '\5',
  hlineto = '\6',
  vlineto = '\7',
  rrcurveto = '\8',
  callsubr = '\10',
  ['return'] = '\11',
  endchar = '\14',
  hstemhm = '\18',
  hintmask = '\19',
  cntrmask = '\20',
  rmoveto = '\21',
  hmoveto = '\22',
  vstemhm = '\23',
  rcurveline = '\24',
  rlinecurve = '\25',
  vvcurveto = '\26',
  hhcurveto = '\27',
  callgsubr = '\29',
  vhcurveto = '\30',
  hvcurveto = '\31',
  hflex = '\12\34',
  flex = '\12\35',
  hflex1 = '\12\36',
  flex1 = '\12\37',
}

--- The shortest charstring encoding of `v`: one byte up to 107, two up to
--- 1131, three for other integers, and 16.16 fixed point for fractions.
--- @param x number
--- @return string
local function charstring_number(x)
  if x % 1 ~= 0 then return string.char(255) .. u32(math.floor(x * 65536 + 0.5) % 0x100000000) end
  local v = math.floor(x)
  if v >= -107 and v <= 107 then return string.char(v + 139) end
  if v >= 108 and v <= 1131 then
    return string.char(247 + math.floor((v - 108) / 256), (v - 108) % 256)
  end
  if v <= -108 and v >= -1131 then
    return string.char(251 + math.floor((-v - 108) / 256), (-v - 108) % 256)
  end
  return string.char(28) .. u16(v)
end

--- @param cs canvas.spec.Charstring
--- @return string
local function charstring(cs)
  local out = {}
  for _, item in ipairs(cs) do
    if type(item) == 'number' then
      out[#out + 1] = charstring_number(item)
    elseif type(item) == 'string' then
      local op = CHARSTRING_OPS[item]
      if not op then error('no charstring operator ' .. item) end
      out[#out + 1] = op
    else
      out[#out + 1] = item.raw
    end
  end
  return table.concat(out)
end

--- Contours as a charstring of moves and lines.
--- @param contours {[1]: integer, [2]: integer}[][]
--- @return canvas.spec.Charstring
local function contour_charstring(contours)
  local cs, x, y = {}, 0, 0
  for _, contour in ipairs(contours) do
    for i, p in ipairs(contour) do
      vim.list_extend(cs, { p[1] - x, p[2] - y, i == 1 and 'rmoveto' or 'rlineto' })
      x, y = p[1], p[2]
    end
  end
  cs[#cs + 1] = 'endchar'
  return cs
end

--- A CFF INDEX of `items`, with 4-byte offsets.
--- @param items string[]
--- @return string
local function cff_index(items)
  if #items == 0 then return u16(0) end
  local out, at = { u16(#items), string.char(4), u32(1) }, 1
  for _, item in ipairs(items) do
    at = at + #item
    out[#out + 1] = u32(at)
  end
  return table.concat(out) .. table.concat(items)
end

--- A DICT entry whose operands are 5-byte integers, so an entry's size
--- does not depend on the offsets it holds.
--- @param op string The operator's bytes.
--- @param ... integer
--- @return string
local function dict_entry(op, ...)
  local out = {}
  for _, v in ipairs { ... } do
    out[#out + 1] = string.char(29) .. u32(v % 0x100000000)
  end
  return table.concat(out) .. op
end

--- BlueScale 0.039625, a real-number operand the parser must step over.
local BLUE_SCALE = string.char(30, 0x0a, 0x03, 0x96, 0x25, 0xff, 12, 9)

--- A Private DICT, and the local subroutines that follow it.
--- @param subrs canvas.spec.Charstring[]
--- @return {dict: string, subrs: string}
local function private_dict(subrs)
  if #subrs == 0 then return { dict = BLUE_SCALE, subrs = '' } end
  local dict = BLUE_SCALE .. dict_entry('\19', #BLUE_SCALE + 6)
  return { dict = dict, subrs = cff_index(vim.tbl_map(charstring, subrs)) }
end

--- How a spec font's CFF table is laid out: global and local subroutines,
--- or, for a CID-keyed font, one set of local subroutines per font DICT in
--- `fds`, chosen for each glyph by its `fd` through an FDSelect of
--- `fd_format` 0 or 3.
--- @class canvas.spec.Cff
--- @field gsubrs? canvas.spec.Charstring[]
--- @field subrs? canvas.spec.Charstring[]
--- @field fds? {subrs?: canvas.spec.Charstring[]}[]
--- @field fd_format? 0|3

--- @param cff canvas.spec.Cff
--- @param glyphs canvas.spec.Glyph[]
--- @return string
local function cff_table(cff, glyphs)
  local charstrings = {}
  for i, g in ipairs(glyphs) do
    charstrings[i] = charstring(g.charstring or contour_charstring(g.contours or {}))
  end
  local header = string.char(1, 0, 4, 4)
  local names = cff_index { 'Spec' }
  local strings = cff_index(cff.fds and { 'Adobe', 'Identity' } or {})
  local gsubrs = cff_index(vim.tbl_map(charstring, cff.gsubrs or {}))
  local charstring_index = cff_index(charstrings)

  local privates = vim.tbl_map(
    function(fd) return private_dict(fd.subrs or {}) end,
    cff.fds or { { subrs = cff.subrs } }
  )
  local function top_dict(at)
    if not cff.fds then
      return dict_entry('\17', at.charstrings)
        .. dict_entry('\18', #privates[1].dict, at.privates[1])
    end
    return dict_entry('\12\30', 391, 392, 0)
      .. dict_entry('\17', at.charstrings)
      .. dict_entry('\12\36', at.fdarray)
      .. dict_entry('\12\37', at.fdselect)
  end
  local function font_dicts(at)
    local dicts = {}
    for i, p in ipairs(privates) do
      dicts[i] = dict_entry('\18', #p.dict, at.privates[i])
    end
    return cff_index(dicts)
  end
  local fdselect = ''
  if cff.fds and cff.fd_format == 0 then
    local fds = vim.tbl_map(function(g) return string.char(g.fd or 0) end, glyphs)
    fdselect = string.char(0) .. table.concat(fds)
  elseif cff.fds then
    local ranges = {}
    for i, g in ipairs(glyphs) do
      ranges[#ranges + 1] = u16(i - 1) .. string.char(g.fd or 0)
    end
    fdselect = string.char(3) .. u16(#ranges) .. table.concat(ranges) .. u16(#glyphs)
  end

  local zero = { charstrings = 0, fdarray = 0, fdselect = 0, privates = {} }
  for i in ipairs(privates) do
    zero.privates[i] = 0
  end
  local top_index_size = #cff_index { top_dict(zero) }
  local at = { privates = {} }
  at.charstrings = #header + #names + top_index_size + #strings + #gsubrs
  local next_at = at.charstrings + #charstring_index
  if cff.fds then
    at.fdselect = next_at
    at.fdarray = at.fdselect + #fdselect
    next_at = at.fdarray + #font_dicts(zero)
  end
  for i, p in ipairs(privates) do
    at.privates[i] = next_at
    next_at = next_at + #p.dict + #p.subrs
  end
  return header
    .. names
    .. cff_index { top_dict(at) }
    .. strings
    .. gsubrs
    .. charstring_index
    .. (cff.fds and fdselect .. font_dicts(at) or '')
    .. table.concat(vim.tbl_map(function(p) return p.dict .. p.subrs end, privates))
end

--- One glyph: a simple outline (`contours`), a composite (`components`),
--- or, in a CFF font, a `charstring`, with its advance, the code point that
--- maps to it, if any, and in a CID-keyed font the font DICT `fd` it uses.
--- @class canvas.spec.Glyph
--- @field cp? integer
--- @field advance integer
--- @field contours? {[1]: integer, [2]: integer}[][]
--- @field components? canvas.spec.Component[]
--- @field charstring? canvas.spec.Charstring
--- @field fd? integer

--- What `M.build` makes one font from.
--- @class canvas.spec.FontOpts
--- @field glyphs canvas.spec.Glyph[]
--- @field gpos? canvas.spec.Gpos
--- @field family? string
--- @field cff? canvas.spec.Cff

--- One face's tables by tag, and its sfnt version tag.
--- @param opts canvas.spec.FontOpts
--- @return table<string, string> tables
--- @return string version
local function face(opts)
  local glyphs = vim.list_extend({ { advance = 0, contours = {} } }, opts.glyphs)
  local glyf, loca, hmtx = {}, {}, {}
  local at = 0
  for i, g in ipairs(glyphs) do
    local data = g.components and composite_glyph(g.components)
      or #(g.contours or {}) > 0 and simple_glyph(g.contours)
      or ''
    if #data % 2 == 1 then data = data .. '\0' end
    loca[i] = u32(at)
    glyf[i] = data
    at = at + #data
    hmtx[i] = u16(g.advance) .. u16(0)
  end
  loca[#glyphs + 1] = u32(at)

  local mapped = {}
  for i, g in ipairs(glyphs) do
    if g.cp then mapped[#mapped + 1] = { cp = g.cp, gid = i - 1 } end
  end
  table.sort(mapped, function(a, b) return a.cp < b.cp end)
  local groups = {}
  for _, m in ipairs(mapped) do
    groups[#groups + 1] = u32(m.cp) .. u32(m.cp) .. u32(m.gid)
  end
  local subtable = u16(12) .. u16(0) .. u32(16 + 12 * #groups) .. u32(0) .. u32(#groups)
  local cmap = u16(0) .. u16(1) .. u16(3) .. u16(10) .. u32(12) .. subtable .. table.concat(groups)

  local head = u32(0x00010000)
    .. u32(0)
    .. u32(0)
    .. u32(0x5F0F3CF5)
    .. u16(0)
    .. u16(10)
    .. u32(0):rep(4)
    .. u16(0):rep(4)
    .. u16(0)
    .. u16(8)
    .. u16(2)
    .. u16(1)
    .. u16(0)
  local hhea = u32(0x00010000) .. u16(20) .. u16(0) .. u16(0) .. u16(0):rep(12) .. u16(#glyphs)
  local maxp = u32(0x00005000) .. u16(#glyphs)

  local tables = { cmap = cmap, head = head, hhea = hhea, hmtx = table.concat(hmtx), maxp = maxp }
  if opts.cff then
    tables['CFF '] = cff_table(opts.cff, glyphs)
  else
    tables.glyf, tables.loca = table.concat(glyf), table.concat(loca)
  end
  if opts.gpos then tables.GPOS = gpos_table(opts.gpos) end
  if opts.family then tables.name = name_table(opts.family) end
  return tables, opts.cff and 'OTTO' or u32(0x00010000)
end

--- One face's table directory and tables, as bytes that start at offset
--- `base` of their file, since a directory's offsets count from the start
--- of the file.
--- @param tables table<string, string>
--- @param version string
--- @param base integer
--- @return string
local function sfnt(tables, version, base)
  local tags = vim.tbl_keys(tables)
  table.sort(tags)
  local dir, body = {}, {}
  local offset = base + 12 + 16 * #tags
  for _, tag in ipairs(tags) do
    local data = tables[tag]
    dir[#dir + 1] = tag .. u32(0) .. u32(offset) .. u32(#data)
    local padded = data .. ('\0'):rep((4 - #data % 4) % 4)
    body[#body + 1] = padded
    offset = offset + #padded
  end
  return version .. u16(#tags) .. u16(0):rep(3) .. table.concat(dir) .. table.concat(body)
end

--- The bytes of a font whose glyph 0 is an empty `.notdef` and whose
--- glyphs 1..n are `opts.glyphs` in order. With `opts.cff`, the outlines
--- are CFF charstrings instead of `glyf` data.
--- @param opts canvas.spec.FontOpts
--- @return string
function M.build(opts)
  local tables, version = face(opts)
  return sfnt(tables, version, 0)
end

--- The bytes of a TrueType collection (`.ttc`) holding one face per entry
--- of `faces`, in order.
--- @param faces canvas.spec.FontOpts[]
--- @return string
function M.collection(faces)
  local at = 12 + 4 * #faces
  local offsets, parts = {}, {}
  for i, opts in ipairs(faces) do
    local tables, version = face(opts)
    offsets[i] = u32(at)
    parts[i] = sfnt(tables, version, at)
    at = at + #parts[i]
  end
  return 'ttcf' .. u32(0x00010000) .. u32(#faces) .. table.concat(offsets) .. table.concat(parts)
end

return M
