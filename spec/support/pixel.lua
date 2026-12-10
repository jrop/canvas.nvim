--- One pixel at a time, for the specs. canvas itself only hands out pixels in
--- bulk, through `img:edit` and `img:bytes`, because one call per pixel
--- would dominate drawing; the specs check single pixels, so this reads and
--- writes one through `edit`, which is direct access with no copy.

local Color = require 'canvas.color'

local M = {}

--- The pixel at `x, y` as straight `r, g, b, a`, flooring the coordinates.
--- Outside the image it is transparent black.
--- @param img canvas.Image
--- @param x number
--- @param y number
--- @return integer r
--- @return integer g
--- @return integer b
--- @return integer a
function M.get(img, x, y)
  x, y = math.floor(x), math.floor(y)
  if x < 0 or y < 0 or x >= img.w or y >= img.h then return 0, 0, 0, 0 end
  local r, g, b, a = 0, 0, 0, 0
  img:edit(function(data, _, _, stride)
    local p = data + y * stride + x * 4
    r, g, b, a = p[0], p[1], p[2], p[3]
  end)
  return r, g, b, a
end

--- A reader of `img`'s pixels as they are now: `get(x, y)` returns straight
--- `r, g, b, a`, transparent outside the image. It reads the image once, so
--- a loop over every pixel costs one copy, not one `edit` per pixel, which
--- under the coverage hook made a single area check take over a minute.
--- @param img canvas.Image
--- @return fun(x: integer, y: integer): integer, integer, integer, integer
function M.reader(img)
  local bytes, w, h = img:bytes(), img.w, img.h
  return function(x, y)
    if x < 0 or y < 0 or x >= w or y >= h then return 0, 0, 0, 0 end
    return bytes:byte((y * w + x) * 4 + 1, (y * w + x) * 4 + 4)
  end
end

--- Set every pixel to `fn(x, y)`, which returns `r, g, b[, a]` as bytes, with
--- alpha 255 when omitted: the way to build an image of many colors, e.g. to
--- give the PNG encoder something to choose a format for.
--- @param img canvas.Image
--- @param fn fun(x: integer, y: integer): integer, integer, integer, integer?
--- @return canvas.Image img
function M.fill(img, fn)
  img:edit(function(data, w, h, stride)
    for y = 0, h - 1 do
      for x = 0, w - 1 do
        local r, g, b, a = fn(x, y)
        local p = data + y * stride + x * 4
        p[0], p[1], p[2], p[3] = r, g, b, a or 255
      end
    end
  end)
  return img
end

--- Overwrite the pixel at `x, y` with a color, clamped and rounded to bytes.
--- @param img canvas.Image
--- @param x integer
--- @param y integer
--- @param color canvas.Color
--- @return canvas.Image img
function M.set(img, x, y, color)
  local r, g, b, a = Color.try_unpack(color)
  assert(r, 'pixel.set: expected a color')
  img:edit(function(data, _, _, stride)
    local p = data + y * stride + x * 4
    p[0], p[1], p[2], p[3] =
      math.floor(r + 0.5), math.floor(g + 0.5), math.floor(b + 0.5), math.floor(a + 0.5)
  end)
  return img
end

return M
