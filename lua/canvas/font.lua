--- Bitmap fonts: the built-in 8x8 font, a loader for BDF files, and text
--- layout.
---
--- BDF is the plain-text bitmap format of X11, and it is what most free bitmap
--- fonts with wide Unicode coverage ship as (Terminus, Spleen, GNU Unifont),
--- so loading it is what lets text go beyond ASCII without a rasterizer for
--- outline fonts.
---
--- Layout lives on the font because every position in it comes from the
--- font's advances, offsets, and line height. Measuring returns the size of
--- that layout and `Image:text` draws it, so a measured box always contains
--- what is drawn: the two cannot disagree about a missing glyph, a trailing
--- newline, or where spacing goes.

local Path = require 'canvas.path'
local bit = require 'bit'
local drawing = require 'canvas.drawing'
local options = require 'canvas.options'

local M = {}

--- One glyph's bitmap and placement. Rows are integers whose highest of `w`
--- bits is the leftmost pixel, the order BDF stores them in.
--- @class canvas.Glyph
--- @field w integer Bitmap width in pixels.
--- @field h integer Bitmap height in pixels.
--- @field x integer Left offset of the bitmap from the pen position.
--- @field y integer Top offset of the bitmap from the top of the line.
--- @field advance integer Pen movement after the glyph.
--- @field rows integer[]

--- @class canvas.Font
--- @field height integer Line height: ascent plus descent.
--- @field ascent integer Pixels from the top of the line to the baseline.
--- @field glyphs table<integer, canvas.Glyph> Keyed by Unicode code point.
local Font = {}
Font.__index = Font

--- @param v any
--- @return boolean
function M.is(v) return getmetatable(v) == Font end

--- @param height integer
--- @param ascent integer
--- @param glyphs table<integer, canvas.Glyph>
--- @return canvas.Font
local function new_font(height, ascent, glyphs)
  return setmetatable({ height = height, ascent = ascent, glyphs = glyphs }, Font)
end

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

