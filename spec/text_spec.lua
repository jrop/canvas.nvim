--- Bitmap text: BDF fonts, layout, measuring, alignment, UTF-8, and painting.

local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color

-- A tiny BDF font with a 4-pixel line: ascent 3, descent 1.
--   'A' (65) is a 2x3 block sitting on the baseline, advance 3.
--   'g' (103) is 1x2 with its lower pixel below the baseline, advance 2.
--   U+00E9 is a single dot one pixel above the baseline, advance 2.
--   '?' (63) is a 1x1 dot at the top left, advance 2, used as the fallback.
local BDF = [[
STARTFONT 2.1
FONT -test-tiny
SIZE 4 75 75
FONTBOUNDINGBOX 2 4 0 -1
STARTPROPERTIES 2
FONT_ASCENT 3
FONT_DESCENT 1
ENDPROPERTIES
CHARS 4
STARTCHAR A
ENCODING 65
DWIDTH 3 0
BBX 2 3 0 0
BITMAP
C0
C0
C0
ENDCHAR
STARTCHAR g
ENCODING 103
DWIDTH 2 0
BBX 1 2 0 -1
BITMAP
80
80
ENDCHAR
STARTCHAR eacute
ENCODING 233
DWIDTH 2 0
BBX 1 1 0 1
BITMAP
80
ENDCHAR
STARTCHAR question
ENCODING 63
DWIDTH 2 0
BBX 1 1 0 2
BITMAP
80
ENDCHAR
ENDFONT
]]

local tiny = canvas.font.bdf(BDF)

