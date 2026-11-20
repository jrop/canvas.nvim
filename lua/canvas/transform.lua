--- 2D affine transforms: translation, rotation, scale, and skew.
---
--- A transform is the matrix
---
---   | a c e |
---   | b d f |
---   | 0 0 1 |
---
--- and maps a point (x, y) to (a x + c y + e, b x + d y + f). Each chained step
--- post-multiplies, as in an HTML canvas context, so
--- `transform():translate(10, 0):rotate(r)` rotates a point first and then
--- translates it. That order reads as "place the frame, then draw in it".

local options = require 'canvas.options'

local M = {}

--- @class canvas.Transform
--- @field a number
--- @field b number
--- @field c number
--- @field d number
--- @field e number
--- @field f number
local Transform = {}
Transform.__index = Transform

--- A transform from its six matrix entries `a, b, c, d, e, f`, or the
--- identity when none are given.
--- @param ... number
--- @return canvas.Transform
function M.new(...)
  local n = select('#', ...)
  if n == 0 then return setmetatable({ a = 1, b = 0, c = 0, d = 1, e = 0, f = 0 }, Transform) end
  if n ~= 6 then error('canvas.transform: expected no arguments or six numbers', 2) end
  options.numbers('canvas.transform', ...)
  local a, b, c, d, e, f = ...
  return setmetatable({ a = a, b = b, c = c, d = d, e = e, f = f }, Transform)
end

--- @param v any
--- @return boolean
function M.is(v) return getmetatable(v) == Transform end

--------------------------------------------------------------------------------
-- Chained steps: each changes the transform and returns it
--------------------------------------------------------------------------------

--- Post-multiply by another matrix, given by its six entries.
--- @return canvas.Transform self
function Transform:_then(a, b, c, d, e, f)
  local sa, sb, sc, sd, se, sf = self.a, self.b, self.c, self.d, self.e, self.f
  self.a, self.b = sa * a + sc * b, sb * a + sd * b
  self.c, self.d = sa * c + sc * d, sb * c + sd * d
  self.e, self.f = sa * e + sc * f + se, sb * e + sd * f + sf
  return self
end

--- @param x number
--- @param y number
--- @return canvas.Transform self
function Transform:translate(x, y)
  options.numbers('transform:translate', x, y)
  return self:_then(1, 0, 0, 1, x, y)
end

--- Scale per axis. With one argument, scale uniformly.
--- @param sx number
--- @param sy? number
--- @return canvas.Transform self
function Transform:scale(sx, sy)
  options.numbers('transform:scale', sx, sy or sx)
  return self:_then(sx, 0, 0, sy or sx, 0, 0)
end

--- Rotate by `angle` radians. Canvas y grows downward, so a positive angle
--- turns clockwise on screen.
--- @param angle number
--- @return canvas.Transform self
function Transform:rotate(angle)
  options.numbers('transform:rotate', angle)
  local cs, sn = math.cos(angle), math.sin(angle)
  return self:_then(cs, sn, -sn, cs, 0, 0)
end

--- Skew by `ax` radians along x and `ay` radians along y: a point moves
--- tan(ax) * y sideways and tan(ay) * x vertically.
--- @param ax number
--- @param ay? number Defaults to 0.
--- @return canvas.Transform self
function Transform:skew(ax, ay)
  options.numbers('transform:skew', ax, ay or 0)
  return self:_then(1, math.tan(ay or 0), math.tan(ax), 1, 0, 0)
end

--- Post-multiply by another transform, so `other` applies to points first.
--- @param other canvas.Transform
--- @return canvas.Transform self
function Transform:multiply(other)
  if not M.is(other) then error('transform:multiply: expected a transform', 2) end
  return self:_then(other.a, other.b, other.c, other.d, other.e, other.f)
end

--------------------------------------------------------------------------------
-- New transforms, leaving this one unchanged
--------------------------------------------------------------------------------

--- An independent copy, for building on a shared transform without changing it.
--- @return canvas.Transform
function Transform:clone() return M.new(self.a, self.b, self.c, self.d, self.e, self.f) end

--- Whether the transform keeps the plane two-dimensional, i.e. can be undone.
--- @return boolean
function Transform:_invertible() return self.a * self.d - self.b * self.c ~= 0 end

--- A new transform that undoes this one, which is how a drawing call maps an
--- image pixel back to the coordinates it was drawn in. Unlike the chained
--- steps it leaves `self` unchanged, as DOMMatrix's `inverse` does.
--- @return canvas.Transform
function Transform:inverse()
  local a, b, c, d, e, f = self.a, self.b, self.c, self.d, self.e, self.f
  local det = a * d - b * c
  if det == 0 then error('transform:inverse: not invertible, since it collapses the plane', 2) end
  return M.new(d / det, -b / det, -c / det, a / det, (c * f - d * e) / det, (b * e - a * f) / det)
end

--------------------------------------------------------------------------------
-- Queries
--------------------------------------------------------------------------------

--- @param x number
--- @param y number
--- @return number x
--- @return number y
function Transform:apply(x, y)
  return self.a * x + self.c * y + self.e, self.b * x + self.d * y + self.f
end

--- The largest factor by which the transform stretches any direction, i.e.
--- its largest singular value, from the sum of the squared 2x2 entries and
--- the determinant. A stroke flattened before this transform must be
--- flattened that much more finely.
--- @return number
function Transform:_max_scale()
  local sum = self.a * self.a + self.b * self.b + self.c * self.c + self.d * self.d
  local det = self.a * self.d - self.b * self.c
  return math.sqrt((sum + math.sqrt(math.max(0, sum * sum - 4 * det * det))) / 2)
end

--- What a drawing call's `transform` option accepts.
--- @type canvas.Validator
M.OPTION = options.instance(
  function(v) return M.is(v) and v:_invertible() end,
  'an invertible transform from canvas.transform()'
)

return M