--- Decode UTF-8 into code points. A byte that does not start a well-formed
--- sequence becomes U+FFFD on its own, so one bad byte costs one glyph rather
--- than swallowing the characters after it.
--- @param s string
--- @return integer[]
local function codepoints(s)
  local out = {}
  local i = 1
  while i <= #s do
    local c = s:byte(i)
    -- The lead byte fixes the sequence length; 0x80..0xC1 and 0xF5..0xFF never
    -- start a sequence.
    local len = c < 0x80 and 1
      or c >= 0xC2 and c <= 0xDF and 2
      or c >= 0xE0 and c <= 0xEF and 3
      or c >= 0xF0 and c <= 0xF4 and 4
      or 0
    local cp = len == 1 and c or len > 1 and sequence(s, i, len) or nil
    out[#out + 1] = cp or REPLACEMENT
    i = i + (cp and len or 1)
  end
  return out
end

--- What changes where glyphs go: the options `Font:_layout` reads.
--- @type canvas.OptionSpec
local LAYOUT_OPTIONS = {
  scale = options.number { above = 0, default = 1 },
  spacing = options.number { default = 0 },
  -- Its default depends on the scale, so the layout fills it in.
  line_height = options.number { above = 0 },
}

--- Options that change where glyphs go.
--- @class canvas.TextLayoutOpts
--- @field scale? number Upscale per glyph pixel. A whole number keeps glyph pixels on whole pixels; a fraction antialiases their edges. Defaults to 1.
--- @field spacing? number Extra pixels between glyphs on a line. Defaults to 0.
--- @field line_height? number Pixels from one line's top to the next. Defaults to the scaled font height.

--- One glyph placed in a text block.
--- @class canvas.PlacedGlyph
--- @field glyph canvas.Glyph
--- @field x number Pen x, relative to the block's left edge.
--- @field y number Top of the glyph's line, relative to the block's top edge.
--- @field line integer 1-based line index.

--- @class canvas.TextLayout
--- @field placed canvas.PlacedGlyph[]
--- @field widths number[] Width of each line.
--- @field w number Block width: the widest line.
--- @field h number Block height.
--- @field scale number

--- Place every glyph of `str` relative to the block's top-left corner.
--- @param str string UTF-8.
--- @param opts canvas.TextLayoutOpts Checked, with defaults filled in.
--- @return canvas.TextLayout
function Font:_layout(str, opts)
  local scale = opts.scale --[[@as number]]
  local spacing = opts.spacing --[[@as number]]
  local line_height = opts.line_height or self.height * scale
  local glyphs = self.glyphs
  local fallback = glyphs[REPLACEMENT] or glyphs[63]

  local placed, widths = {}, {} --- @type canvas.PlacedGlyph[], number[]
  local line, pen, count = 1, 0.0, 0
  local function end_line() widths[line] = count > 0 and pen - spacing or 0 end
  for _, cp in ipairs(codepoints(str)) do
    if cp == 10 then
      end_line()
      line, pen, count = line + 1, 0.0, 0
    else
      local g = glyphs[cp] or fallback
      if g then
        placed[#placed + 1] = { glyph = g, x = pen, y = (line - 1) * line_height, line = line }
        pen = pen + g.advance * scale + spacing
        count = count + 1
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

--- What `img:text` accepts, and so what `Font:measure` accepts too. Its `font`
--- default is filled in once the default font exists, below.
--- @type canvas.OptionSpec
M.TEXT_OPTIONS = options.extend(M.PATH_OPTIONS, drawing)

--- @class canvas.TextOpts: canvas.TextPathOpts, canvas.DrawingOpts
--- @field font? canvas.Font Defaults to `canvas.font.default`, the built-in 8x8 font.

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
  local l = self:_layout(str, options.check(opts, M.TEXT_OPTIONS, 'font:measure'))
  return l.w, l.h
end

--- The glyphs of `str` as a path: one rectangle per horizontal run of set
--- glyph pixels. Without alignment options, `x, y` is the top-left corner of
--- the first line.
---
--- Line positions are rounded to whole pixels, so text drawn without a
--- transform covers whole pixels exactly and stays as sharp as the bitmap.
--- Merging each run into one rectangle halves the fill cost of one square per
--- pixel, and neighboring rectangles share edges that cancel when filled.
--- @param str string UTF-8.
--- @param x number
--- @param y number
--- @param opts? canvas.TextPathOpts
--- @return canvas.Path
function Font:path(str, x, y, opts)
  check_string('font:path', str)
  options.numbers('font:path', x, y)
  local o = options.check(opts, M.PATH_OPTIONS, 'font:path') --[[@as canvas.TextPathOpts]]
  return Path.from_polylines(M.rectangles(self, str, x, y, o))
end

--- One glyph where a text block puts it: its bitmap's top-left corner in the
--- target's pixels.
--- @class canvas.PlacedGlyphAt
--- @field glyph canvas.Glyph
--- @field x number
--- @field y number

--- Where each glyph of `str` goes, with `x, y` the anchor `opts` aligns the
--- block to, and the scale of one glyph pixel. `font.rectangles` builds its
--- shapes from this, and a backend that draws glyphs some other way places
--- them by it too, so both put every glyph in the same spot.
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
    local g = placed.glyph
    out[i] =
      { glyph = g, x = lefts[placed.line] + placed.x + g.x * s, y = top + placed.y + g.y * s }
  end
  return out, s
end

--- `Font:path`'s rectangles as closed polylines, with its options already
--- checked and their defaults filled in, for `img:text`, which checks its own.
--- @param font canvas.Font
--- @param str string
--- @param x number
--- @param y number
--- @param opts canvas.TextPathOpts Checked, with defaults filled in.
--- @return canvas.Polyline[]
function M.rectangles(font, str, x, y, opts)
  local placed, s = M.place(font, str, x, y, opts)
  local out = {} --- @type canvas.Polyline[]
  for _, at in ipairs(placed) do
    local g, gx, gy = at.glyph, at.x, at.y
    for row = 1, g.h do
      local bits = g.rows[row] or 0
      local col = 0
      while col < g.w do
        if bit.band(bits, bit.lshift(1, g.w - 1 - col)) ~= 0 then
          local first = col
          while col + 1 < g.w and bit.band(bits, bit.lshift(1, g.w - 2 - col)) ~= 0 do
            col = col + 1
          end
          local x0, y0, w = gx + first * s, gy + (row - 1) * s, (col - first + 1) * s
          out[#out + 1] = { closed = true, x0, y0, x0 + w, y0, x0 + w, y0 + s, x0, y0 + s }
        end
        col = col + 1
      end
    end
  end
  return out
end

--------------------------------------------------------------------------------
-- Fonts
--------------------------------------------------------------------------------

--- @type canvas.Font
M.default = (function()
  local glyphs = {}
  for code, rows in pairs(require 'canvas.font8x8') do
    glyphs[code] = { w = 8, h = 8, x = 0, y = 0, advance = 8, rows = rows }
  end
  -- Capitals fill rows 1..7 and descenders reach row 8, so the baseline sits
  -- 7 pixels down.
  return new_font(8, 7, glyphs)
end)()

--- A whole number from a BDF field, or nil when it is missing.
--- @param s string?
--- @return integer?
local function int(s)
  local n = tonumber(s)
  return n and math.floor(n)
end

--- Parse a BDF font.
---
--- Line metrics come from the `FONT_ASCENT` and `FONT_DESCENT` properties
--- when present, and from the font bounding box otherwise. Glyphs without a
--- Unicode encoding (`ENCODING -1`) are skipped.
--- @param text string The contents of a `.bdf` file.
--- @return canvas.Font
function M.bdf(text)
  if not text:match '^%s*STARTFONT' then error('font.bdf: not a BDF font', 2) end
  local ascent = int(text:match '\nFONT_ASCENT%s+(-?%d+)')
  local descent = int(text:match '\nFONT_DESCENT%s+(-?%d+)')
  if not ascent or not descent then
    local bh, by = text:match '\nFONTBOUNDINGBOX%s+%-?%d+%s+(%-?%d+)%s+%-?%d+%s+(%-?%d+)'
    local h, yoff = int(bh), int(by)
    if not h or not yoff then error('font.bdf: missing FONT_ASCENT and FONTBOUNDINGBOX', 2) end
    ascent, descent = h + yoff, -yoff
  end

  local glyphs = {} --- @type table<integer, canvas.Glyph>
  for block in text:gmatch 'STARTCHAR.-ENDCHAR' do
    local code = int(block:match '\nENCODING%s+(-?%d+)')
    local bw, bh, bx, by = block:match '\nBBX%s+(%d+)%s+(%d+)%s+(%-?%d+)%s+(%-?%d+)'
    local w, h, xoff, yoff = int(bw), int(bh), int(bx), int(by)
    if code and code >= 0 and w and h and xoff and yoff then
      -- Rows are stored as integers, and `bit` works in 32 bits.
      if w > 32 then error(('font.bdf: glyph %d is wider than 32 pixels'):format(code), 2) end
      local bytes = math.ceil(w / 8)
      local rows = {} --- @type integer[]
      local bitmap = block:match '\nBITMAP%s*\n(.*)\nENDCHAR' or ''
      for hex in bitmap:gmatch '%x+' do
        -- Rows are padded to whole bytes on the right; shift the padding off.
        rows[#rows + 1] =
          bit.rshift(tonumber(hex:sub(1, bytes * 2), 16) --[[@as integer]], bytes * 8 - w)
      end
      glyphs[code] = {
        w = w,
        h = h,
        x = xoff,
        y = ascent - (h + yoff),
        advance = int(block:match '\nDWIDTH%s+(-?%d+)') or w,
        rows = rows,
      }
    end
  end
  return new_font(ascent + descent, ascent, glyphs)
end

M.TEXT_OPTIONS.font = options.instance(M.is, 'a font from canvas.font', M.default)

return M
