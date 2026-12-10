local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local font = require 'spec.support.font'
local pixel = require 'spec.support.pixel'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color

--- @param img canvas.Image
--- @return integer count
--- @return integer[]? bounds Inclusive {minx, miny, maxx, maxy} of the ink, or nil.
local function ink(img)
  local count, bounds = 0, nil
  local get = pixel.reader(img)
  for y = 0, img.h - 1 do
    for x = 0, img.w - 1 do
      if select(4, get(x, y)) > 0 then
        count = count + 1
        if bounds then
          bounds[1], bounds[2] = math.min(bounds[1], x), math.min(bounds[2], y)
          bounds[3], bounds[4] = math.max(bounds[3], x), math.max(bounds[4], y)
        else
          bounds = { x, y, x, y }
        end
      end
    end
  end
  return count, bounds
end

--- @param str string
--- @param opts? table
--- @param w? integer
--- @param h? integer
--- @return canvas.Image
local function drawn(str, opts, w, h)
  local img = canvas.image(w or 48, h or 40)
  opts = opts or {}
  local x, y = opts.x or 0, opts.y or 0
  opts.x, opts.y = nil, nil
  opts.font = opts.font or font
  if not opts.size and not opts.scale then opts.size = 10 end
  img:text(str, x, y, color.WHITE, opts)
  return img
end

