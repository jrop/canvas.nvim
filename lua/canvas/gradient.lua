--- Linear and radial gradients, as paint values.
---
--- A gradient is defined in the coordinates of the shape it fills, so it moves,
--- turns, and scales with the shape's transform, as in the HTML canvas, Cairo,
--- and Skia. Its colors are precomputed into a 256-entry table, so a pixel
--- costs one projection and one lookup rather than a search through the stops
--- and a mix; a paint function doing the same per pixel measured 8-10 times
--- slower than a solid fill.

local Color = require 'canvas.color'
local ffi = require 'ffi'
local options = require 'canvas.options'

local M = {}

--- One color stop: its position in 0..1 along the gradient, and its color.
--- @alias canvas.GradientStop [number, canvas.Color|string]

--- @class canvas.Gradient
--- @field _kind 'linear'|'radial'
--- @field _lut canvas.Ptr 256 straight RGBA entries, from t = 0 to t = 1.
--- @field _x0 number Linear start, or radial center.
--- @field _y0 number
--- @field _dx number Linear direction, scaled by 1 / length^2 so a dot product gives t.
--- @field _dy number
--- @field _r number Radial radius.
local Gradient = {}
Gradient.__index = Gradient

--- @param v any
--- @return boolean
function M.is(v) return getmetatable(v) == Gradient end

--- Check the stops and bake them into the color table.
---
--- Neighboring stops are mixed with `Color.mix`, which weights each color by
--- its alpha, so a fade toward a transparent stop keeps its color instead of
--- passing through gray. Before the first stop and after the last, the end
--- colors hold.
--- @param stops canvas.GradientStop[]
--- @param where string The public call's name, for errors.
--- @return canvas.Ptr
local function bake(stops, where)
  if type(stops) ~= 'table' or #stops == 0 then
    error(where .. ': the last argument must be a list of at least one { offset, color } stop', 3)
  end
  local offsets, colors = {}, {} --- @type number[], canvas.Color[]
  for i, stop in ipairs(stops) do
    if type(stop) ~= 'table' or stop[2] == nil then
      error(('%s: stop %d must be { offset, color }'):format(where, i), 3)
    end
    local t = stop[1]
    if type(t) ~= 'number' or t < 0 or t > 1 then
      error(('%s: stop %d offset must be a number in 0..1'):format(where, i), 3)
    end
    if i > 1 and t < offsets[i - 1] then error(where .. ': stop offsets must be in order', 3) end
    local r, gr, b, a = Color.try_unpack(stop[2])
    if not r then error(('%s: stop %d color must be %s'):format(where, i, Color.EXPECTED), 3) end
    offsets[i], colors[i] = t, Color.rgb(r, gr, b, a)
  end

  local lut = ffi.new('uint8_t[?]', 256 * 4) --[[@as canvas.Ptr]]
  local k = 1
  for i = 0, 255 do
    local t = i / 255
    while k < #offsets and t > offsets[k + 1] do
      k = k + 1
    end
    -- Before the first stop and after the last, the end colors hold.
    local c = colors[#offsets]
    if t <= offsets[1] then
      c = colors[1]
    elseif k < #offsets then
      local span = offsets[k + 1] - offsets[k]
      c = span > 0 and Color.mix(colors[k], colors[k + 1], (t - offsets[k]) / span) or colors[k + 1]
    end
    local p = lut + i * 4
    p[0], p[1], p[2], p[3] =
      math.floor(c.r + 0.5), math.floor(c.g + 0.5), math.floor(c.b + 0.5), math.floor(c.a + 0.5)
  end
  return lut
end

--- A gradient along the line from `(x0, y0)` to `(x1, y1)`. Points project
--- onto the line, so the colors run in bands across it.
--- @param x0 number
--- @param y0 number
--- @param x1 number
--- @param y1 number
--- @param stops canvas.GradientStop[] `{ offset, color }` pairs, offsets in 0..1 and in order.
--- @return canvas.Gradient
function M.linear(x0, y0, x1, y1, stops)
  options.numbers('gradient.linear', x0, y0, x1, y1)
  local dx, dy = x1 - x0, y1 - y0
  local len2 = dx * dx + dy * dy
  if len2 == 0 then error('gradient.linear: the two points must differ', 2) end
  return setmetatable({
    _kind = 'linear',
    _lut = bake(stops, 'gradient.linear'),
    _x0 = x0,
    _y0 = y0,
    _dx = dx / len2,
    _dy = dy / len2,
    _r = 0,
  }, Gradient)
end

--- A gradient from the center `(cx, cy)` outward to radius `r`, in rings.
--- @param cx number
--- @param cy number
--- @param r number
--- @param stops canvas.GradientStop[] `{ offset, color }` pairs, offsets in 0..1 and in order.
--- @return canvas.Gradient
function M.radial(cx, cy, r, stops)
  options.numbers('gradient.radial', cx, cy, r)
  if r <= 0 then error('gradient.radial: radius must be positive', 2) end
  return setmetatable({
    _kind = 'radial',
    _lut = bake(stops, 'gradient.radial'),
    _x0 = cx,
    _y0 = cy,
    _dx = 0,
    _dy = 0,
    _r = r,
  }, Gradient)
end

--- The color at point `(x, y)` in the gradient's coordinates.
--- @param x number
--- @param y number
--- @return integer r
--- @return integer g
--- @return integer b
--- @return integer a
function Gradient:at(x, y)
  local t
  if self._kind == 'linear' then
    t = (x - self._x0) * self._dx + (y - self._y0) * self._dy
  else
    local dx, dy = x - self._x0, y - self._y0
    t = math.sqrt(dx * dx + dy * dy) / self._r
  end
  if t < 0 then t = 0 end
  if t > 1 then t = 1 end
  local p = self._lut + math.floor(t * 255 + 0.5) * 4
  return p[0], p[1], p[2], p[3]
end

return M
