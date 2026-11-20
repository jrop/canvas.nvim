--- Paths, transforms, and antialiased filling.

local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color

--- @param img canvas.Image
--- @param x integer
--- @param y integer
--- @return integer[]
local function px(img, x, y) return { img:get(x, y) } end

--- Total coverage of a white-on-transparent image, in pixels: the sum of every
--- alpha over 255. An antialiased fill should cover its exact area.
--- @param img canvas.Image
--- @return number
local function area(img)
  local sum = 0.0
  for y = 0, img.h - 1 do
    for x = 0, img.w - 1 do
      local _, _, _, a = img:get(x, y)
      sum = sum + a / 255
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

describe('transform', function()
  it('applies chained steps to points in reverse order of writing', function()
    local t = canvas.transform():translate(10, 0):rotate(math.pi / 2)
    -- Rotated first, (1, 0) -> (0, 1), then translated.
    local x, y = t:apply(1, 0)
    near(x, 10, 1e-9, 'x')
    near(y, 1, 1e-9, 'y')
  end)

  it('inverts, so a point mapped there and back is unchanged', function()
    local t = canvas.transform():translate(7, -3):rotate(0.7):scale(2, 0.5)
    local x, y = t:inverse():apply(t:apply(4, 9))
    near(x, 4, 1e-9, 'x')
    near(y, 9, 1e-9, 'y')
    -- Inverting returns a new transform and leaves the original as it was.
    local x2, y2 = t:apply(1, 0)
    local again = canvas.transform():translate(7, -3):rotate(0.7):scale(2, 0.5)
    assert.deep_equal({ x2, y2 }, { again:apply(1, 0) })
  end)

  it('refuses to invert a transform that collapses the plane', function()
    assert.raises(function() canvas.transform():scale(0, 1):inverse() end, 'not invertible')
  end)

  it('builds from six numbers, the matrix entries a, b, c, d, e, f', function()
    local x, y = canvas.transform(2, 0, 0, 3, 10, 20):apply(1, 1)
    assert.deep_equal({ x, y }, { 12, 23 })
  end)

  it('clones, so chaining on the copy leaves the original alone', function()
    local base = canvas.transform():translate(5, 0)
    local moved = base:clone():translate(1, 0)
    assert.deep_equal({ base:apply(0, 0) }, { 5, 0 })
    assert.deep_equal({ moved:apply(0, 0) }, { 6, 0 })
  end)

  it('multiplies so the argument applies to points first', function()
    local t = canvas.transform():translate(10, 0):multiply(canvas.transform():scale(3))
    assert.deep_equal({ t:apply(1, 1) }, { 13, 3 })
  end)

  it('skews by angles in radians', function()
    local x, y = canvas.transform():skew(math.atan(1), 0):apply(0, 2)
    near(x, 2, 1e-9, 'x')
    near(y, 2, 1e-9, 'y')
  end)

  it('scales per axis, and uniformly with one argument', function()
    local x, y = canvas.transform():scale(2, 3):apply(1, 1)
    assert.deep_equal({ x, y }, { 2, 3 })
    x, y = canvas.transform():scale(4):apply(1, 1)
    assert.deep_equal({ x, y }, { 4, 4 })
  end)
end)

