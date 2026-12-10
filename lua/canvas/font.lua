--- Outline fonts: TrueType parsing (in `canvas.ttf`), finding a font by
--- path or family (`find` and `default`), and the single text layout every
--- drawing call shares.

local Path = require 'canvas.path'
local Ttf = require 'canvas.ttf'
local bit = require 'bit'
local drawing = require 'canvas.drawing'
local options = require 'canvas.options'

local M = {}

--- @class canvas.Glyph
--- @field advance integer Pen movement after the glyph, in font units.
--- @field glyph_index integer Index into the font parser's glyphs.

--- @class canvas.Font
--- @field height integer Line height: ascent plus descent, in font units.
--- @field ascent integer Font units from the top of the line to the baseline.
--- @field _descent integer Font units from the baseline to the bottom.
--- @field _glyphs table<integer, canvas.Glyph>
--- @field _parser canvas.TtfFont
--- @field _em integer Em size in font units.
--- @field _size number Default em size in pixels.
--- @field _flat table<string, canvas.Polyline[]> Flattened glyph outlines by glyph index and octave of scale.
local Font = {}
Font.__index = Font

--- @param v any
--- @return boolean
function M.is(v) return getmetatable(v) == Font end

--------------------------------------------------------------------------------
-- Layout
--------------------------------------------------------------------------------

local REPLACEMENT = 0xFFFD

--- The code point of the `len`-byte sequence at `i`, or nil when a
--- continuation byte is missing or malformed.
--- @param s string
--- @param i integer
--- @param len integer
--- @return integer?
local function sequence(s, i, len)
  local cp = bit.band(s:byte(i), bit.lshift(1, 7 - len) - 1)
  for k = 1, len - 1 do
    local cc = s:byte(i + k)
    if not cc or cc < 0x80 or cc > 0xBF then return nil end
    cp = bit.bor(bit.lshift(cp, 6), cc - 0x80)
  end
  return cp
end

--- The character starting at byte `i`: its code point and byte length. A
--- byte that does not start a well-formed sequence is a character of its
--- own with no code point, so one bad byte costs one glyph rather than
--- swallowing the characters after it.
--- @param s string
--- @param i integer
--- @return integer? cp
--- @return integer len
local function char_at(s, i)
  local c = s:byte(i)
  -- The lead byte fixes the sequence length; 0x80..0xC1 and 0xF5..0xFF never
  -- start a sequence.
  local len = c < 0x80 and 1
    or c >= 0xC2 and c <= 0xDF and 2
    or c >= 0xE0 and c <= 0xEF and 3
    or c >= 0xF0 and c <= 0xF4 and 4
    or 0
  local cp = len == 1 and c or len > 1 and sequence(s, i, len) or nil
  return cp, cp and len or 1
end

