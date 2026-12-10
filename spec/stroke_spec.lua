--- Stroking: line width, caps, joins, and the miter limit.

local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local pixel = require 'spec.support.pixel'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color

--- @param img canvas.Image
--- @param x integer
--- @param y integer
--- @return integer
local function alpha(img, x, y) return select(4, pixel.get(img, x, y)) end

--- @param img canvas.Image
--- @return number
local function area(img)
  local sum, get = 0.0, pixel.reader(img)
  for y = 0, img.h - 1 do
    for x = 0, img.w - 1 do
      sum = sum + select(4, get(x, y)) / 255
    end
  end
  return sum
end

--- @param got number
--- @param want number
--- @param tol number
--- @param what string
local function near(got, want, tol, what)
  assert.ok(
    math.abs(got - want) <= tol,
    ('%s: got %.4f, want %.4f +/- %g'):format(what, got, want, tol)
  )
end

--- @param path canvas.Path
--- @param opts? table
--- @param size? integer
--- @return canvas.Image
local function stroked(path, opts, size)
  local img = canvas.image(size or 24, size or 24)
  img:stroke_path(path, color.WHITE, opts)
  return img
end

describe('stroke_path', function()
  it('strokes a line centered on the path with butt caps by default', function()
    local img = stroked(canvas.path():move_to(1, 2):line_to(5, 2), { width = 2 })
    assert.equal(alpha(img, 1, 1), 255)
    assert.equal(alpha(img, 4, 2), 255)
    assert.equal(alpha(img, 0, 2), 0)
    assert.equal(alpha(img, 5, 2), 0)
    assert.equal(alpha(img, 2, 3), 0)
    near(area(img), 8, 1e-9, 'area')
  end)

  it('defaults to a one-pixel width, crisp on a half-pixel line', function()
    local img = stroked(canvas.path():move_to(0, 2.5):line_to(6, 2.5))
    assert.equal(alpha(img, 3, 2), 255)
    assert.equal(alpha(img, 3, 1), 0)
    assert.equal(alpha(img, 3, 3), 0)
  end)

  it('extends square caps by half the width and rounds round caps', function()
    local line = canvas.path():move_to(6, 6):line_to(10, 6)
    near(area(stroked(line, { width = 2, cap = 'square' })), 12, 1e-9, 'square')
    near(area(stroked(line, { width = 2, cap = 'round' })), 8 + math.pi, 0.1, 'round')
  end)

  it('never darkens a translucent stroke where its pieces overlap', function()
    local img = canvas.image(24, 24)
    local zigzag = canvas.path():move_to(2, 10):line_to(10, 10):line_to(10, 2):line_to(16, 12)
    img:stroke_path(zigzag, color.rgb(255, 255, 255, 128), { width = 3, join = 'round' })
    for y = 0, 23 do
      for x = 0, 23 do
        assert.ok(alpha(img, x, y) <= 129, ('alpha %d at %d,%d'):format(alpha(img, x, y), x, y))
      end
    end
  end)

  it('joins a closed rectangle with sharp miters by default', function()
    local img = stroked(canvas.path():rect(2, 2, 10, 10), { width = 2 })
    near(area(img), 12 * 12 - 8 * 8, 1e-6, 'area')
    assert.equal(alpha(img, 1, 1), 255)
    assert.equal(alpha(img, 6, 6), 0)
  end)

  it('cuts corners with bevel joins and rounds them with round joins', function()
    local rect = canvas.path():rect(2, 2, 10, 10)
    -- Each bevel halves a corner pixel, and half coverage rounds to 128 of 255.
    near(area(stroked(rect, { width = 2, join = 'bevel' })), 80 - 4 * 0.5, 0.01, 'bevel')
    -- Round corners are inscribed polygons, short by up to 2/3 of the 1/32 px
    -- tolerance times their combined length of 2 pi.
    near(
      area(stroked(rect, { width = 2, join = 'round' })),
      80 - 4 * (1 - math.pi / 4),
      0.15,
      'round'
    )
  end)

  it(
    'strokes curves with their true length',
    function()
      near(
        area(stroked(canvas.path():circle(12, 12, 8), { width = 2 })),
        2 * math.pi * 8 * 2,
        1,
        'ring'
      )
    end
  )

  it('falls back to a bevel past the miter limit', function()
    local spike = canvas.path():move_to(0, 4):line_to(30, 6):line_to(0, 8)
    assert.equal(alpha(stroked(spike, { width = 2 }, 48), 36, 6), 0)
    assert.ok(alpha(stroked(spike, { width = 2, miter_limit = 100 }, 48), 36, 6) > 0)
  end)

  it('draws a round-capped dot for a zero-length line', function()
    local dot = canvas.path():move_to(5, 5):line_to(5, 5)
    -- An inscribed polygon loses up to 2/3 of the 1/32 px tolerance times the
    -- circumference.
    near(area(stroked(dot, { width = 4, cap = 'round' })), math.pi * 4, 0.3, 'dot')
    near(area(stroked(dot, { width = 4 })), 0, 0, 'butt')
  end)

  it('returns its outline as a path that fills to the same pixels', function()
    local zigzag = canvas.path():move_to(3, 12):line_to(10, 4):line_to(18, 14)
    local opts = { width = 3, join = 'round', cap = 'square' }
    local stroked_img = stroked(zigzag, opts)
    local filled = canvas.image(24, 24)
    filled:fill_path(zigzag:stroke(opts), color.WHITE)
    assert.equal(filled:bytes(), stroked_img:bytes())
  end)

  it('gives an outline that can be transformed like any path', function()
    local outline = canvas.path():move_to(2, 4):line_to(8, 4):stroke { width = 2 }
    local img = canvas.image(24, 24)
    img:fill_path(outline:transformed(canvas.transform():scale(2)), color.WHITE)
    -- A 6 x 2 butt-capped line, doubled in both directions.
    near(area(img), 12 * 4, 1e-9, 'area')
  end)

  it('strokes first and transforms the outline, so width scales too', function()
    local line = canvas.path():move_to(2, 4):line_to(8, 4)
    near(
      area(stroked(line, { width = 2, transform = canvas.transform():scale(2) })),
      12 * 4,
      1e-9,
      'uniform'
    )
    -- Stretched only vertically, the 6-wide line becomes 6 tall instead of 2.
    near(
      area(stroked(line, { width = 2, transform = canvas.transform():scale(1, 3) })),
      6 * 6,
      1e-9,
      'stretched'
    )
  end)

  it('draws a square dot for a zero-length line with square caps', function()
    local dot = canvas.path():move_to(6, 6):line_to(6, 6)
    near(area(stroked(dot, { width = 4, cap = 'square' })), 16, 1e-9, 'dot')
  end)

  it('dashes an open line and honors the dash offset', function()
    local line = canvas.path():move_to(0, 6):line_to(24, 6)
    local img = stroked(line, { width = 2, dash = { 4, 4 } })
    assert.ok(alpha(img, 2, 5) > 0, 'first dash on')
    assert.equal(alpha(img, 6, 5), 0)
    assert.ok(alpha(img, 10, 5) > 0, 'second dash on')
    local shifted = stroked(line, { width = 2, dash = { 4, 4 }, dash_offset = 4 })
    assert.equal(alpha(shifted, 2, 5), 0)
    assert.ok(alpha(shifted, 6, 5) > 0, 'shifted dash on')
  end)

  it('dashes around a closed path starting at its first point', function()
    local square = canvas.path():rect(4, 4, 16, 16)
    local img = stroked(square, { width = 2, dash = { 4, 4 } })
    assert.ok(alpha(img, 6, 3) > 0, 'top edge starts with a dash')
    assert.equal(alpha(img, 10, 3), 0)
  end)

  it('rejects a dash pattern that is not positive lengths', function()
    assert.raises(
      function() stroked(canvas.path():move_to(0, 6):line_to(8, 6), { dash = { 4, 0 } }) end,
      'dash pattern'
    )
  end)

  it('stays smooth when a transform scales a small stroke up', function()
    -- A radius-4 circle stroked 0.2 wide and scaled 30x is a ring of radius 120
    -- and width 6, whose area is 2 pi 120 6. Flattening at the drawn size keeps
    -- the facets within the usual chord bound.
    local img = canvas.image(260, 260)
    img:stroke_path(canvas.path():circle(0, 0, 4), color.WHITE, {
      width = 0.2,
      transform = canvas.transform():translate(130, 130):scale(30),
    })
    near(area(img), 2 * math.pi * 120 * 6, 3, 'ring')
  end)
end)
