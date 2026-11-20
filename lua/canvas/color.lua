--- Straight-alpha RGBA colors.
---
--- A color is a plain `{ r, g, b, a }` table with channels in 0..255, so it can
--- be built once and reused across draws. Channels may be fractional, e.g. from
--- `mix` or `hsv`; they are rounded when they land in an image.

local M = {}

--- @class canvas.Color
--- @field r number
--- @field g number
--- @field b number
--- @field a number

--- @param r number
--- @param g number
--- @param b number
--- @param a? number Defaults to 255, i.e. opaque.
--- @return canvas.Color
function M.rgb(r, g, b, a) return { r = r, g = g, b = b, a = a or 255 } end

--- @param s string
--- @return canvas.Color?
local function parse_hex(s)
  local h = s:gsub('^#', '')
  if h:find '%X' or not (#h == 3 or #h == 6 or #h == 8) then return nil end
  if #h == 3 then h = h:gsub('.', '%0%0') end
  -- The pattern check above guarantees every pair parses.
  local function at(i)
    return tonumber(h:sub(i, i + 1), 16) --[[@as integer]]
  end
  return M.rgb(at(1), at(3), at(5), #h == 8 and at(7) or 255)
end

--- Parse `#rgb`, `#rrggbb`, or `#rrggbbaa`; the `#` is optional.
--- @param s string
--- @return canvas.Color
function M.hex(s)
  local c = type(s) == 'string' and parse_hex(s)
  if not c then error(('color.hex: %q is not a hex color'):format(tostring(s)), 2) end
  return c
end

--- Unpack a `0xRRGGBB` integer, the form `nvim_get_hl` reports colors in.
--- @param n integer
--- @param a? number Defaults to 255.
--- @return canvas.Color
function M.int(n, a)
  return M.rgb(math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256, a)
end

--- Convert HSV, each in 0..1, to a color. Hue wraps, so an animation can
--- advance it forever.
--- @param h number
--- @param s number
--- @param v number
--- @param a? number Defaults to 255.
--- @return canvas.Color
function M.hsv(h, s, v, a)
  h = h % 1
  local i = math.floor(h * 6)
  local f = h * 6 - i
  local p, q, t = v * (1 - s), v * (1 - f * s), v * (1 - (1 - f) * s)
  local r, g, b
  if i == 0 then
    r, g, b = v, t, p
  elseif i == 1 then
    r, g, b = q, v, p
  elseif i == 2 then
    r, g, b = p, v, t
  elseif i == 3 then
    r, g, b = p, q, v
  elseif i == 4 then
    r, g, b = t, p, v
  else
    r, g, b = v, p, q
  end
  return M.rgb(r * 255, g * 255, b * 255, a)
end

--- @param v number
--- @return number
local function clamp(v)
  if v <= 0 then return 0 end
  if v >= 255 then return 255 end
  return v
end

--- What every call that takes a color accepts, for its error message.
M.EXPECTED = 'a color, i.e. a table with r, g, b (and optionally a) in 0..255, a hex string, '
  .. 'or the numbers r, g, b[, a]; an array such as { 255, 0, 0 } is not a color'

--- The channels of a color, each clamped to 0..255, or nil when the value is
--- not a color: the one place that decides what a color is. A table, a hex
--- string, and loose numbers are accepted alike everywhere, and an
--- out-of-range channel saturates the same way everywhere. Callers raise
--- their own error, so it names the call the color was passed to.
--- @param r any A color table, a hex string, or the red channel.
--- @param g? any
--- @param b? any
--- @param a? any Defaults to 255.
--- @return number? r
--- @return number g
--- @return number b
--- @return number a
function M.try_unpack(r, g, b, a)
  if type(r) == 'string' then r = parse_hex(r) end
  if type(r) == 'table' then
    r, g, b, a = r.r, r.g, r.b, r.a
  end
  if type(r) ~= 'number' or type(g) ~= 'number' or type(b) ~= 'number' then return nil, 0, 0, 0 end
  if a ~= nil and type(a) ~= 'number' then return nil, 0, 0, 0 end
  return clamp(r), clamp(g), clamp(b), clamp(a or 255)
end

--- The channels of a color, each clamped to 0..255.
--- @param r canvas.Color|string|number A color table, a hex string, or the red channel.
--- @param g? number
--- @param b? number
--- @param a? number Defaults to 255.
--- @return number r
--- @return number g
--- @return number b
--- @return number a
function M.unpack(r, g, b, a)
  local cr, cg, cb, ca = M.try_unpack(r, g, b, a)
  if not cr then error('color.unpack: expected ' .. M.EXPECTED, 2) end
  return cr, cg, cb, ca
end

--- Mix two colors by `t`, clamped to 0..1, weighting each color by its alpha.
---
--- Mixing straight channels would pull a fade toward transparent black: half
--- of white and `TRANSPARENT` would be a half-transparent gray. Weighting by
--- alpha, the way light actually combines, keeps it white.
--- @param c1 canvas.Color|string
--- @param c2 canvas.Color|string
--- @param t number
--- @return canvas.Color
function M.mix(c1, c2, t)
  if type(t) ~= 'number' or t ~= t then error('color.mix: t must be a number', 2) end
  t = math.min(1, math.max(0, t))
  local r1, g1, b1, a1 = M.try_unpack(c1)
  local r2, g2, b2, a2 = M.try_unpack(c2)
  if not r1 or not r2 then
    error(('color.mix: %s must be %s'):format(r1 and 'c2' or 'c1', M.EXPECTED), 2)
  end
  local w1, w2 = a1 * (1 - t), a2 * t
  local a = w1 + w2
  if a <= 0 then return M.rgb(0, 0, 0, 0) end
  return M.rgb((r1 * w1 + r2 * w2) / a, (g1 * w1 + g2 * w2) / a, (b1 * w1 + b2 * w2) / a, a)
end

M.BLACK = M.rgb(0, 0, 0)
M.WHITE = M.rgb(255, 255, 255)
M.TRANSPARENT = M.rgb(0, 0, 0, 0)

return M