--- Decode UTF-8 into code points, with U+FFFD for each malformed byte.
--- @param s string
--- @return integer[]
local function codepoints(s)
  local out = {}
  local i = 1
  while i <= #s do
    local cp, len = char_at(s, i)
    out[#out + 1] = cp or REPLACEMENT
    i = i + len
  end
  return out
end

--- What changes where glyphs go: the options `Font:_layout` reads.
--- @type canvas.OptionSpec
local LAYOUT_OPTIONS = {
  scale = options.number { above = 0 },
  size = options.number { above = 0 },
  spacing = options.number { default = 0 },
  -- Its default depends on the scale, so the layout fills it in.
  line_height = options.number { above = 0 },
}

--- Options that change where glyphs go.
--- @class canvas.TextLayoutOpts
--- @field scale? number Multiple of the font's default em size. Defaults to 1.
--- @field size? number Em size in pixels. Giving both `size` and `scale` is an error.
--- @field spacing? number Extra pixels between glyphs on a line. Defaults to 0.
--- @field line_height? number Pixels from one line's top to the next. Defaults to the scaled font height.

--- Raises at the caller of `where` when `opts` gives both `size` and
--- `scale`, since they set the same em size.
--- @param where string
--- @param opts canvas.TextLayoutOpts Checked.
function M.check_scale(where, opts)
  if opts.size and opts.scale then
    error(('%s: size and scale are the same measure; pass one'):format(where), 3)
  end
end

--- @param font canvas.Font
--- @param opts canvas.TextLayoutOpts Checked by `M.check_scale`.
--- @return number scale
local function effective_scale(font, opts)
  local em_px = opts.size or (opts.scale or 1) * font._size
  return em_px / font._em
end

--- One glyph placed in a text block, internal form.
--- @class canvas.PlacedGlyph
--- @field glyph canvas.Glyph
--- @field code integer Code point the text asked for.
--- @field glyph_code integer Code point actually drawn (the fallback, when the font lacks `code`).
--- @field advance number Pen movement after this glyph, at the layout's scale, before `spacing`.
--- @field x number Pen x, relative to the block's left edge.
--- @field y number Top of the glyph's line, relative to the block's top edge.
--- @field line integer 1-based line index.

--- One glyph placed in a text block, public form: where a composer (a
--- formula layout, a heading renderer) must put it.
--- @class canvas.PlacedRun
--- @field code integer Code point the text asked for.
--- @field glyph integer Code point actually drawn (the fallback, when the font lacks `code`).
--- @field advance number Pen movement after this glyph, at the layout's scale, before `spacing`.
--- @field x number Pen x, relative to the block's left edge.
--- @field y number Top of the glyph's line, relative to the block's top edge.
--- @field line integer 1-based line index.

--- @class canvas.TextLayout
--- @field placed canvas.PlacedGlyph[]
--- @field widths number[] Width of each line.
--- @field w number Block width: the widest line.
--- @field h number Block height.
--- @field scale number
--- @field line_height number
--- @field ascent number Scaled ascent: pixels from the block top (of its first line) to the baseline.

--- Place every glyph of `str` relative to the block's top-left corner.
--- @param str string UTF-8.
--- @param opts canvas.TextLayoutOpts Checked, with defaults filled in.
--- @return canvas.TextLayout
function Font:_layout(str, opts)
  local scale = effective_scale(self, opts)
  local spacing = opts.spacing --[[@as number]]
  local line_height = opts.line_height or self.height * scale
  local glyphs = self._glyphs
  local fallback_code = glyphs[REPLACEMENT] and REPLACEMENT or glyphs[63] and 63 or nil
  local fallback = fallback_code and glyphs[fallback_code]

  local placed, widths = {}, {} --- @type canvas.PlacedGlyph[], number[]
  local line, pen, count = 1, 0.0, 0
  local prev --- @type canvas.PlacedGlyph?
  local function end_line() widths[line] = count > 0 and pen - spacing or 0 end
  for _, cp in ipairs(codepoints(str)) do
    if cp == 10 then
      end_line()
      line, pen, count, prev = line + 1, 0.0, 0, nil
    else
      local g, gcode = glyphs[cp], cp
      if not g then
        g, gcode = fallback, fallback_code
      end
      if g then
        if prev then
          local kern = self._parser:kern_pair(prev.glyph.glyph_index, g.glyph_index) * scale
          prev.advance = prev.advance + kern
          pen = pen + kern
        end
        local record = {
          glyph = g,
          code = cp,
          glyph_code = gcode --[[@as integer]],
          advance = g.advance * scale,
          x = pen,
          y = (line - 1) * line_height,
          line = line,
        }
        placed[#placed + 1] = record
        prev = record
        pen = pen + g.advance * scale + spacing
        count = count + 1
      else
        prev = nil
      end
    end
  end
  end_line()

  local w = 0.0
  for _, lw in ipairs(widths) do
    w = math.max(w, lw)
  end
  return {
    placed = placed,
    widths = widths,
    w = w,
    h = (line - 1) * line_height + self.height * scale,
    scale = scale,
    line_height = line_height,
    ascent = self.ascent * scale,
  }
end

--- What `Font:path` accepts: layout plus where the text sits around its anchor.
--- @type canvas.OptionSpec
M.PATH_OPTIONS = options.extend(LAYOUT_OPTIONS, {
  align = options.enum({ 'left', 'center', 'right' }, 'left'),
  valign = options.enum({ 'top', 'middle', 'bottom', 'baseline' }, 'top'),
})

--- Options for `Font:path`: layout plus where the text sits around its anchor.
--- @class canvas.TextPathOpts: canvas.TextLayoutOpts
--- @field align? 'left'|'center'|'right' Where each line sits relative to `x`. Defaults to `'left'`.
--- @field valign? 'top'|'middle'|'bottom'|'baseline' Where the block sits relative to `y`; `'baseline'` puts the first line's baseline there. Defaults to `'top'`.

--- What `img:text` accepts, and so what `Font:measure` accepts too.
--- @type canvas.OptionSpec
M.TEXT_OPTIONS = options.extend(M.PATH_OPTIONS, drawing)

--- @class canvas.TextOpts: canvas.TextPathOpts, canvas.DrawingOpts
--- @field font? canvas.Font The font to draw with, required by `img:text`; measuring calls on a font ignore it.

--- @param where string
--- @param str any
local function check_string(where, str)
  if type(str) ~= 'string' then
    error(('%s: str must be a string, got %s'):format(where, type(str)), 3)
  end
end

--- The size of the box `str` occupies when drawn in this font.
---
--- It takes the same options as `img:text`, so one options table serves both,
--- and reads only the ones that change the layout. The receiver is the font
--- measured, so a `font` option is ignored.
--- @param str string UTF-8.
--- @param opts? canvas.TextOpts
--- @return number w
--- @return number h
function Font:measure(str, opts)
  check_string('font:measure', str)
  local o = options.check(opts, M.TEXT_OPTIONS, 'font:measure')
  M.check_scale('font:measure', o)
  local l = self:_layout(str, o)
  return l.w, l.h
end

--- Where each glyph of `str` sits, relative to the block's top-left corner.
---
--- `measure` answers only the block's size; a composer that lays out its
--- own content around glyphs (a formula's superscript, a heading's rule)
--- needs each glyph's pen position and advance, which is this. Positions
--- are the same ones `img:text` draws by, so a composer cannot disagree
--- with the renderer about where a glyph lands.
---
--- @class canvas.Layout
--- @field placed canvas.PlacedRun[]
--- @field widths number[] Width of each line.
--- @field w number Block width: the widest line.
--- @field h number Block height.
--- @field scale number
--- @field line_height number
--- @field ascent number Scaled ascent: pixels from the block top (of its first line) to the baseline.
---
--- @param str string UTF-8.
--- @param opts? canvas.TextOpts
--- @return canvas.Layout
function Font:layout(str, opts)
  check_string('font:layout', str)
  local o = options.check(opts, M.TEXT_OPTIONS, 'font:layout')
  M.check_scale('font:layout', o)
  local l = self:_layout(str, o)
  local placed = {} --- @type canvas.PlacedRun[]
  for i, p in ipairs(l.placed) do
    placed[i] = {
      code = p.code,
      glyph = p.glyph_code,
      advance = p.advance,
      x = p.x,
      y = p.y,
      line = p.line,
    }
  end
  return {
    placed = placed,
    widths = l.widths,
    w = l.w,
    h = l.h,
    scale = l.scale,
    line_height = l.line_height,
    ascent = l.ascent,
  }
end

--- The font's line metrics at the scale `opts` asks for.
---
--- @class canvas.FontMetrics
--- @field height number Line height: ascent plus descent, scaled.
--- @field ascent number Pixels from the top of a line to its baseline, scaled.
--- @field descent number Pixels from a line's baseline to its bottom, scaled.
--- @field line_height number Pixels from one line's top to the next.
--- @field scale number
---
--- @param opts? canvas.TextOpts
--- @return canvas.FontMetrics
function Font:metrics(opts)
  local o = options.check(opts, M.TEXT_OPTIONS, 'font:metrics')
  M.check_scale('font:metrics', o)
  local scale = effective_scale(self, o)
  return {
    height = self.height * scale,
    ascent = self.ascent * scale,
    descent = self._descent * scale,
    line_height = o.line_height or self.height * scale,
    scale = scale,
  }
end

--- Whether this font has a glyph for `cp` itself, without the replacement
--- fallback `layout` would draw instead. A composer picking a fallback
--- font per character asks this first.
--- @param cp integer Unicode code point.
--- @return boolean
function Font:has(cp)
  if type(cp) ~= 'number' then error('font:has: codepoint must be a number', 2) end
  return self._parser:glyph_index(cp) ~= 0
end

--- The pen movement after the glyph `layout` would draw for `cp` (the
--- replacement fallback, when the font lacks it), at `opts`' scale, or nil
--- when the font has no glyph to draw at all.
--- @param cp integer Unicode code point.
--- @param opts? canvas.TextOpts
--- @return number?
function Font:advance(cp, opts)
  if type(cp) ~= 'number' then error('font:advance: codepoint must be a number', 2) end
  local o = options.check(opts, M.TEXT_OPTIONS, 'font:advance')
  M.check_scale('font:advance', o)
  local g = self._glyphs[cp] or self._glyphs[REPLACEMENT] or self._glyphs[63]
  if not g then return nil end
  return g.advance * effective_scale(self, o)
end

--- The substrings of `s` holding one code point each (a malformed byte is
--- its own one-byte string), for breaking a long word glyph by glyph.
--- @param s string
--- @return string[]
local function char_strings(s)
  local out = {} --- @type string[]
  local i = 1
  while i <= #s do
    local _, len = char_at(s, i)
    out[#out + 1] = s:sub(i, i + len - 1)
    i = i + len
  end
  return out
end

--- Break `str` into lines no wider than `width` pixels at `opts`' scale.
---
--- Words (runs separated by spaces or tabs) are packed greedily, with one
--- space's advance between them; runs of whitespace collapse and no line
--- keeps leading or trailing space. Explicit newlines always break. A word
--- wider than `width` is hard-broken between glyphs, and a single glyph
--- wider than `width` overflows its line whole, because a glyph cannot be
--- split. An empty string wraps to one empty line.
--- @param str string UTF-8.
--- @param width number Maximum line width in pixels, greater than zero.
--- @param opts? canvas.TextOpts
--- @return string[]
function Font:wrap(str, width, opts)
  check_string('font:wrap', str)
  options.numbers('font:wrap', width)
  if width <= 0 then error('font:wrap: width must be greater than zero', 2) end
  local o = options.check(opts, M.TEXT_OPTIONS, 'font:wrap')
  M.check_scale('font:wrap', o)
  local space_w = self:_layout(' ', o).w

  local paragraphs = {} --- @type string[]
  local pos = 1
  while true do
    local nl = str:find('\n', pos, true)
    if nl then
      paragraphs[#paragraphs + 1] = str:sub(pos, nl - 1)
      pos = nl + 1
    else
      paragraphs[#paragraphs + 1] = str:sub(pos)
      break
    end
  end

  local lines = {} --- @type string[]
  for _, para in ipairs(paragraphs) do
    local cur, cur_w = '', 0.0
    local function flush()
      lines[#lines + 1] = cur
      cur, cur_w = '', 0.0
    end
    for word in para:gmatch '[^ \t]+' do
      local ww = self:_layout(word, o).w
      if ww > width then
        if cur ~= '' then flush() end
        local chunk = ''
        for _, ch in ipairs(char_strings(word)) do
          if chunk ~= '' and self:_layout(chunk .. ch, o).w > width then
            lines[#lines + 1] = chunk
            chunk = ch
          else
            chunk = chunk .. ch
          end
        end
        cur = chunk
        cur_w = self:_layout(chunk, o).w
      elseif cur == '' then
        cur, cur_w = word, ww
      elseif cur_w + space_w + ww <= width then
        cur, cur_w = cur .. ' ' .. word, cur_w + space_w + ww
      else
        flush()
        cur, cur_w = word, ww
      end
    end
    flush()
  end
  return lines
end

--- @param str string UTF-8.
--- @param x number
--- @param y number
--- @param opts? canvas.TextPathOpts
--- @return canvas.Path
function Font:path(str, x, y, opts)
  check_string('font:path', str)
  options.numbers('font:path', x, y)
  local o = options.check(opts, M.PATH_OPTIONS, 'font:path') --[[@as canvas.TextPathOpts]]
  M.check_scale('font:path', o)
  return Path.from_polylines(M.outlines(self, str, x, y, o))
end

--- One glyph where a text block puts it: its pen position and baseline in
--- the target's pixels.
--- @class canvas.PlacedGlyphAt
--- @field glyph canvas.Glyph
--- @field x number Pen x.
--- @field y number Baseline y.

--- @param font canvas.Font
--- @param str string
--- @param x number
--- @param y number
--- @param opts canvas.TextPathOpts Checked, with defaults filled in.
--- @return canvas.PlacedGlyphAt[]
--- @return number scale
function M.place(font, str, x, y, opts)
  local l = font:_layout(str, opts)
  local s = l.scale
  local top = y
  if opts.valign == 'middle' then
    top = y - l.h / 2
  elseif opts.valign == 'bottom' then
    top = y - l.h
  elseif opts.valign == 'baseline' then
    top = y - font.ascent * s
  end
  top = math.floor(top + 0.5)
  local lefts = {} --- @type integer[]
  for i, lw in ipairs(l.widths) do
    local left = x
    if opts.align == 'center' then
      left = x - lw / 2
    elseif opts.align == 'right' then
      left = x - lw
    end
    lefts[i] = math.floor(left + 0.5)
  end

  local out = {} --- @type canvas.PlacedGlyphAt[]
  for i, placed in ipairs(l.placed) do
    out[i] = {
      glyph = placed.glyph,
      x = lefts[placed.line] + placed.x,
      y = top + placed.y + font.ascent * s,
    }
  end
  return out, s
end

--- A glyph's outline flattened finely enough for `scale`, in font units.
--- The cache rounds `scale` up to a power of two, so each glyph keeps one
--- entry per octave of sizes rather than one per size, and rounding up
--- only makes the chords finer than the 1/32 px bound.
--- @param font canvas.Font
--- @param glyph_index integer
--- @param scale number Font units to pixels.
--- @return canvas.Polyline[]
local function glyph_flat(font, glyph_index, scale)
  local cache = font._flat --[[@as table<string, canvas.Polyline[]>]]
  local _, octave = math.frexp(scale)
  local key = ('%d/%d'):format(glyph_index, octave)
  local hit = cache[key]
  if hit then return hit end
  local p = Path.new()
  local parser = font._parser
  for _, contour in ipairs(parser:outline_glyph(glyph_index)) do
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
  local lines = p:flatten((1 / 32) / 2 ^ octave)
  cache[key] = lines
  return lines
end

--- Every glyph of `str` as closed polylines in the target's pixels, each
--- glyph where `M.place` puts it.
--- @param font canvas.Font
--- @param str string
--- @param x number
--- @param y number
--- @param opts canvas.TextPathOpts Checked, with defaults filled in.
--- @return canvas.Polyline[]
function M.outlines(font, str, x, y, opts)
  local placed, s = M.place(font, str, x, y, opts)
  local out = {} --- @type canvas.Polyline[]
  for _, at in ipairs(placed) do
    for _, line in ipairs(glyph_flat(font, at.glyph.glyph_index, s)) do
      local mapped = { closed = line.closed } --- @type canvas.Polyline
      for i = 1, #line, 2 do
        mapped[#mapped + 1] = at.x + line[i] * s
        mapped[#mapped + 1] = at.y - line[i + 1] * s
      end
      out[#out + 1] = mapped
    end
  end
  return out
end

--- @type canvas.OptionSpec
local TRUETYPE_OPTIONS = {
  size = options.number { above = 0, default = 16 },
  index = options.number { min = 0, default = 0 },
}

--- @class canvas.TrueTypeOpts
--- @field size? number Default em size in pixels when a layout does not give `size`. Defaults to 16.
--- @field index? integer Face index within a TrueType collection (`.ttc`). Defaults to 0, and must be 0 for a plain font.

--- Kerning comes from the font's GPOS `kern` feature when it has one,
--- else its legacy `kern` table. There is no shaping, ligature
--- substitution, or color emoji. CFF-flavored OpenType fonts and
--- hinting are not supported.
--- @param bytes string The contents of a `.ttf` (or `.ttc`) file.
--- @param opts? canvas.TrueTypeOpts
--- @return canvas.Font
function M.truetype(bytes, opts)
  if type(bytes) ~= 'string' then error('font.truetype: expected a string of font bytes', 2) end
  local o = options.check(opts, TRUETYPE_OPTIONS, 'font.truetype') --[[@as canvas.TrueTypeOpts]]
  local index = o.index --[[@as integer]]
  if index % 1 ~= 0 then error('font.truetype: index must be a whole number', 2) end
  local ok, parsed = pcall(Ttf.parse, bytes, index)
  if not ok then error(parsed, 2) end
  local parser = parsed --[[@as canvas.TtfFont]]
  local glyphs = setmetatable({}, {
    __index = function(t, cp)
      local glyph_index = parser:glyph_index(cp)
      if glyph_index == 0 then return nil end
      local rec = { advance = parser:advance(glyph_index), glyph_index = glyph_index }
      rawset(t, cp, rec)
      return rec
    end,
  })
  return setmetatable({
    height = parser.ascent - parser.descent + parser.line_gap,
    ascent = parser.ascent,
    _descent = -parser.descent,
    _glyphs = glyphs,
    _parser = parser,
    _em = parser.units_per_em,
    _size = o.size,
    _flat = {},
  }, Font)
end

local find_cache = {} --- @type table<string, canvas.Font>

--- @param spec string
--- @return boolean
local function is_path(spec)
  return spec:find '[/\\]' ~= nil
    or spec:lower():match '%.ttf$' ~= nil
    or spec:lower():match '%.ttc$' ~= nil
    or spec:lower():match '%.otf$' ~= nil
end

--- @param path string
--- @return string?
local function read_file(path)
  local f = io.open(path, 'rb')
  if not f then return nil end
  local bytes = f:read '*a'
  f:close()
  return bytes
end

--- The names of each face in the font file at `path`, or nil when it
--- cannot be read as a font.
--- @param path string
--- @return canvas.TtfNames[]?
local function file_names(path)
  local f = io.open(path, 'rb')
  if not f then return nil end
  local ok, names = pcall(Ttf.read_names, f)
  f:close()
  return ok and names or nil
end

--- @param path string
--- @return string
local function expand_home(path)
  if path:sub(1, 1) == '~' then return (os.getenv 'HOME' or '') .. path:sub(2) end
  return path
end

--- @return any
local function vim_ref() return rawget(_G, 'vim') end

--- @class canvas.FontRequest
--- @field family string
--- @field bold boolean
--- @field italic boolean

--- @param s string
--- @return string
local function normalize_name(s) return (s:lower():gsub('[%s%-_%.]', '')) end

--- One `guifont` entry parsed: its family name plus the bold and italic
--- markers in its `:h14:b:i` suffixes (the GTK space-separated size form
--- is recognised too). An underscore stands for a space, as in
--- `Fira_Code:h12`.
--- @param entry string
--- @return canvas.FontRequest
local function parse_family_entry(entry)
  local e = entry:gsub('\\,', ','):gsub('\\ ', ' '):gsub('_', ' ')
  local colon = e:find(':', 1, true)
  local family = colon and e:sub(1, colon - 1) or e
  local rest = colon and e:sub(colon + 1) or ''
  family = (family:gsub('^%s+', ''):gsub('%s+$', ''))
  if rest == '' then
    local stripped = family:match '^(.-)%s+%d[%d%.]*$'
    if stripped and stripped ~= '' then family = stripped end
  end
  local req = { family = family, bold = false, italic = false }
  for token in rest:gmatch '[^:]+' do
    local t = token:lower()
    if t == 'b' or t == 'bold' or t == 'sb' or t == 'semibold' then
      req.bold = true
    elseif t == 'i' or t == 'italic' then
      req.italic = true
    end
  end
  return req
end

--- The entries of a `guifont` value: a comma-separated fallback list.
--- @param list string
--- @return canvas.FontRequest[]
local function split_guifont(list)
  local out = {}
  local start = 1
  for i = 1, #list do
    if list:sub(i, i) == ',' and list:sub(i - 1, i - 1) ~= '\\' then
      local entry = list:sub(start, i - 1)
      if entry ~= '' and entry ~= '*' then out[#out + 1] = parse_family_entry(entry) end
      start = i + 1
    end
  end
  local entry = list:sub(start)
  if entry ~= '' and entry ~= '*' then out[#out + 1] = parse_family_entry(entry) end
  return out
end

--- @return string[]
local function font_dirs()
  local dirs = {}
  local function add(d)
    if d and d ~= '' then dirs[#dirs + 1] = d end
  end
  local home = os.getenv 'HOME' or os.getenv 'USERPROFILE'
  if jit.os == 'OSX' then
    if home then add(home .. '/Library/Fonts') end
    add '/Library/Fonts'
    add '/System/Library/Fonts'
  elseif jit.os == 'Windows' then
    local localappdata = os.getenv 'LOCALAPPDATA'
    if localappdata then add(localappdata .. '\\Microsoft\\Windows\\Fonts') end
    add((os.getenv 'WINDIR' or os.getenv 'SystemRoot' or 'C:\\Windows') .. '\\Fonts')
  else
    local xdg = os.getenv 'XDG_DATA_HOME'
    if xdg then add(xdg .. '/fonts') end
    if home then
      add(home .. '/.local/share/fonts')
      add(home .. '/.fonts')
    end
    local prefix = os.getenv 'PREFIX'
    if prefix then add(prefix .. '/share/fonts') end
    add '/usr/local/share/fonts'
    add '/usr/share/fonts'
    add '/system/fonts'
  end
  return dirs
end

local cached_files --- @type string[]?

--- @return string[]
local function font_files()
  if cached_files then return cached_files end
  local files = {} --- @type string[]
  local vim = vim_ref()
  if vim and vim.fn then
    local seen = {} --- @type table<string, true>
    local function walk(dir)
      local real = vim.fn.resolve(dir)
      if seen[real] then return end
      seen[real] = true
      local ok, entries = pcall(vim.fn.readdir, dir)
      if not ok or type(entries) ~= 'table' then return end
      table.sort(entries)
      for _, name in ipairs(entries) do
        local path = dir .. '/' .. name
        local lower = name:lower()
        if vim.fn.isdirectory(path) == 1 then
          walk(path)
        elseif lower:match '%.ttf$' or lower:match '%.ttc$' or lower:match '%.otf$' then
          files[#files + 1] = path
        end
      end
    end
    for _, d in ipairs(font_dirs()) do
      walk(d)
    end
  end
  cached_files = files
  return files
end

--- @param path string
--- @param index integer
--- @param o canvas.TrueTypeOpts
--- @return canvas.Font?
local function load_font_file(path, index, o)
  local bytes = read_file(path)
  if not bytes then return nil end
  local ok, font = pcall(M.truetype, bytes, { size = o.size, index = index })
  if not ok then return nil end
  return font
end

--- @param req canvas.FontRequest
--- @param names canvas.TtfNames
--- @return integer
local function match_score(req, names)
  local want = normalize_name(req.family)
  local base = 0
  if names.full and normalize_name(names.full) == want then
    base = 30
  elseif names.family and normalize_name(names.family) == want then
    base = 20
  else
    return 0
  end
  local sub = (names.subfamily or ''):lower()
  local style_ok = true
  if req.bold and not sub:find 'bold' and not sub:find 'semibold' and not sub:find 'black' then
    style_ok = false
  end
  if req.italic and not sub:find 'italic' and not sub:find 'oblique' then style_ok = false end
  if style_ok then base = base + 5 end
  if
    not req.bold
    and not req.italic
    and (sub == '' or sub == 'regular' or sub == 'book' or sub == 'normal')
  then
    base = base + 2
  end
  return base
end

--- `fc-match`'s answer for `req`: a file path and face index, or nil when
--- fontconfig is not there. With `verify`, a substituted font whose own
--- family name does not match the request is rejected.
--- @param req canvas.FontRequest
--- @param verify boolean
--- @return string? path
--- @return integer? index
local function fc_match(req, verify)
  local vim = vim_ref()
  if not vim or not vim.fn or vim.fn.exepath 'fc-match' == '' then return nil end
  local pattern = req.family
  local styles = {}
  if req.bold then styles[#styles + 1] = 'Bold' end
  if req.italic then styles[#styles + 1] = 'Italic' end
  if #styles > 0 then pattern = pattern .. ':style=' .. table.concat(styles, ' ') end
  local ok, out = pcall(
    function() return vim.fn.system { 'fc-match', '-f', '%{file} %{index}\n', pattern } end
  )
  if not ok or type(out) ~= 'string' then return nil end
  local path, index_text = out:match '^(.*) (%d+)\n$'
  if not path then return nil end
  local index = tonumber(index_text) --[[@as integer]]
  if verify then
    local faces = file_names(path)
    local names = faces and faces[index + 1]
    if not names or match_score(req, names) == 0 then return nil end
  end
  return path, index
end

--- @class canvas.IndexedFace
--- @field path string
--- @field index integer
--- @field names canvas.TtfNames

local cached_index --- @type canvas.IndexedFace[]?

--- @return canvas.IndexedFace[]
local function font_index()
  if cached_index then return cached_index end
  local list = {} --- @type canvas.IndexedFace[]
  for _, candidate in ipairs(font_files()) do
    for i, names in ipairs(file_names(candidate) or {}) do
      if names.family or names.full then
        list[#list + 1] = { path = candidate, index = i - 1, names = names }
      end
    end
  end
  cached_index = list
  return list
end

--- @param req canvas.FontRequest
--- @param o canvas.TrueTypeOpts
--- @param verify boolean
--- @return canvas.Font?
local function resolve_family(req, o, verify)
  local path, index = fc_match(req, verify)
  if path then
    local font = load_font_file(path, index --[[@as integer]], o)
    if font then return font end
  end
  local best --- @type {score: integer, path: string, index: integer}?
  for _, entry in ipairs(font_index()) do
    local score = match_score(req, entry.names)
    if score > 0 and (not best or score > best.score) then
      best = { score = score, path = entry.path, index = entry.index }
    end
  end
  if best then return load_font_file(best.path, best.index, o) end
  return nil
end

--- @param o canvas.TrueTypeOpts
--- @return canvas.Font?
local function first_font_with_glyph(o)
  for _, entry in ipairs(font_index()) do
    local font = load_font_file(entry.path, entry.index, o)
    if font and (font:has(65) or font:has(32)) then return font end
  end
  return nil
end

--- One font the user asked for, in the order `default` tries them. Only
--- `vim.g.canvas_font` is `required`, because it is canvas's own setting;
--- the others are shared with other tools and may name fonts canvas
--- cannot load.
--- @class canvas.FontPreference
--- @field raw string
--- @field path boolean
--- @field req? canvas.FontRequest
--- @field required? boolean

--- @return canvas.FontPreference[]
local function preference_entries()
  local entries = {} --- @type canvas.FontPreference[]
  local vim = vim_ref()
  local function add_var(value, required)
    if type(value) == 'string' and value ~= '' then
      if is_path(value) then
        entries[#entries + 1] = { raw = value, path = true, required = required }
      else
        entries[#entries + 1] =
          { raw = value, path = false, req = parse_family_entry(value), required = required }
      end
    end
  end
  if vim then
    local g = vim.g or {}
    add_var(g.canvas_font, true)
    add_var(g.font, false)
    local guifont = vim.o and vim.o.guifont
    if type(guifont) == 'string' and guifont ~= '' then
      for _, req in ipairs(split_guifont(guifont)) do
        entries[#entries + 1] = { raw = req.family, path = false, req = req }
      end
    end
  end
  return entries
end

-- Only fontconfig resolves the generic families. Where it is missing,
-- these are tried in order: the monospace and then the sans-serif fonts
-- that macOS, Windows, and most Linux distributions install.
local STAND_INS = {
  'Menlo',
  'Consolas',
  'DejaVu Sans Mono',
  'Helvetica',
  'Arial',
  'DejaVu Sans',
}

--- Find a font by file path or family name, load it, and return it. With
--- no spec, the search follows `vim.g.canvas_font`, `vim.g.font`, and
--- `guifont`, then the generic families, then the platforms' usual
--- monospace and sans-serif families, then any font on the system.
--- @param spec? string A font file path, or a family name (optionally a `guifont`-style entry such as `JetBrains Mono:h14:b`).
--- @param opts? canvas.TrueTypeOpts
--- @return canvas.Font
function M.find(spec, opts)
  if spec ~= nil and type(spec) ~= 'string' then error('font.find: spec must be a string', 2) end
  local o = options.check(opts, TRUETYPE_OPTIONS, 'font.find') --[[@as canvas.TrueTypeOpts]]
  local index = o.index --[[@as integer]]
  if index % 1 ~= 0 then error('font.find: index must be a whole number', 2) end
  local function cached(key, font)
    find_cache[key] = font
    return font
  end
  if spec and is_path(spec) then
    local key = table.concat({ 'path', spec, tostring(index), tostring(o.size) }, '|')
    local hit = find_cache[key]
    if hit then return hit end
    local bytes = read_file(expand_home(spec))
    if not bytes then error(('font.find: cannot read %q'):format(spec), 2) end
    local ok, font = pcall(M.truetype, bytes, { size = o.size, index = index })
    if not ok then error(tostring(font):gsub('^font%.truetype', 'font.find'), 2) end
    return cached(key, font)
  end
  if spec then
    local key = table.concat({ 'family', spec, tostring(o.size) }, '|')
    local hit = find_cache[key]
    if hit then return hit end
    local req = parse_family_entry(spec)
    local font = resolve_family(req, o, true)
    if not font then
      error(
        ('font.find: no font found for %q (family %q); set vim.g.canvas_font to a font file path'):format(
          spec,
          req.family
        ),
        2
      )
    end
    return cached(key, font)
  end
  local entries = preference_entries()
  local raws = {}
  for i, e in ipairs(entries) do
    raws[i] = e.raw
  end
  local key =
    table.concat({ 'chain', table.concat(raws, ','), tostring(index), tostring(o.size) }, '|')
  local hit = find_cache[key]
  if hit then return hit end
  for _, entry in ipairs(entries) do
    local font
    if entry.path then
      font = load_font_file(expand_home(entry.raw), index, o)
    else
      font = resolve_family(entry.req --[[@as canvas.FontRequest]], o, true)
    end
    if font then return cached(key, font) end
    if entry.required then
      error(('font.find: cannot load vim.g.canvas_font = %q'):format(entry.raw), 2)
    end
  end
  for _, generic in ipairs { 'monospace', 'sans-serif' } do
    local font = resolve_family({ family = generic, bold = false, italic = false }, o, false)
    if font then return cached(key, font) end
  end
  for _, family in ipairs(STAND_INS) do
    local font = resolve_family({ family = family, bold = false, italic = false }, o, true)
    if font then return cached(key, font) end
  end
  local any_font = first_font_with_glyph(o)
  if any_font then return cached(key, any_font) end
  error(
    ('font.find: no font found (tried %s; searched %s); set vim.g.canvas_font to a font file path'):format(
      #entries > 0 and table.concat(raws, ', ') or 'nothing',
      table.concat(font_dirs(), ', ')
    ),
    2
  )
end

--- @param opts? canvas.TrueTypeOpts
--- @return canvas.Font
function M.default(opts)
  local ok, font = pcall(M.find, nil, opts)
  if not ok then error(font, 2) end
  return font
end

M.TEXT_OPTIONS.font = options.instance(M.is, 'a font from canvas.font')

return M
