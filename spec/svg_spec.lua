--- SVG path data, i.e. the `d` attribute, appended to a path.

local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color

--- The covered area of `d` filled white into a 64 x 64 image.
--- @param d string
--- @param rule? canvas.FillRule
--- @return number
local function area(d, rule)
  local img = canvas.image(64, 64)
  img:fill_path(canvas.path():svg(d), color.WHITE, { rule = rule })
  local sum = 0.0
  for y = 0, 63 do
    for x = 0, 63 do
      sum = sum + select(4, img:get(x, y)) / 255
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

describe('path:svg', function()
  -- A diagonal edge leaves half-covered pixels, stored as 128 of 255, so
  -- triangles carry a few hundredths of a pixel of rounding.
  it('draws absolute and relative lines, with implicit repeats', function()
    near(area 'M0 0 L10 0 L10 10 Z', 50, 0.05, 'absolute')
    near(area 'm0 0 l10 0 0 10 z', 50, 0.05, 'relative, repeated')
    near(area 'M2 2 H8 V8 H2 Z', 36, 1e-9, 'horizontal and vertical')
    near(area 'M2 2 h6 v6 h-6 z', 36, 1e-9, 'relative horizontal and vertical')
  end)

  it('reads compact numbers: no separators, signs, leading dots, exponents', function()
    near(area 'M0,0L1e1,0l0-10z', 0, 1e-9, 'outside the image')
    near(area 'M0,0L1e1,0l0,10z', 50, 0.05, 'exponent and commas')
    near(area 'M.5.5h6v6h-6z', 36, 0.05, 'leading dots, on half pixels')
  end)

  it('draws quadratic and cubic curves', function()
    near(area 'M2 2 Q12 22 22 2 Z', 2 / 3 * 200, 1, 'quadratic')
    near(area 'M2 2 C2 22 22 22 22 2 Z', 240, 1, 'cubic')
  end)

  it('reflects the previous control point for S and T', function()
    local short = canvas.path():svg('M2 20 C2 2 12 2 12 20 S22 38 22 20'):flatten()
    local long = canvas.path():svg('M2 20 C2 2 12 2 12 20 C12 38 22 38 22 20'):flatten()
    assert.deep_equal(short, long)
    local qs = canvas.path():svg('M2 20 Q7 2 12 20 T22 20'):flatten()
    local ql = canvas.path():svg('M2 20 Q7 2 12 20 Q17 38 22 20'):flatten()
    assert.deep_equal(qs, ql)
  end)

  it('draws elliptical arcs, rotated and in either sweep', function()
    near(area 'M10 30 A10 10 0 0 1 30 30 A10 10 0 0 1 10 30 Z', math.pi * 100, 1.5, 'circle')
    -- An ellipse with radii 20 and 10, its major axis turned 30 degrees,
    -- drawn as two half arcs between the ends of that axis.
    local c, s = math.cos(math.rad(30)) * 20, math.sin(math.rad(30)) * 20
    local d = ('M%f %f A20 10 30 0 0 %f %f A20 10 30 0 0 %f %f Z'):format(
      32 - c,
      32 - s,
      32 + c,
      32 + s,
      32 - c,
      32 - s
    )
    near(area(d), math.pi * 200, 2, 'rotated ellipse')
  end)

  it('scales up arc radii too small to reach the endpoint', function()
    -- Radius 1 cannot span 20 units, so it grows to 10: a half circle.
    near(area 'M10 30 A1 1 0 0 1 30 30 Z', math.pi * 50, 1.5, 'half circle')
  end)

  it('rejects an unknown command, naming it', function()
    assert.raises(function() canvas.path():svg 'M0 0 X1 1' end, "unknown command 'X'")
    assert.raises(function() canvas.path():svg 'M0' end, 'expected a number')
  end)
end)