--- The set pixels of `img` as "x,y" strings, sorted, for exact shape checks.
--- @param img canvas.Image
--- @return string[]
local function lit(img)
  local out = {}
  for y = 0, img.h - 1 do
    for x = 0, img.w - 1 do
      if select(4, img:get(x, y)) > 0 then out[#out + 1] = x .. ',' .. y end
    end
  end
  table.sort(out)
  return out
end

--- @param str string
--- @param opts? table
--- @param w? integer
--- @param h? integer
--- @return canvas.Image
local function drawn(str, opts, w, h)
  local img = canvas.image(w or 12, h or 10)
  opts = opts or {}
  -- The anchor rides along in `opts` for brevity; it is not a text option.
  local x, y = opts.x or 0, opts.y or 0
  opts.x, opts.y = nil, nil
  opts.font = opts.font or tiny
  img:text(str, x, y, color.WHITE, opts)
  return img
end

describe('bdf fonts', function()
  it('reads line metrics', function()
    assert.equal(tiny.ascent, 3)
    assert.equal(tiny.height, 4)
  end)

  it(
    'places glyphs on the baseline, descenders below it',
    function()
      assert.deep_equal(lit(drawn 'Ag'), { '0,0', '0,1', '0,2', '1,0', '1,1', '1,2', '3,2', '3,3' })
    end
  )

  it('rejects text that is not a BDF font', function()
    assert.raises(function() canvas.font.bdf 'hello' end, 'BDF')
  end)
end)

describe('text', function()
  it(
    'decodes UTF-8 into one glyph per code point',
    function() assert.deep_equal(lit(drawn '\195\169'), { '0,1' }) end
  )

  it('falls back to "?" for missing glyphs and invalid UTF-8', function()
    assert.deep_equal(lit(drawn 'z'), { '0,0' })
    assert.deep_equal(lit(drawn '\255A'), { '0,0', '2,0', '2,1', '2,2', '3,0', '3,1', '3,2' })
  end)

  it(
    'scales each glyph pixel to a square block',
    function() assert.deep_equal(lit(drawn('?', { scale = 2 })), { '0,0', '0,1', '1,0', '1,1' }) end
  )

  it('adds spacing between glyphs, not after the last', function()
    assert.deep_equal(lit(drawn('??', { spacing = 1 })), { '0,0', '3,0' })
    assert.deep_equal({ tiny:measure('??', { spacing = 1 }) }, { 5, 4 })
  end)

  it('starts each line at the origin, one line height down', function()
    assert.deep_equal(lit(drawn '?\n?'), { '0,0', '0,4' })
    assert.deep_equal(lit(drawn('?\n?', { line_height = 6 })), { '0,0', '0,6' })
  end)

  it('measures the same layout it draws', function()
    for _, s in ipairs { 'A', 'Ag', 'z?A', 'A\nAAA\n', '\255', '' } do
      local w, h = tiny:measure(s, { scale = 2 })
      local img = drawn(s, { scale = 2 }, 40, 40)
      for _, p in ipairs(lit(img)) do
        local x, y = p:match '(%d+),(%d+)'
        assert.ok(
          tonumber(x) < w and tonumber(y) < h,
          ('%q draws %s outside %dx%d'):format(s, p, w, h)
        )
      end
    end
    assert.deep_equal({ tiny:measure 'A\nAAA' }, { 9, 8 })
    assert.deep_equal({ tiny:measure '' }, { 0, 4 })
  end)

  it('aligns each line horizontally around x', function()
    -- "AA" is 6 wide and "A" is 3; centered on x = 6 they start at 3 and 4.5.
    local img = drawn('AA\nA', { x = 6, align = 'center' })
    assert.ok(select(4, img:get(3, 0)) > 0)
    assert.equal(select(4, img:get(2, 0)), 0)
    assert.ok(select(4, img:get(5, 4)) > 0)
    assert.deep_equal(
      lit(drawn('A', { x = 6, align = 'right' })),
      { '3,0', '3,1', '3,2', '4,0', '4,1', '4,2' }
    )
  end)

  it('aligns the block vertically around y', function()
    assert.deep_equal(lit(drawn('?', { y = 8, valign = 'bottom' })), { '0,4' })
    assert.deep_equal(lit(drawn('?\n?', { y = 4, valign = 'middle' })), { '0,0', '0,4' })
  end)

  it("blends a translucent paint and passes the text's position to a function", function()
    local img = canvas.image(4, 4, color.rgb(0, 0, 200))
    img:text('?', 0, 0, color.rgb(200, 0, 0, 51), { font = tiny })
    assert.deep_equal({ img:get(0, 0) }, { 40, 0, 160, 255 })
    img = canvas.image(8, 4)
    img:text('??', 0, 0, function(_, _, u) return u * 255, 0, 0 end, { font = tiny })
    -- u spans the drawn glyph pixels, x = 0..3, so pixel 2's center sits at
    -- u = 2.5 / 3, and 255u lands just under 212.5 in floating point.
    assert.deep_equal({ img:get(2, 0) }, { 212, 0, 0, 255 })
  end)

  it('ships an 8x8 default font covering printable ASCII', function()
    local font = canvas.font.default
    assert.equal(font.height, 8)
    assert.deep_equal({ font:measure('ab\nc', { scale = 2 }) }, { 32, 32 })
    for b = 32, 126 do
      assert.ok(font.glyphs[b], 'glyph ' .. b)
    end
    local img = canvas.image(8, 8)
    img:text('T', 0, 0, color.WHITE)
    -- The T's bar spans x = 0..5 of its top row; its stem is x = 2..3 below.
    assert.ok(select(4, img:get(0, 0)) > 0 and select(4, img:get(5, 0)) > 0)
    assert.equal(select(4, img:get(6, 0)), 0)
    assert.ok(select(4, img:get(3, 3)) > 0)
    assert.equal(select(4, img:get(0, 3)), 0)
  end)

  it('gives text as a path that fills to the same pixels', function()
    local opts = { scale = 2, align = 'right', valign = 'middle' }
    local img = drawn(
      'Ag\n?',
      { x = 10, y = 8, font = tiny, scale = 2, align = 'right', valign = 'middle' },
      16,
      16
    )
    local filled = canvas.image(16, 16)
    filled:fill_path(tiny:path('Ag\n?', 10, 8, opts), color.WHITE)
    assert.equal(filled:bytes(), img:bytes())
  end)

  it('draws through a transform', function()
    -- A quarter turn, then 5 right: the 2 x 3 'A' block lies on its side,
    -- 3 wide and 2 tall, at x = 2..4.
    local img = canvas.image(8, 8)
    img:text(
      'A',
      0,
      0,
      color.WHITE,
      { font = tiny, transform = canvas.transform():translate(5, 0):rotate(math.pi / 2) }
    )
    assert.deep_equal(lit(img), { '2,0', '2,1', '3,0', '3,1', '4,0', '4,1' })
  end)

  it("anchors the first line's baseline with valign = baseline", function()
    -- The tiny font's ascent is 3, so a baseline at y = 5 puts the line's top
    -- at y = 2, where '?' has its one pixel.
    assert.deep_equal(lit(drawn('?', { y = 5, valign = 'baseline' })), { '0,2' })
  end)

  it(
    'accepts a fractional scale',
    function() assert.deep_equal({ tiny:measure('?', { scale = 1.5 }) }, { 3, 6 }) end
  )

  it("puts the built-in font's baseline under the last row of capitals", function()
    -- 'A' is inked in rows 1..7 of its 8; row 8 is for descenders.
    local img = canvas.image(8, 30)
    img:text('A', 0, 20, color.WHITE, { valign = 'baseline' })
    -- Its bottom row, 0xCC, inks columns 0..1 and 4..5.
    assert.ok(select(4, img:get(0, 19)) > 0, 'row 19 inked')
    assert.equal(select(4, img:get(0, 20)), 0)
  end)

  it(
    'measures with the same options it draws with, ignoring the ones that only place or paint',
    function()
      local opts =
        { font = tiny, scale = 2, align = 'center', valign = 'middle', mode = 'add', opacity = 0.5 }
      assert.deep_equal({ tiny:measure('??', opts) }, { 8, 8 })
    end
  )
end)
