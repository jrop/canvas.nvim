--- @diagnostic disable: assign-type-mismatch
--- @diagnostic disable: call-non-callable
--- @diagnostic disable: duplicate-require
--- @diagnostic disable: duplicate-set-field
--- @diagnostic disable: missing-fields
--- @diagnostic disable: need-check-nil
--- @diagnostic disable: param-type-mismatch
--- @diagnostic disable: return-type-mismatch
--- @diagnostic disable: type-not-found
--- @diagnostic disable: undefined-field
--- @diagnostic disable: unresolved-require
--- @diagnostic disable: unused

--- Tests for bitmap text rendering on the canvas.

local Canvas = require 'canvas'
local Color = Canvas.Color

--- A tiny 2x2 font, so renderer assertions stay independent of the default data.
--- @return canvas.Font
local function fixture()
  return {
    width = 2,
    height = 2,
    advance = 2,
    glyphs = {
      [65] = { 0x1, 0x2 }, -- A: left on the first row, right on the second
      [66] = { 0x2, 0x1 }, -- B: the mirror image
      [63] = { 0x3, 0x3 }, -- ?: filled
    },
  }
end

describe('canvas: text', function()
  it('measures a single line from the font metrics', function()
    local c = Canvas.new(20, 10)
    local w, h = c:measure_text('AB', { font = fixture() })
    assert.are.same(4, w)
    assert.are.same(2, h)
  end)

  it('measures the widest line and the requested line height', function()
    local c = Canvas.new(20, 10)
    local w, h = c:measure_text('AB\nA', { font = fixture(), line_height = 6 })
    assert.are.same(4, w)
    assert.are.same(8, h)
  end)

  it('scales measurements with scale and spacing', function()
    local c = Canvas.new(20, 10)
    local w, h = c:measure_text('AB', { font = fixture(), scale = 2, spacing = 1 })
    assert.are.same(9, w)
    assert.are.same(4, h)
  end)

  it('draws the set bits of each glyph', function()
    local c = Canvas.new(6, 4)
    c:text(1, 1, 'A', Color.rgb(255, 0, 0), { font = fixture() })

    local function red(x, y) return c:get(x, y).r end
    assert.are.same(255, red(1, 1), 'first row, left bit')
    assert.are.same(0, red(2, 1), 'first row, right bit is clear')
    assert.are.same(0, red(1, 2), 'second row, left bit is clear')
    assert.are.same(255, red(2, 2), 'second row, right bit')
    assert.are.same(0, red(0, 0), 'nothing outside the glyph')
  end)

  it('scales each glyph pixel into a block', function()
    local c = Canvas.new(10, 10)
    c:text(2, 3, 'A', Color.rgb(255, 0, 0), { font = fixture(), scale = 2 })

    local function red(x, y) return c:get(x, y).r end
    assert.are.same(255, red(2, 3), 'top-left of the first block')
    assert.are.same(255, red(3, 4), 'bottom-right of the first block')
    assert.are.same(0, red(4, 3), 'the next glyph pixel is not set')
    assert.are.same(255, red(4, 5), 'top-left of the second block')
    assert.are.same(255, red(5, 6), 'bottom-right of the second block')
  end)

  it('leaves the requested spacing between glyphs', function()
    local c = Canvas.new(10, 6)
    c:text(0, 0, 'AB', Color.rgb(255, 0, 0), { font = fixture(), spacing = 1 })

    local function red(x, y) return c:get(x, y).r end
    assert.are.same(255, red(0, 0), 'A starts at the origin')
    assert.are.same(255, red(1, 1), 'A uses the second row')
    assert.are.same(0, red(2, 0), 'the spacing gap is empty')
    assert.are.same(255, red(4, 0), 'B starts one pixel after the gap')
    assert.are.same(255, red(3, 1), 'B uses the second row')
  end)

  it('returns to the origin on a newline and advances by line height', function()
    local c = Canvas.new(6, 10)
    c:text(1, 2, 'A\nB', Color.rgb(255, 0, 0), { font = fixture(), line_height = 5 })

    local function red(x, y) return c:get(x, y).r end
    assert.are.same(255, red(1, 2), 'A on the first line')
    assert.are.same(255, red(2, 3), 'A occupies the second row')
    assert.are.same(255, red(2, 7), 'B starts at the original x on the next line')
    assert.are.same(255, red(1, 8), 'B occupies the second row there')
  end)

  it('blends the text color over the existing pixel', function()
    local c = Canvas.new(2, 2, Color.rgb(0, 0, 255, 255))
    c:text(0, 0, '?', Color.rgb(255, 0, 0, 128), { font = fixture() })

    local color = c:get(0, 0)
    assert.is_true(color.r > 100 and color.r < 160, 'red is blended, got ' .. color.r)
    assert.is_true(color.b > 100 and color.b < 160, 'blue is blended, got ' .. color.b)
    assert.are.same(0, color.g)
  end)

  it('substitutes the fallback glyph for an unknown character', function()
    local c = Canvas.new(4, 4)
    c:text(0, 0, '\127', Color.rgb(255, 0, 0), { font = fixture() })

    local function red(x, y) return c:get(x, y).r end
    assert.are.same(255, red(0, 0), 'the fallback fills the first row')
    assert.are.same(255, red(1, 1), 'the fallback fills the second row')
  end)
end)

describe('canvas: default bitmap font', function()
  it('is requireable and covers printable ASCII as 8x8 glyphs', function()
    local Font = require 'canvas.font'
    assert.are.same(8, Font.width)
    assert.are.same(8, Font.height)
    assert.are.same(8, Font.advance)

    for byte = 32, 126 do
      local glyph = Font.glyphs[byte]
      assert.is_not_nil(glyph, 'missing glyph for byte ' .. byte)
      assert.are.same(8, #glyph, 'glyph ' .. byte .. ' needs eight rows')
    end
    assert.is_not_nil(Font.glyphs[63], 'the fallback question mark must exist')

    for _, row in ipairs(Font.glyphs[32]) do
      assert.are.same(0, row, 'space must be blank')
    end

    local has_pixels = false
    for _, row in ipairs(Font.glyphs[65]) do
      if row ~= 0 then has_pixels = true end
    end
    assert.is_true(has_pixels, 'A must have set pixels')
  end)

  it('is exposed on Canvas and through a canvas instance', function()
    local Font = require 'canvas.font'
    local c = Canvas.new(8, 8)
    assert.are.same(Font, Canvas.Font)
    assert.are.same(Font, c.Font)
  end)

  it('uses the default font when none is supplied', function()
    local c = Canvas.new(8, 8)
    local w, h = c:measure_text 'A'
    assert.are.same(8, w)
    assert.are.same(8, h)

    c:text(0, 0, 'A', Color.rgb(255, 0, 0))
    local painted = false
    for y = 0, 7 do
      for x = 0, 7 do
        if c:get(x, y).r == 255 then painted = true end
      end
    end
    assert.is_true(painted, 'the default glyph must paint at least one pixel')
  end)

  it('treats bit 0 as the leftmost pixel', function()
    local c = Canvas.new(8, 8)
    c:text(0, 0, 'A', Color.rgb(255, 0, 0))

    local function red(x, y) return c:get(x, y).r end
    assert.are.same(255, red(2, 0), 'the apex starts at column 2')
    assert.are.same(255, red(3, 0), 'the apex ends at column 3')
    assert.are.same(0, red(1, 0), 'column 1 is clear')
    assert.are.same(0, red(4, 0), 'column 4 is clear')
  end)
end)
