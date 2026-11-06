--- Straight-alpha RGBA color values.
---
--- A color is a plain table so it can be built once and reused in a draw loop:
--- `local ink = Color.rgb(255, 255, 255)` allocates nothing when passed to a
--- primitive. Channels run 0..255, and alpha defaults to 255 so an opaque color
--- needs only three arguments.

local Color = {}

--- @class canvas.Color
--- @field r number
--- @field g number
--- @field b number
--- @field a number

--- Build a color from RGBA channels.
--- @param r number
--- @param g number
--- @param b number
--- @param a? number Alpha; defaults to 255.
--- @return canvas.Color
function Color.rgb(r, g, b, a) return { r = r, g = g, b = b, a = a or 255 } end

--- Convert HSV to a color. Hue, saturation, and value all run 0..1.
---
--- Scenes are written in HSV because animated color is easier to reason about
--- as a hue that rotates than as three channels that drift apart.
--- @param h number
--- @param s number
--- @param v number
--- @param a? number Alpha; defaults to 255.
--- @return canvas.Color
function Color.hsv(h, s, v, a)
  h = h % 1
  local i = math.floor(h * 6)
  local f = h * 6 - i
  local p = v * (1 - s)
  local q = v * (1 - f * s)
  local t = v * (1 - (1 - f) * s)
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
  return Color.rgb(r * 255, g * 255, b * 255, a)
end

--- Mix two colors channel-wise.
---
--- Alpha is mixed with the same factor, so blending a translucent color toward
--- an opaque one changes coverage at the same rate as color.
--- @param c1 canvas.Color
--- @param c2 canvas.Color
--- @param t number 0..1
--- @return canvas.Color
function Color.mix(c1, c2, t)
  local a1, a2 = c1.a or 255, c2.a or 255
  return Color.rgb(
    c1.r + (c2.r - c1.r) * t,
    c1.g + (c2.g - c1.g) * t,
    c1.b + (c2.b - c1.b) * t,
    a1 + (a2 - a1) * t
  )
end

Color.BLACK = Color.rgb(0, 0, 0)
Color.WHITE = Color.rgb(255, 255, 255)
Color.TRANSPARENT = Color.rgb(0, 0, 0, 0)

return Color