describe('fill_path', function()
  it('fills a pixel-aligned rectangle crisply', function()
    local img = canvas.image(6, 6)
    img:fill_path(canvas.path():rect(1, 2, 3, 2), color.WHITE)
    assert.deep_equal(px(img, 1, 2), { 255, 255, 255, 255 })
    assert.deep_equal(px(img, 3, 3), { 255, 255, 255, 255 })
    assert.deep_equal(px(img, 0, 2), { 0, 0, 0, 0 })
    assert.deep_equal(px(img, 4, 2), { 0, 0, 0, 0 })
    assert.deep_equal(px(img, 1, 4), { 0, 0, 0, 0 })
    near(area(img), 6, 1e-9, 'area')
  end)

  it('covers half of each pixel an edge splits', function()
    local img = canvas.image(4, 1)
    img:fill_path(canvas.path():rect(0.5, 0, 2, 1), color.WHITE)
    assert.deep_equal(px(img, 0, 0), { 255, 255, 255, 128 })
    assert.deep_equal(px(img, 1, 0), { 255, 255, 255, 255 })
    assert.deep_equal(px(img, 2, 0), { 255, 255, 255, 128 })
  end)

  it('covers the area of a circle', function()
    local img = canvas.image(40, 40)
    img:fill_path(canvas.path():circle(20, 20, 12), color.WHITE)
    near(area(img), math.pi * 144, 1.5, 'area')
    assert.deep_equal(px(img, 20, 20), { 255, 255, 255, 255 })
    assert.deep_equal(px(img, 2, 2), { 0, 0, 0, 0 })
  end)

  it('covers the area of an ellipse and a rounded rectangle', function()
    local img = canvas.image(60, 40)
    img:fill_path(canvas.path():ellipse(20, 20, 15, 8), color.WHITE)
    near(area(img), math.pi * 15 * 8, 1.5, 'ellipse')
    img = canvas.image(60, 40)
    img:fill_path(canvas.path():rounded_rect(5, 5, 40, 20, 6), color.WHITE)
    near(area(img), 40 * 20 - (4 - math.pi) * 36, 1.5, 'rounded rect')
  end)

  it('clips shapes that extend past every edge', function()
    local img = canvas.image(4, 4)
    img:fill_path(canvas.path():rect(-10, -10, 30, 30), color.WHITE)
    near(area(img), 16, 1e-9, 'area')
    img = canvas.image(4, 4)
    -- The diagonal x + y = 4 is the only edge inside the image.
    img:fill_path(canvas.path():polygon { { -4, -4 }, { 8, -4 }, { -4, 8 } }, color.WHITE)
    assert.deep_equal(px(img, 0, 2), { 255, 255, 255, 255 })
    assert.deep_equal(px(img, 1, 2), { 255, 255, 255, 128 })
    assert.deep_equal(px(img, 3, 3), { 0, 0, 0, 0 })
  end)

  it('fills a hole under even-odd but not under nonzero for same-direction rings', function()
    local ring = canvas.path():rect(0, 0, 6, 6):rect(2, 2, 2, 2)
    local nonzero = canvas.image(6, 6)
    nonzero:fill_path(ring, color.WHITE)
    assert.deep_equal(px(nonzero, 3, 3), { 255, 255, 255, 255 })
    local evenodd = canvas.image(6, 6)
    evenodd:fill_path(ring, color.WHITE, { rule = 'evenodd' })
    assert.deep_equal(px(evenodd, 3, 3), { 0, 0, 0, 0 })
    assert.deep_equal(px(evenodd, 1, 1), { 255, 255, 255, 255 })
  end)

  it('cuts a hole with an opposite-direction ring under nonzero', function()
    local p = canvas.path():rect(0, 0, 6, 6)
    p:move_to(2, 2):line_to(2, 4):line_to(4, 4):line_to(4, 2):close()
    local img = canvas.image(6, 6)
    img:fill_path(p, color.WHITE)
    assert.deep_equal(px(img, 3, 3), { 0, 0, 0, 0 })
    near(area(img), 32, 1e-9, 'area')
  end)

  it('fills a non-convex polygon', function()
    -- A "U": the notch between the arms stays empty.
    local img = canvas.image(6, 6)
    img:fill_path(
      canvas
        .path()
        :polygon { { 0, 0 }, { 2, 0 }, { 2, 4 }, { 4, 4 }, { 4, 0 }, { 6, 0 }, { 6, 6 }, { 0, 6 } },
      color.WHITE
    )
    assert.deep_equal(px(img, 3, 1), { 0, 0, 0, 0 })
    assert.deep_equal(px(img, 1, 1), { 255, 255, 255, 255 })
    near(area(img), 28, 1e-9, 'area')
  end)

  -- Flattened chords lie inside their curve, so a filled curve loses up to 2/3
  -- of the flattening tolerance (1/32 px) times its length; one pixel of area
  -- is that bound for these sizes.
  it('flattens quadratic and cubic curves', function()
    -- A parabolic segment closed by its chord encloses 2/3 of the triangle
    -- formed by its endpoints and control point: 2/3 * (20 * 20 / 2).
    local img = canvas.image(24, 24)
    img:fill_path(canvas.path():move_to(2, 2):quad_to(12, 22, 22, 2):close(), color.WHITE)
    near(area(img), 2 / 3 * 200, 1, 'quadratic')
    -- With controls at the far corners of a 20 x 20 square, y(t) = 60t(1 - t)
    -- and dx = 120t(1 - t) dt, so the area is 7200 * integral of t^2(1 - t)^2,
    -- i.e. 7200 / 30 = 240.
    img = canvas.image(24, 24)
    img:fill_path(canvas.path():move_to(2, 2):cubic_to(2, 22, 22, 22, 22, 2):close(), color.WHITE)
    near(area(img), 240, 1, 'cubic')
  end)

  it('fills through a transform', function()
    local square = canvas.path():rect(-5, -5, 10, 10)
    local t = canvas.transform():translate(10, 10):rotate(math.pi / 4)
    local img = canvas.image(20, 20)
    img:fill_path(square:transformed(t), color.WHITE)
    near(area(img), 100, 0.05, 'area')
    -- The rotated corner reaches 5 * sqrt(2) = 7.07 above the center.
    assert.ok(select(4, img:get(10, 3)) > 0)
    assert.deep_equal(px(img, 3, 3), { 0, 0, 0, 0 })
  end)

  it('fills through a transform option', function()
    local img = canvas.image(12, 12)
    img:fill_path(
      canvas.path():rect(1, 1, 4, 2),
      color.WHITE,
      { transform = canvas.transform():scale(2) }
    )
    near(area(img), 32, 1e-9, 'area')
    assert.deep_equal(px(img, 2, 2), { 255, 255, 255, 255 })
    assert.deep_equal(px(img, 1, 1), { 0, 0, 0, 0 })
  end)

  it('measures paint u, v across the shape, so a gradient turns with it', function()
    -- Rotated a quarter turn and moved right, the 10 x 2 rectangle stands
    -- upright at x = 3..5, and its own x axis now runs down the image.
    local t = canvas.transform():translate(5, 0):rotate(math.pi / 2)
    local img = canvas.image(8, 12)
    img:fill_path(
      canvas.path():rect(0, 0, 10, 2),
      function(_, _, u) return u * 255, 0, 0 end,
      { transform = t }
    )
    assert.equal((img:get(4, 0)), 13)
    assert.equal((img:get(4, 9)), 242)
  end)

  it('paints with a function of the pixel and its place in the bounding box', function()
    local img = canvas.image(4, 2)
    img:fill_path(
      canvas.path():rect(0, 0, 4, 2),
      function(x, _, u, v) return x * 50, u * 100, v * 100 end
    )
    assert.deep_equal(px(img, 3, 1), { 150, 88, 75, 255 })
  end)

  it('blends coverage with the requested mode', function()
    local img = canvas.image(2, 1, color.rgb(100, 0, 0))
    img:fill_path(canvas.path():rect(0, 0, 2, 1), color.rgb(0, 100, 0), { mode = 'add' })
    assert.deep_equal(px(img, 0, 0), { 100, 100, 0, 255 })
  end)

  it('fills a view relative to its corner, clipped to it', function()
    local img = canvas.image(6, 6)
    img:view(2, 2, 2, 2):fill_path(canvas.path():rect(-1, -1, 10, 10), color.WHITE)
    near(area(img), 4, 1e-9, 'area')
    assert.deep_equal(px(img, 2, 2), { 255, 255, 255, 255 })
  end)

  it('ignores empty and degenerate paths', function()
    local img = canvas.image(4, 4)
    img:fill_path(canvas.path(), color.WHITE)
    img:fill_path(canvas.path():move_to(1, 1):line_to(3, 3), color.WHITE)
    img:fill_path(canvas.path():rect(10, 10, 2, 2), color.WHITE)
    near(area(img), 0, 0, 'area')
  end)
end)

