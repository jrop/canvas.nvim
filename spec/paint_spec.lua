--- @diagnostic disable: assign-type-mismatch, missing-fields, param-type-mismatch
-- Some cases pass malformed values on purpose, to check they are rejected.

--- Gradients, opacity, and clip masks.

local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local font = require 'spec.support.font'
local pixel = require 'spec.support.pixel'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color
local gradient = canvas.gradient

--- @param img canvas.Image
--- @param x integer
--- @param y integer
--- @return integer[]
local function px(img, x, y) return { pixel.get(img, x, y) } end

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

local bw = { { 0, color.BLACK }, { 1, color.WHITE } }

describe('linear gradients', function()
  it('runs from the first point to the second, measured at pixel centers', function()
    local img = canvas.image(10, 1)
    img:fill_path(canvas.path():rect(0, 0, 10, 1), gradient.linear(0, 0, 10, 0, bw))
    -- Pixel 0's center is 0.05 along, i.e. 12.75 of 255, which rounds to 13.
    assert.deep_equal(px(img, 0, 0), { 13, 13, 13, 255 })
    assert.deep_equal(px(img, 9, 0), { 242, 242, 242, 255 })
  end)

  it('holds the end colors beyond its ends', function()
    local img = canvas.image(20, 1)
    img:fill_path(canvas.path():rect(0, 0, 20, 1), gradient.linear(5, 0, 10, 0, bw))
    assert.deep_equal(px(img, 1, 0), { 0, 0, 0, 255 })
    assert.deep_equal(px(img, 15, 0), { 255, 255, 255, 255 })
  end)

  it('passes through every stop, and takes hex colors', function()
    -- The middle stop sits at 0.4, which the 256-entry table holds exactly
    -- (0.4 * 255 = 102), and pixel 40's center lies 0.4 along.
    local stops = { { 0, '#ff0000' }, { 0.4, '#00ff00' }, { 1, '#0000ff' } }
    local img = canvas.image(101, 1)
    img:fill_path(canvas.path():rect(0, 0, 101, 1), gradient.linear(0.5, 0, 100.5, 0, stops))
    assert.deep_equal(px(img, 40, 0), { 0, 255, 0, 255 })
  end)

  it('fades toward a transparent stop without darkening', function()
    local img = canvas.image(10, 1)
    local fade = { { 0, color.WHITE }, { 1, color.TRANSPARENT } }
    img:fill_path(
      canvas.path():rect(0, 0, 10, 1),
      gradient.linear(0, 0, 10, 0, fade),
      { mode = 'replace' }
    )
    local r, g, b, a = pixel.get(img, 5, 0)
    assert.deep_equal({ r, g, b }, { 255, 255, 255 })
    near(a, 115, 2, 'alpha')
  end)

  it("lives in the shape's coordinates, so it turns with a transform", function()
    -- The same rotation as the paint-function spec: the shape's x axis runs
    -- down the image, and so does the gradient.
    local t = canvas.transform():translate(5, 0):rotate(math.pi / 2)
    local img = canvas.image(8, 12)
    img:fill_path(
      canvas.path():rect(0, 0, 10, 2),
      gradient.linear(0, 0, 10, 0, bw),
      { transform = t }
    )
    assert.equal((pixel.get(img, 4, 0)), 13)
    assert.equal((pixel.get(img, 4, 9)), 242)
  end)

  it('clamps stop colors like any other color', function()
    local img = canvas.image(4, 1)
    img:fill_path(
      canvas.path():rect(0, 0, 4, 1),
      gradient.linear(0, 0, 4, 0, { { 0, color.rgb(300, -20, 0) } })
    )
    assert.deep_equal(px(img, 0, 0), { 255, 0, 0, 255 })
  end)

  it('names a malformed stop', function()
    assert.raises(
      function() gradient.linear(0, 0, 1, 0, { 0, '#f00', 1, '#00f' }) end,
      'gradient.linear: stop 1 must be { offset, color }'
    )
    assert.raises(
      function() gradient.linear(0, 0, 1, 0, { { 0, { r = 1 } } }) end,
      'stop 1 color must be a color'
    )
  end)

  it('rejects stops that are missing, out of range, or out of order', function()
    assert.raises(
      function() gradient.linear(0, 0, 1, 0, {}) end,
      'at least one { offset, color } stop'
    )
    assert.raises(function() gradient.linear(0, 0, 1, 0, { { 1.5, color.WHITE } }) end, '0..1')
    assert.raises(
      function() gradient.linear(0, 0, 1, 0, { { 0.6, color.WHITE }, { 0.4, color.BLACK } }) end,
      'in order'
    )
  end)
end)

describe('radial gradients', function()
  it('runs from the center outward to the radius', function()
    local img = canvas.image(21, 21)
    img:fill_path(canvas.path():rect(0, 0, 21, 21), gradient.radial(10.5, 10.5, 10, bw))
    assert.deep_equal(px(img, 10, 10), { 0, 0, 0, 255 })
    assert.deep_equal(px(img, 0, 10), { 255, 255, 255, 255 })
    local mid = pixel.get(img, 15, 10)
    near(mid, 128, 3, 'halfway')
  end)
end)