describe('text', function()
  it('places glyphs on the baseline, descenders below it', function()
    local count_a, bounds_a = ink(drawn 'A')
    assert.deep_equal(bounds_a, { 0, 1, 4, 7 })
    assert.equal(count_a, 35)
    local _, bounds_g = ink(drawn 'g')
    assert.deep_equal(bounds_g, { 0, 3, 3, 9 })
  end)

  it('decodes UTF-8 into one glyph per code point', function()
    local _, bounds = ink(drawn '\195\169')
    assert.deep_equal(bounds, { 0, 0, 2, 2 })
    local l = font:layout('\195\169', { size = 10 })
    assert.equal(#l.placed, 1)
    assert.equal(l.placed[1].code, 233)
  end)

  it('falls back to U+FFFD for missing glyphs and invalid UTF-8', function()
    local _, bounds = ink(drawn '\228\184\173')
    assert.deep_equal(bounds, { 1, 1, 5, 7 })
    local _, bounds2 = ink(drawn '\255A')
    assert.deep_equal(bounds2, { 1, 1, 11, 7 })
  end)

  it('scales glyphs to the em size', function()
    local count, bounds = ink(drawn('A', { size = 20 }))
    assert.deep_equal(bounds, { 0, 2, 9, 15 })
    assert.equal(count, 140)
  end)

  it('adds spacing between glyphs, not after the last', function()
    local _, bounds = ink(drawn('??', { spacing = 1 }))
    assert.deep_equal(bounds, { 0, 1, 7, 3 })
    assert.deep_equal({ font:measure('??', { spacing = 1, size = 10 }) }, { 9, 10 })
  end)

  it('starts each line at the origin, one line height down', function()
    local img = drawn '?'
    assert.ok(select(4, pixel.get(img, 0, 1)) > 0)
    local img2 = drawn '?\n?'
    assert.ok(select(4, pixel.get(img2, 0, 13)) > 0)
    assert.ok(select(4, pixel.get(img2, 0, 8)) == 0)
    local img3 = drawn('?\n?', { line_height = 12 })
    assert.ok(select(4, pixel.get(img3, 0, 15)) > 0)
  end)

  it('measures the same layout it draws', function()
    for _, s in ipairs { 'A', 'Ag', 'z?A', 'A\nAAA\n', '\255', '' } do
      local w, h = font:measure(s, { size = 20 })
      local img = drawn(s, { size = 20 }, 48, 64)
      for y = 0, img.h - 1 do
        for x = 0, img.w - 1 do
          if select(4, pixel.get(img, x, y)) > 0 then
            assert.ok(y < h, ('%q inks row %d outside measured height %s'):format(s, y, h))
            assert.ok(
              x < w or s:find '\n',
              ('%q inks column %d outside measured width %s'):format(s, x, w)
            )
          end
        end
      end
    end
    assert.deep_equal({ font:measure('A\nAAA', { size = 10 }) }, { 21, 20 })
    assert.deep_equal({ font:measure('', { size = 10 }) }, { 0, 10 })
  end)

  it('aligns each line horizontally around x', function()
    local img = drawn('AA\nA', { x = 14, align = 'center' })
    assert.ok(select(4, pixel.get(img, 7, 1)) > 0)
    assert.equal(select(4, pixel.get(img, 6, 1)), 0)
    local _, bounds = ink(drawn('A', { x = 14, align = 'right' }))
    assert.deep_equal(bounds, { 7, 1, 11, 7 })
  end)

  it('aligns the block vertically around y', function()
    local img = drawn('?', { y = 20, valign = 'bottom' })
    assert.ok(select(4, pixel.get(img, 0, 13)) > 0)
    assert.ok(select(4, pixel.get(img, 0, 8)) == 0)
    local img2 = drawn('?\n?', { y = 20, valign = 'middle' })
    assert.ok(select(4, pixel.get(img2, 0, 11)) > 0)
    assert.ok(select(4, pixel.get(img2, 0, 21)) > 0)
  end)

  it('anchors the first line baseline with valign = baseline', function()
    local img = drawn('?', { y = 13, valign = 'baseline' })
    assert.ok(select(4, pixel.get(img, 0, 6)) > 0)
    assert.equal(select(4, pixel.get(img, 0, 5)), 0)
    assert.equal(select(4, pixel.get(img, 0, 9)), 0)
  end)

  it('blends a translucent paint', function()
    local img = canvas.image(4, 4, color.rgb(0, 0, 200))
    img:text('?', 0, 0, color.rgb(200, 0, 0, 51), { font = font, size = 10 })
    assert.deep_equal({ pixel.get(img, 0, 1) }, { 40, 0, 160, 255 })
  end)

  it('requires a font', function()
    local img = canvas.image(8, 8)
    assert.raises(
      function() img:text('A', 0, 0, color.WHITE, { size = 10 }) end,
      'font is required'
    )
  end)

  it('gives text as a path that fills to the same pixels', function()
    local opts = { size = 20, align = 'right', valign = 'middle' }
    local img =
      drawn('Ag\n?', { x = 30, y = 20, size = 20, align = 'right', valign = 'middle' }, 40, 48)
    local filled = canvas.image(40, 48)
    filled:fill_path(font:path('Ag\n?', 30, 20, opts), color.WHITE)
    assert.equal(filled:bytes(), img:bytes())
  end)

  it('draws through a transform', function()
    local img = canvas.image(16, 16)
    img:text('A', 0, 0, color.WHITE, {
      font = font,
      size = 10,
      transform = canvas.transform():translate(10, 0):rotate(math.pi / 2),
    })
    local count, bounds = ink(img)
    assert.equal(count, 35)
    assert.deep_equal(bounds, { 2, 0, 8, 4 })
  end)

  it('accepts a fractional size', function()
    local w, h = font:measure('A', { size = 15 })
    assert.ok(math.abs(w - 10.5) < 1e-9, 'width scales to 10.5')
    assert.equal(h, 15)
  end)

  it(
    'measures with the same options it draws with, ignoring the ones that only place or paint',
    function()
      local opts =
        { font = font, size = 20, align = 'center', valign = 'middle', mode = 'add', opacity = 0.5 }
      assert.deep_equal({ font:measure('??', opts) }, { 16, 20 })
    end
  )
end)

describe('font layout API', function()
  it('lays out placed runs a composer can position glyphs by', function()
    local l = font:layout('ab', { size = 10 })
    assert.equal(#l.placed, 2)
    assert.deep_equal(
      { l.placed[1].code, l.placed[1].glyph, l.placed[1].x, l.placed[1].advance, l.placed[1].line },
      { 97, 97, 0, 6, 1 }
    )
    assert.deep_equal({ l.placed[2].code, l.placed[2].x }, { 98, 6 })
    assert.deep_equal({ l.w, l.h, l.line_height, l.ascent }, { 12, 10, 10, 8 })
  end)

  it('reports the fallback glyph it actually drew for a missing codepoint', function()
    assert.equal(font:has(0x4E2D), false)
    local l = font:layout '\228\184\173'
    assert.equal(l.placed[1].code, 0x4E2D)
    assert.equal(l.placed[1].glyph, 0xFFFD)
    assert.equal(font:advance(0x4E2D, { size = 10 }), font:advance(0xFFFD, { size = 10 }))
  end)

  it('reports scaled metrics and the size option', function()
    assert.deep_equal(font:metrics { size = 10, line_height = 12 }, {
      height = 10,
      ascent = 8,
      descent = 2,
      line_height = 12,
      scale = 0.01,
    })
    assert.deep_equal(font:metrics { scale = 2 }, {
      height = 20,
      ascent = 16,
      descent = 4,
      line_height = 20,
      scale = 0.02,
    })
    assert.deep_equal({ font:measure('ab', { size = 20 }) }, { 24, 20 })
    assert.raises(function() font:measure('ab', { size = 16, scale = 2 }) end, 'size and scale')
  end)

  it('wraps greedily, hard-breaks long words, and keeps explicit breaks', function()
    assert.deep_equal(font:wrap('aa bb cc', 40, { size = 10 }), { 'aa bb', 'cc' })
    assert.deep_equal(font:wrap('abcdef', 24, { size = 10 }), { 'abcd', 'ef' })
    assert.deep_equal(font:wrap('aa\nbb', 80, { size = 10 }), { 'aa', 'bb' })
    assert.deep_equal(font:wrap('', 80, { size = 10 }), { '' })
    assert.raises(function() font:wrap('aa', 0) end, 'width must be greater than zero')
  end)
end)