describe('fill_path after a failing paint', function()
  it('starts the next fill from clean coverage', function()
    local img = canvas.image(8, 8)
    local ok = pcall(
      img.fill_path,
      img,
      canvas.path():rect(0, 0, 8, 8),
      function() error 'boom' end
    )
    assert.equal(ok, false)
    local fresh = canvas.image(8, 8)
    fresh:fill_path(canvas.path():rect(2, 2, 2, 2), color.WHITE)
    assert.deep_equal({ fresh:get(5, 5) }, { 0, 0, 0, 0 })
    assert.deep_equal({ fresh:get(2, 2) }, { 255, 255, 255, 255 })
  end)

  it("continues from the closed subpath's start after close", function()
    local lines =
      canvas.path():move_to(0, 0):line_to(10, 0):line_to(10, 10):close():line_to(0, 10):flatten()
    assert.equal(#lines, 2)
    assert.deep_equal({ lines[2][1], lines[2][2], lines[2][3], lines[2][4] }, { 0, 0, 0, 10 })
  end)

  it('clamps an arc to one full turn', function()
    local img = canvas.image(30, 30)
    img:fill_path(canvas.path():arc(15, 15, 10, 0, 4 * math.pi), color.WHITE, { rule = 'evenodd' })
    near(area(img), math.pi * 100, 2, 'area')
  end)

  it('rejects a negative radius', function()
    assert.raises(function() canvas.path():circle(0, 0, -1) end, 'radius')
    assert.raises(function() canvas.path():arc(0, 0, -1, 0, 1) end, 'radius')
    assert.raises(function() canvas.path():rounded_rect(0, 0, 4, 4, -1) end, 'radius')
  end)
end)

describe('fill_path accuracy', function()
  it('covers every row of circles and rounded corners at any integer radius', function()
    -- Stepping along an edge can overshoot its end by a rounding error; that
    -- once let one row's cleanup wipe the next row's coverage, leaving a nearly
    -- empty scanline through some circles, e.g. radius 30 at (50, 50).
    for r = 4, 100 do
      local img = canvas.image(240, 240)
      img:fill_path(canvas.path():circle(110, 110, r), color.WHITE)
      assert.equal(select(4, img:get(110 - r + 2, 110)), 255, ('radius %d, middle row'):format(r))
      -- The flattening bound: chords lose up to 2/3 of 1/32 px times the
      -- circumference. The bug lost about 60 px² at radius 30, against 3.9.
      near(
        area(img),
        math.pi * r * r,
        2 / 3 / 32 * 2 * math.pi * r + 0.05,
        ('radius %d, area'):format(r)
      )
    end
    for r = 2, 30 do
      local img = canvas.image(80, 80)
      img:fill_path(canvas.path():rounded_rect(5, 5, 70, 70, r), color.WHITE)
      near(
        area(img),
        70 * 70 - (4 - math.pi) * r * r,
        2 / 3 / 32 * 2 * math.pi * r + 0.05,
        ('corner radius %d'):format(r)
      )
    end
  end)

  it('survives a paint function that draws while the fill is running', function()
    local other = canvas.image(8, 8)
    local img = canvas.image(30, 30)
    img:fill_path(canvas.path():rect(0, 0, 30, 30), function()
      other:fill_path(canvas.path():circle(4, 4, 3), color.WHITE)
      return 255, 255, 255
    end)
    near(area(img), 900, 1e-9, 'outer fill')
  end)

  it('rejects a direction flag after the angles, naming the rule', function()
    assert.raises(function() canvas.path():arc(0, 0, 5, 0, 1, true) end, 'pass a1 < a0')
  end)

  it("continues SVG data from the path's current point", function()
    local lines = canvas.path():move_to(3, 3):svg('l5 5'):flatten()
    assert.deep_equal(lines[1], { 3, 3, 8, 8, closed = false })
  end)
end)