describe('opacity', function()
  it('scales how much a fill or a draw covers', function()
    local img = canvas.image(2, 1)
    img:fill_path(canvas.path():rect(0, 0, 1, 1), color.WHITE, { opacity = 0.5 })
    img:view(1, 0, 1, 1):draw(canvas.image(1, 1, color.WHITE), 0, 0, { opacity = 0.5 })
    assert.deep_equal(px(img, 0, 0), { 255, 255, 255, 128 })
    assert.deep_equal(px(img, 1, 0), { 255, 255, 255, 128 })
  end)

  it('applies to strokes and text too', function()
    local img = canvas.image(10, 10)
    img:stroke_path(canvas.path():move_to(0, 2.5):line_to(10, 2.5), color.WHITE, { opacity = 0.5 })
    img:text('T', 0, 4, color.WHITE, { font = font, size = 10, opacity = 0.5 })
    assert.equal(select(4, pixel.get(img, 3, 2)), 128)
    assert.equal(select(4, pixel.get(img, 0, 7)), 128)
  end)

  it('must lie in 0..1', function()
    assert.raises(
      function()
        canvas.image(2, 2):fill_path(canvas.path():rect(0, 0, 1, 1), color.WHITE, { opacity = 2 })
      end,
      'opacity must be a number in 0..1'
    )
  end)
end)

describe('clip masks', function()
  it('start empty, so a fresh mask clips everything', function()
    local img = canvas.image(4, 4)
    img:fill_path(canvas.path():rect(0, 0, 4, 4), color.WHITE, { clip = canvas.mask(4, 4) })
    near(area(img), 0, 0, 'area')
  end)

  it('limit a fill to the shapes filled into them', function()
    local img = canvas.image(40, 40)
    local round = canvas.mask(40, 40):fill_path(canvas.path():circle(20, 20, 12))
    img:fill_path(canvas.path():rect(0, 0, 40, 40), color.WHITE, { clip = round })
    near(area(img), math.pi * 144, 1.5, 'area')
    assert.deep_equal(px(img, 2, 2), { 0, 0, 0, 0 })
  end)

  it('accumulate several shapes as a union', function()
    local m = canvas
      .mask(8, 4)
      :fill_path(canvas.path():rect(0, 0, 2, 4))
      :fill_path(canvas.path():rect(6, 0, 2, 4))
    local img = canvas.image(8, 4)
    img:fill_path(canvas.path():rect(0, 0, 8, 4), color.WHITE, { clip = m })
    near(area(img), 16, 1e-9, 'area')
  end)

  it('clip a drawn image, e.g. into a round avatar', function()
    local img = canvas.image(20, 20)
    local round = canvas.mask(20, 20):fill_path(canvas.path():circle(10, 10, 8))
    img:draw(canvas.image(20, 20, color.WHITE), 0, 0, { clip = round })
    near(area(img), math.pi * 64, 1.5, 'area')
  end)

  it('must match the size of the image they clip', function()
    assert.raises(
      function()
        canvas
          .image(4, 4)
          :fill_path(canvas.path():rect(0, 0, 1, 1), color.WHITE, { clip = canvas.mask(5, 4) })
      end,
      'clip mask is 5x4'
    )
  end)

  it('accepts a rect or a path as clip', function()
    local img = canvas.image(8, 4)
    img:fill_path(
      canvas.path():rect(0, 0, 8, 4),
      color.WHITE,
      { clip = { x = 2, y = 0, w = 4, h = 4 } }
    )
    near(area(img), 16, 1e-9, 'rect clip area')
    local round = canvas.image(8, 4)
    round:fill_path(canvas.path():rect(0, 0, 8, 4), color.WHITE, {
      clip = canvas.path():circle(4, 2, 2),
    })
    near(area(round), math.pi * 4, 1.5, 'path clip area')
  end)
end)

describe('pattern paint and area filter', function()
  it('fills a shape with an image in shape coordinates, clamped at its edges', function()
    local src = canvas.image.from_bytes(2, 1, '\255\0\0\255\0\255\0\255')
    local img = canvas.image(4, 2)
    img:fill_path(canvas.path():rect(0, 0, 4, 2), canvas.pattern(src, { filter = 'nearest' }))
    assert.deep_equal(px(img, 0, 0), { 255, 0, 0, 255 })
    assert.deep_equal(px(img, 1, 0), { 0, 255, 0, 255 })
    assert.deep_equal(px(img, 2, 0), { 0, 255, 0, 255 })
    assert.deep_equal(px(img, 0, 1), { 255, 0, 0, 255 })
  end)

  it('rejects a pattern whose source is not an image', function()
    assert.raises(function() canvas.pattern({}, {}) end, 'src must be an image')
  end)

  it('averages the source box a destination pixel covers when minifying', function()
    local src =
      canvas.image.from_bytes(2, 2, '\255\0\0\255\0\255\0\255\0\0\255\255\255\255\255\255')
    local img = canvas.image(1, 1)
    img:draw(src, 0, 0, { w = 1, h = 1, filter = 'area' })
    assert.deep_equal(px(img, 0, 0), { 128, 128, 128, 255 })
  end)
end)
