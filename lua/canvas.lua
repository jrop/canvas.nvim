--- @diagnostic disable: assign-type-mismatch
--- @diagnostic disable: call-non-callable
--- @diagnostic disable: duplicate-require
--- @diagnostic disable: need-check-nil
--- @diagnostic disable: param-type-mismatch
--- @diagnostic disable: return-type-mismatch
--- @diagnostic disable: type-not-found
--- @diagnostic disable: undefined-field
--- @diagnostic disable: unused

--[[
Canvas - a pure-Lua RGBA pixel buffer that renders itself as a PNG

Nothing here calls out to a converter, an image library, or a file on disk: the
buffer is a plain Lua table of RGBA numbers, and the encoded bytes are assembled
in Lua (CRC32, Adler32, DEFLATE, PNG chunks) before being written or handed to an
image backend. The `bit` library from LuaJIT is the one runtime dependency.

Every pixel stores four channels in the order red, green, blue, alpha. Each
channel runs 0..255, and alpha is straight coverage: alpha 0 is transparent and
alpha 255 is opaque. When every pixel is opaque the encoder uses the smaller
indexed palette path; a single translucent pixel moves the whole frame to
truecolor RGBA, because palette PNGs cannot carry per-pixel alpha.

Why a palette when possible: a 180x104 truecolor frame costs 13.6ms to encode
and 70KB on the wire, while the same frame as a 256-color palette with ordered
dithering costs 2.0ms and 8.7KB. The palette frame is also the one that looks
intentional on a terminal, so it is the default for opaque output and truecolor
is opt-in.

An example of the intended use:

  local Canvas = require 'canvas'
  local Color = Canvas.Color
  local c = Canvas.new(200, 120, Color.rgb(4, 4, 12))
  c:disc(100, 60, 40, Color.rgb(255, 140, 40))
  c:save('frame.png')

For per-pixel work, reach for `shade`, which hands each pixel its center in 0..1:

  c:shade(function(x, y, u, v)
    local d = math.sqrt((u - 0.5) ^ 2 + (v - 0.5) ^ 2)
    return Color.rgb(255 * d, 40, 255 * (1 - d), 255)
  end)

That is how the demo scenes draw: a shader for the picture, and the shape
helpers (`disc`, `line`, `splat`, ...) for discrete marks on top of it.

Call `c:transparent()` before drawing to zero every pixel's alpha, then supply
the fourth channel where something should be visible. `fade` reduces alpha,
which fades the whole buffer out; `dim` reduces the color channels while
leaving coverage alone.
--]]

local bit = require 'bit'
local band, bor, rshift, lshift, bxor = bit.band, bit.bor, bit.rshift, bit.lshift, bit.bxor

--- The color and math modules, exposed as `Canvas.Color` and `Canvas.Math`:
--- scenes receive a canvas instance and never load modules themselves, so this
--- is how they build colors and reach Vec3, Matrix3, and Camera.
local Color = require 'canvas.color'
local Font = require 'canvas.font'
local Math = require 'canvas.math'

local Canvas = {}
Canvas.__index = Canvas
Canvas.Color = Color
Canvas.Font = Font
Canvas.Math = Math

--------------------------------------------------------------------------------
-- Scalar helpers
--------------------------------------------------------------------------------

--- Linear interpolation between two numbers.
--- @param a number
--- @param b number
--- @param t number 0..1
--- @return number
function Canvas.lerp(a, b, t) return a + (b - a) * t end

--- Clamp a number into a range.
--- @param v number
--- @param lo number
--- @param hi number
--- @return number
local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end
Canvas.clamp = clamp

--- Smoothstep, for soft edges that do not band like a hard threshold.
--- @param edge0 number
--- @param edge1 number
--- @param x number
--- @return number
function Canvas.smoothstep(edge0, edge1, x)
  local t = clamp((x - edge0) / (edge1 - edge0), 0, 1)
  return t * t * (3 - 2 * t)
end

--------------------------------------------------------------------------------
-- Value noise
--------------------------------------------------------------------------------
-- A hash-based value noise, included because almost every scene wants some:
-- aurora curtains, star twinkle, turbulence. It is deterministic, so a scene
-- can be replayed frame-for-frame by replaying time.

--- Hash a 2D integer lattice point to a pseudo-random 0..1 value.
--- @param x integer
--- @param y integer
--- @param seed? integer
--- @return number
local function hash2(x, y, seed)
  local h = bxor(lshift(x, 16), y)
  h = bxor(h, lshift(h, 13))
  h = bxor(h, rshift(h, 7))
  h = bxor(h, (seed or 0) * 0x9E3779B1)
  h = bxor(h, lshift(h, 17))
  return band(h, 0x7FFFFFFF) / 0x7FFFFFFF
end
Canvas.hash2 = hash2

--- Smooth 2D value noise in roughly 0..1.
--- @param x number
--- @param y number
--- @param seed? integer
--- @return number
function Canvas.noise(x, y, seed)
  local xi, yi = math.floor(x), math.floor(y)
  local xf, yf = x - xi, y - yi
  local u = xf * xf * (3 - 2 * xf)
  local v = yf * yf * (3 - 2 * yf)
  local a = hash2(xi, yi, seed)
  local b = hash2(xi + 1, yi, seed)
  local c = hash2(xi, yi + 1, seed)
  local d = hash2(xi + 1, yi + 1, seed)
  return (a + (b - a) * u) + ((c + (d - c) * u) - (a + (b - a) * u)) * v
end

--- Fractal noise: octaves of value noise at halving amplitude.
--- @param x number
--- @param y number
--- @param octaves? integer
--- @param seed? integer
--- @return number
function Canvas.fbm(x, y, octaves, seed)
  local total, amp, norm = 0, 1, 0
  for i = 1, octaves or 4 do
    total = total + Canvas.noise(x, y, (seed or 0) + i * 17) * amp
    norm = norm + amp
    amp = amp * 0.5
    x, y = x * 2.03, y * 2.01
  end
  return total / norm
end

--------------------------------------------------------------------------------
-- Canvas
--------------------------------------------------------------------------------

--- Create a pixel buffer.
--- @param w integer Width in pixels.
--- @param h integer Height in pixels.
--- @param color? canvas.Color Initial fill; defaults to opaque black.
--- @return canvas.Canvas
function Canvas.new(w, h, color)
  assert(w > 0 and h > 0, 'Canvas.new: width and height must be positive')

  -- Prefilled rather than nil-holed: every read in a per-pixel loop would
  -- otherwise pay for a nil check, and `dv or 0` on a number channel is a
  -- branch on every channel of every pixel.
  local data = {}
  local n = w * h * 4
  color = color or Color.BLACK
  local r, g, b, a = color.r, color.g, color.b, color.a or 255
  for i = 1, n, 4 do
    data[i], data[i + 1], data[i + 2], data[i + 3] = r, g, b, a
  end
  return setmetatable({
    w = w,
    h = h,
    data = data,
    -- Every canvas carries a camera sized to itself, so a 3D scene can project
    -- without inventing its own viewport and lens. Scene code does
    -- `c.camera:reset():translate(...)` and gets the buffer's own dimensions.
    camera = Math.Camera.new(w, h),
  }, Canvas)
end

--- @class canvas.Canvas
--- @field w integer Width in pixels.
--- @field h integer Height in pixels.
--- @field data number[] Flat RGBA, 1-based: pixel (x, y) starts at (y * w + x) * 4 + 1.
--- @field camera canvas.Camera Camera sized to this canvas, for 3D scenes.
local C = Canvas

--- Set every pixel's alpha to zero, so the buffer starts fully transparent.
---
--- Call before drawing: it does not touch the color channels, so a buffer that
--- already holds light keeps that light and simply stops covering the pixels
--- around it.
--- @return canvas.Canvas self
function C:transparent()
  local data = self.data
  for i = 4, #data, 4 do
    data[i] = 0
  end
  return self
end

--- Resize the buffer, discarding its contents.
---
--- A resized buffer is a fresh surface, so every pixel starts transparent black.
--- @param w integer
--- @param h integer
--- @return canvas.Canvas self
function C:resize(w, h)
  if self.w == w and self.h == h then return self end
  local data = {}
  local n = w * h * 4
  for i = 1, n, 4 do
    data[i], data[i + 1], data[i + 2], data[i + 3] = 0, 0, 0, 0
  end
  self.w, self.h, self.data = w, h, data
  -- The camera's lens and viewport are tied to the buffer size, so it has to
  -- follow. The pose is left as the scene set it; only the frame changed.
  self.camera:resize(w, h)
  return self
end

--- Fill the whole buffer with one color.
--- @param color canvas.Color
--- @return canvas.Canvas self
function C:clear(color)
  color = color or Color.BLACK
  local r, g, b, a = color.r, color.g, color.b, color.a or 255
  local data = self.data
  for i = 1, #data, 4 do
    data[i], data[i + 1], data[i + 2], data[i + 3] = r, g, b, a
  end
  return self
end

--- Reduce opacity by scaling every pixel's alpha.
---
--- Use this to fade a whole buffer out, including the coverage of any light it
--- holds. `dim` is the other half: it reduces color channels without changing
--- which pixels are covered.
--- @param factor number 0..1
--- @return canvas.Canvas self
function C:fade(factor)
  local data = self.data
  for i = 4, #data, 4 do
    data[i] = data[i] * factor
  end
  return self
end

--- Reduce brightness by scaling every color channel, leaving alpha alone.
--- @param factor number 0..1
--- @return canvas.Canvas self
function C:dim(factor)
  local data = self.data
  for i = 1, #data, 4 do
    data[i], data[i + 1], data[i + 2] = data[i] * factor, data[i + 1] * factor, data[i + 2] * factor
  end
  return self
end

--- Write one pixel, clipped to the buffer.
--- @param x integer
--- @param y integer
--- @param color canvas.Color
--- @return canvas.Canvas self
function C:set(x, y, color)
  if x < 0 or y < 0 or x >= self.w or y >= self.h then return self end
  local i = (y * self.w + x) * 4 + 1
  local data = self.data
  data[i], data[i + 1], data[i + 2], data[i + 3] = color.r, color.g, color.b, color.a or 255
  return self
end

--- Read one pixel as a color.
--- @param x integer
--- @param y integer
--- @return canvas.Color
function C:get(x, y)
  if x < 0 or y < 0 or x >= self.w or y >= self.h then return Color.TRANSPARENT end
  local i = (y * self.w + x) * 4 + 1
  local data = self.data
  return Color.rgb(data[i], data[i + 1], data[i + 2], data[i + 3])
end

--- Composite a color over one pixel with source-over alpha.
--- @param x integer
--- @param y integer
--- @param color canvas.Color
--- @return canvas.Canvas self
function C:blend(x, y, color)
  local a = color.a or 255
  if a <= 0 or x < 0 or y < 0 or x >= self.w or y >= self.h then return self end
  local i = (y * self.w + x) * 4 + 1
  local data = self.data
  local sa = clamp(a, 0, 255) / 255
  local da = data[i + 3] / 255
  local inv = da * (1 - sa)
  local oa = sa + inv
  if oa <= 0 then
    data[i], data[i + 1], data[i + 2], data[i + 3] = 0, 0, 0, 0
  else
    data[i] = clamp((color.r * sa + data[i] * inv) / oa, 0, 255)
    data[i + 1] = clamp((color.g * sa + data[i + 1] * inv) / oa, 0, 255)
    data[i + 2] = clamp((color.b * sa + data[i + 2] * inv) / oa, 0, 255)
    data[i + 3] = clamp(oa * 255, 0, 255)
  end
  return self
end

--- Add light and coverage to one pixel.
---
--- Unlike `blend`, which paints a color over the existing pixel, this combines
--- emitted light: the stored color becomes the intensity-weighted average of the
--- old and new colors, and alpha records total coverage. A single dim splat
--- therefore stays bright but translucent, and overlapping splats accumulate
--- linearly instead of overwriting each other.
--- @param x integer
--- @param y integer
--- @param color canvas.Color
--- @return canvas.Canvas self
function C:add(x, y, color)
  local a = color.a or 255
  if a <= 0 or x < 0 or y < 0 or x >= self.w or y >= self.h then return self end
  local i = (y * self.w + x) * 4 + 1
  local data = self.data
  local sa = clamp(a, 0, 255) / 255
  local da = data[i + 3] / 255
  local oa = math.min(1, sa + da)
  if oa <= 0 then
    data[i], data[i + 1], data[i + 2], data[i + 3] = 0, 0, 0, 0
  else
    data[i] = clamp((data[i] * da + color.r * sa) / oa, 0, 255)
    data[i + 1] = clamp((data[i + 1] * da + color.g * sa) / oa, 0, 255)
    data[i + 2] = clamp((data[i + 2] * da + color.b * sa) / oa, 0, 255)
    data[i + 3] = oa * 255
  end
  return self
end

--- Draw a horizontal line of pixels, clipped per end.
--- @param x0 integer
--- @param x1 integer
--- @param y integer
--- @param color canvas.Color
--- @return canvas.Canvas self
function C:hline(x0, x1, y, color)
  if y < 0 or y >= self.h then return self end
  local r, g, b, a = color.r, color.g, color.b, color.a or 255
  if x0 > x1 then
    x0, x1 = x1, x0
  end
  x0, x1 = math.max(0, x0), math.min(self.w - 1, x1)
  local data = self.data
  local row = y * self.w * 4 + 1
  for i = row + x0 * 4, row + x1 * 4, 4 do
    data[i], data[i + 1], data[i + 2], data[i + 3] = r, g, b, a
  end
  return self
end

--- Draw a vertical line of pixels, clipped per end.
--- @param x integer
--- @param y0 integer
--- @param y1 integer
--- @param color canvas.Color
--- @return canvas.Canvas self
function C:vline(x, y0, y1, color)
  if x < 0 or x >= self.w then return self end
  local r, g, b, a = color.r, color.g, color.b, color.a or 255
  if y0 > y1 then
    y0, y1 = y1, y0
  end
  local data = self.data
  local step = self.w * 4
  for y = math.max(0, y0), math.min(self.h - 1, y1) do
    local i = y * step + x * 4 + 1
    data[i], data[i + 1], data[i + 2], data[i + 3] = r, g, b, a
  end
  return self
end

--- Draw a line with Bresenham, so it stays connected at any slope.
---
--- Endpoints are rounded to the nearest pixel. Bresenham advances in unit steps
--- and stops only when the cursor lands exactly on the endpoint, so a fractional
--- endpoint is stepped over and the walk never terminates; accepting floats here
--- is what keeps projected coordinates (`Camera:project` returns them) safe to
--- hand straight to a line. Rounding, rather than truncating, keeps a line
--- symmetric about its true position instead of pulling it up and to the left.
--- @param x0 number
--- @param y0 number
--- @param x1 number
--- @param y1 number
--- @param color canvas.Color
--- @return canvas.Canvas self
function C:line(x0, y0, x1, y1, color)
  x0, y0 = math.floor(x0 + 0.5), math.floor(y0 + 0.5)
  x1, y1 = math.floor(x1 + 0.5), math.floor(y1 + 0.5)
  -- A line shorter than a pixel collapses to one dot. Handling it here also
  -- keeps the walk below from ever starting on its own terminus.
  if x0 == x1 and y0 == y1 then return self:set(x0, y0, color) end

  local dx, dy = math.abs(x1 - x0), -math.abs(y1 - y0)
  local sx = x0 < x1 and 1 or -1
  local sy = y0 < y1 and 1 or -1
  local err = dx + dy
  while true do
    self:set(x0, y0, color)
    if x0 == x1 and y0 == y1 then break end
    local e2 = err * 2
    if e2 >= dy then
      err = err + dy
      x0 = x0 + sx
    end
    if e2 <= dx then
      err = err + dx
      y0 = y0 + sy
    end
  end
  return self
end

--- Draw a rectangle outline.
--- @param x integer
--- @param y integer
--- @param w integer
--- @param h integer
--- @param color canvas.Color
--- @return canvas.Canvas self
function C:rect(x, y, w, h, color)
  self:hline(x, x + w - 1, y, color)
  self:hline(x, x + w - 1, y + h - 1, color)
  self:vline(x, y, y + h - 1, color)
  self:vline(x + w - 1, y, y + h - 1, color)
  return self
end

--- Fill a rectangle.
--- @param x integer
--- @param y integer
--- @param w integer
--- @param h integer
--- @param color canvas.Color
--- @return canvas.Canvas self
function C:fill_rect(x, y, w, h, color)
  local y1 = math.min(self.h - 1, y + h - 1)
  for yy = math.max(0, y), y1 do
    self:hline(x, x + w - 1, yy, color)
  end
  return self
end

--- Fill a convex polygon, with a per-pixel shade callback.
---
--- Scans by row: for each scanline, intersect every edge and fill between the
--- leftmost and rightmost crossing. That is enough for the convex slabs this is
--- used for (the Neovim mark), and it is O(rows x edges) rather than O(pixels x
--- edges) because the edges are walked once per row.
---
--- The shade callback receives the pixel and its position within the polygon's
--- bounding box, which is what lets a face be flat while another is lit.
--- @param points number[][] Vertices as { x, y } in canvas pixels.
--- @param shade fun(x: integer, y: integer, u: number, v: number): canvas.Color
--- @return canvas.Canvas self
function C:fill_polygon(points, shade)
  local n = #points
  if n < 3 then return self end

  local min_y, max_y = math.huge, -math.huge
  local min_x, max_x = math.huge, -math.huge
  for _, p in ipairs(points) do
    if p[2] < min_y then min_y = p[2] end
    if p[2] > max_y then max_y = p[2] end
    if p[1] < min_x then min_x = p[1] end
    if p[1] > max_x then max_x = p[1] end
  end

  local y0 = math.max(0, math.floor(min_y))
  local y1 = math.min(self.h - 1, math.ceil(max_y))
  local span_w = math.max(1e-6, max_x - min_x)
  local span_h = math.max(1e-6, max_y - min_y)

  for y = y0, y1 do
    local scan = y + 0.5
    local left, right = math.huge, -math.huge
    for i = 1, n do
      local a, b = points[i], points[i % n + 1]
      local ay, by = a[2], b[2]
      -- Half-open test: an edge counts when the scanline crosses it, and the
      -- half-open form avoids counting a vertex twice (which produces "phantom"
      -- spans on rows through a corner).
      if (ay <= scan and by > scan) or (by <= scan and ay > scan) then
        local t = (scan - ay) / (by - ay)
        local x = a[1] + (b[1] - a[1]) * t
        if x < left then left = x end
        if x > right then right = x end
      end
    end
    if left <= right then
      local xa = math.max(0, math.floor(left))
      local xb = math.min(self.w - 1, math.ceil(right) - 1)
      local v = (y - min_y) / span_h
      for x = xa, xb do
        -- Test the pixel center, so the polygon's edge is not smeared by a
        -- half-covered pixel at each end.
        if x + 0.5 >= left and x + 0.5 <= right then
          local u = (x - min_x) / span_w
          self:set(x, y, shade(x, y, u, v))
        end
      end
    end
  end
  return self
end

--- Fill a disc using horizontal spans, one square root per row instead of one
--- test per pixel.
--- @param cx number
--- @param cy number
--- @param radius number
--- @param color canvas.Color
--- @return canvas.Canvas self
function C:disc(cx, cy, radius, color)
  return self:disc_span(cx, cy, radius, function() return color end)
end

--- Fill a disc whose color is chosen per pixel by `shade(x, y, nx, ny)`.
---
--- The shading callback is how a scene gets a gradient or a ripple inside a
--- shape without the library knowing what the scene wants: `nx, ny` is the
--- pixel's offset from the center, normalized to the radius.
--- @param cx number
--- @param cy number
--- @param radius number
--- @param shade fun(x: integer, y: integer, nx: number, ny: number): canvas.Color
--- @return canvas.Canvas self
function C:disc_span(cx, cy, radius, shade)
  local y0 = math.max(0, math.floor(cy - radius))
  local y1 = math.min(self.h - 1, math.ceil(cy + radius))
  local r2 = radius * radius
  for y = y0, y1 do
    local dy = y + 0.5 - cy
    local inside = r2 - dy * dy
    if inside > 0 then
      local half = math.sqrt(inside)
      local xa = math.max(0, math.floor(cx - half))
      local xb = math.min(self.w - 1, math.ceil(cx + half))
      for x = xa, xb do
        local dx = x + 0.5 - cx
        if dx * dx + dy * dy <= r2 then self:set(x, y, shade(x, y, dx / radius, dy / radius)) end
      end
    end
  end
  return self
end

--- Add a soft radial glow, falling off to nothing at `radius`.
---
--- Used for particles and light sources: the falloff is quadratic rather than
--- linear so a bright core stays small and the halo stays subtle. The color
--- stays at full intensity and alpha carries the falloff, which keeps a dim
--- halo translucent instead of turning it into an opaque dark dot.
--- @param cx number
--- @param cy number
--- @param radius number
--- @param color canvas.Color
--- @param strength? number Defaults to 1.
--- @return canvas.Canvas self
function C:splat(cx, cy, radius, color, strength)
  strength = strength or 1
  local y0 = math.max(0, math.floor(cy - radius))
  local y1 = math.min(self.h - 1, math.ceil(cy + radius))
  local x0 = math.max(0, math.floor(cx - radius))
  local x1 = math.min(self.w - 1, math.ceil(cx + radius))
  local inv = 1 / (radius * radius)
  local lit = { r = color.r, g = color.g, b = color.b, a = 0 }
  for y = y0, y1 do
    local dy = y + 0.5 - cy
    for x = x0, x1 do
      local dx = x + 0.5 - cx
      local d2 = (dx * dx + dy * dy) * inv
      if d2 < 1 then
        local f = (1 - d2) * (1 - d2) * strength
        lit.a = (color.a or 255) * f
        self:add(x, y, lit)
      end
    end
  end
  return self
end

--- Fill using a per-pixel shader, the general form the specialised helpers
--- above are built from.
---
--- `u` and `v` are the pixel center in 0..1, which is the natural coordinate
--- space for procedural scenes. This is the entry point the demos use for their
--- per-pixel work; the shape helpers above are for discrete drawing.
--- @param shader fun(x: integer, y: integer, u: number, v: number): canvas.Color
--- @return canvas.Canvas self
function C:shade(shader)
  local data, w, h = self.data, self.w, self.h
  local i = 1
  for y = 0, h - 1 do
    local v = (y + 0.5) / h
    for x = 0, w - 1 do
      local color = shader(x, y, (x + 0.5) / w, v)
      data[i], data[i + 1], data[i + 2], data[i + 3] = color.r, color.g, color.b, color.a or 255
      i = i + 4
    end
  end
  return self
end

--- Sample with bilinear filtering, returning straight RGBA numbers.
---
--- The color channels are weighted by each corner's alpha before averaging, so a
--- transparent edge does not drag its neighbor's color toward black.
--- @param self canvas.Canvas
--- @param u number 0..1 horizontal position
--- @param v number 0..1 vertical position
--- @return number r
--- @return number g
--- @return number b
--- @return number a
local function sample_rgba(self, u, v)
  local w, h, data = self.w, self.h, self.data
  local fx, fy = u * w - 0.5, v * h - 0.5
  local x0, y0 = math.floor(fx), math.floor(fy)
  local tx, ty = fx - x0, fy - y0
  local x1 = math.min(x0 + 1, w - 1)
  local y1 = math.min(y0 + 1, h - 1)
  x0 = clamp(x0, 0, w - 1)
  y0 = clamp(y0, 0, h - 1)
  local i00 = (y0 * w + x0) * 4 + 1
  local i10 = (y0 * w + x1) * 4 + 1
  local i01 = (y1 * w + x0) * 4 + 1
  local i11 = (y1 * w + x1) * 4 + 1
  local w00 = (1 - tx) * (1 - ty)
  local w10 = tx * (1 - ty)
  local w01 = (1 - tx) * ty
  local w11 = tx * ty
  local a00, a10, a01, a11 = data[i00 + 3], data[i10 + 3], data[i01 + 3], data[i11 + 3]
  local a = a00 * w00 + a10 * w10 + a01 * w01 + a11 * w11
  if a <= 0 then return 0, 0, 0, 0 end
  return (
    data[i00] * a00 * w00
    + data[i10] * a10 * w10
    + data[i01] * a01 * w01
    + data[i11] * a11 * w11
  ) / a,
    (
      data[i00 + 1] * a00 * w00
      + data[i10 + 1] * a10 * w10
      + data[i01 + 1] * a01 * w01
      + data[i11 + 1] * a11 * w11
    ) / a,
    (
      data[i00 + 2] * a00 * w00
      + data[i10 + 2] * a10 * w10
      + data[i01 + 2] * a01 * w01
      + data[i11 + 2] * a11 * w11
    ) / a,
    a
end

--- Sample with bilinear filtering, for upscaling a low-resolution simulation.
--- @param u number 0..1 horizontal position
--- @param v number 0..1 vertical position
--- @return canvas.Color
function C:sample(u, v)
  local r, g, b, a = sample_rgba(self, u, v)
  return Color.rgb(r, g, b, a)
end

--- Draw `src` into this buffer, scaled to fill it, compositing with source-over.
--- @param src canvas.Canvas
--- @return canvas.Canvas self
function C:blit_scaled(src)
  local w, h = self.w, self.h
  local color = { r = 0, g = 0, b = 0, a = 0 }
  for y = 0, h - 1 do
    local v = (y + 0.5) / h
    for x = 0, w - 1 do
      color.r, color.g, color.b, color.a = sample_rgba(src, (x + 0.5) / w, v)
      self:blend(x, y, color)
    end
  end
  return self
end

--------------------------------------------------------------------------------
-- TEXT
--------------------------------------------------------------------------------

--- Options shared by `text` and `measure_text`.
--- @class canvas.TextOpts
--- @field font? canvas.Font
--- @field scale? integer Integer upscale factor; defaults to 1.
--- @field spacing? integer Extra pixels between glyphs; defaults to 0.
--- @field line_height? integer Pixels between line origins; defaults to the scaled glyph height.

--- Resolve the defaults shared by `text` and `measure_text`.
--- @param opts? canvas.TextOpts
--- @return canvas.Font font
--- @return integer scale
--- @return integer spacing
--- @return integer line_height
local function text_layout(opts)
  opts = opts or {}
  local font = opts.font or Font
  local scale = opts.scale or 1
  return font, scale, opts.spacing or 0, opts.line_height or font.height * scale
end

--- Draw a string with a bitmap font.
---
--- The position is the top-left corner of the first glyph cell. Constructing
--- the same options for `measure_text` and `text` is what keeps a caller's
--- layout and its drawing in step.
--- @param x integer
--- @param y integer
--- @param text string
--- @param color canvas.Color
--- @param opts? canvas.TextOpts
--- @return canvas.Canvas self
function C:text(x, y, text, color, opts)
  local font, scale, spacing, line_height = text_layout(opts)

  local origin_x = x
  local cx, cy = x, y
  for i = 1, #text do
    local byte = text:byte(i)
    if byte == 10 then
      cx, cy = origin_x, cy + line_height
    else
      local glyph = font.glyphs[byte] or font.glyphs[63]
      if glyph then
        for row = 1, font.height do
          local bits = glyph[row] or 0
          for col = 0, font.width - 1 do
            if band(bits, lshift(1, col)) ~= 0 then
              for dy = 0, scale - 1 do
                for dx = 0, scale - 1 do
                  self:blend(cx + col * scale + dx, cy + (row - 1) * scale + dy, color)
                end
              end
            end
          end
        end
        cx = cx + font.advance * scale + spacing
      end
    end
  end
  return self
end

--- Measure a string using a bitmap font.
--- @param text string
--- @param opts? canvas.TextOpts
--- @return integer width
--- @return integer height
function C:measure_text(text, opts)
  local font, scale, spacing, line_height = text_layout(opts)

  local lines = 1
  local line_len = 0
  local max_len = 0
  for i = 1, #text do
    local byte = text:byte(i)
    if byte == 10 then
      if line_len > max_len then max_len = line_len end
      lines = lines + 1
      line_len = 0
    else
      line_len = line_len + 1
    end
  end
  if line_len > max_len then max_len = line_len end

  local width = max_len * font.advance * scale + math.max(0, max_len - 1) * spacing
  local height = (lines - 1) * line_height + font.height * scale
  return width, height
end

--------------------------------------------------------------------------------
-- PNG ENCODING
--------------------------------------------------------------------------------
-- The pieces below are the smallest correct implementation of the PNG spec that
-- still compresses: a fixed-Huffman DEFLATE with greedy LZ77 matching, which is
-- what turns a 50KB palette frame into single-digit kilobytes.

--- One byte as a string, cached: string.char per pixel would dominate encode.
--- @type string[]
local BYTE_CHAR = {}
for i = 0, 255 do
  BYTE_CHAR[i] = string.char(i)
end

--- The 256-entry palette: a 6x6x6 color cube followed by a 40-step gray ramp.
---
--- The gray ramp exists because a 6-step cube cannot express a dark gradient:
--- eight levels of gray would band badly in the starfield and ink scenes,
--- while 40 steps read as smooth. Grays are also most of a dark scene's pixels,
--- so the ramp is chosen whenever a pixel is nearly neutral.
local LEVELS = 6
local CUBE = LEVELS * LEVELS * LEVELS
local GRAYS = 40

--- @type string
local PALETTE = (function()
  local parts = {}
  for r = 0, LEVELS - 1 do
    for g = 0, LEVELS - 1 do
      for b = 0, LEVELS - 1 do
        parts[#parts + 1] = string.char(
          math.floor(r * 255 / (LEVELS - 1) + 0.5),
          math.floor(g * 255 / (LEVELS - 1) + 0.5),
          math.floor(b * 255 / (LEVELS - 1) + 0.5)
        )
      end
    end
  end
  for i = 0, GRAYS - 1 do
    local v = math.floor(i * 255 / (GRAYS - 1) + 0.5)
    parts[#parts + 1] = string.char(v, v, v)
  end
  return table.concat(parts)
end)()

--- 8x8 Bayer matrix, the ordered-dither threshold per pixel position.
--- @type integer[][]
local BAYER = {
  { 0, 32, 8, 40, 2, 34, 10, 42 },
  { 48, 16, 56, 24, 50, 18, 58, 26 },
  { 12, 44, 4, 36, 14, 46, 6, 38 },
  { 60, 28, 52, 20, 62, 30, 54, 22 },
  { 3, 35, 11, 43, 1, 33, 9, 41 },
  { 51, 19, 59, 27, 49, 17, 57, 25 },
  { 15, 47, 7, 39, 13, 45, 5, 37 },
  { 63, 31, 55, 23, 61, 29, 53, 21 },
}

--- Dither amplitudes, in color units. Ordered dithering trades spatial
--- noise for apparent color depth, so the amplitude has to be one palette step:
--- the cube's step is 51, the gray ramp's is 255/39. Using the cube's amplitude
--- on the ramp would shred a smooth gradient into static.
local CUBE_STEP = 255 / (LEVELS - 1) / 64
local GRAY_STEP = 255 / (GRAYS - 1) / 64

--- Walk the buffer row by row, building filter-0 PNG scanlines.
---
--- Every encoder shares this skeleton: one `\0` filter byte per row, then one
--- emitted string per pixel. Sharing it means a change to the row framing -- the
--- filter byte, the newlines, the concatenation -- cannot land in one encoder and
--- miss the others.
---
--- Filter type 0 (None) per row: the palette indices already repeat well enough
--- for LZ77, and choosing a filter per row would cost more time than it saves in
--- bytes at these sizes.
---
--- `emit` is called per pixel with the row's dither thresholds (the Bayer row for
--- palette encoding, unused otherwise) and returns the encoded pixel bytes.
--- @param self canvas.Canvas
--- @param emit fun(x: integer, y: integer, row: integer[]): string
--- @return string
local function scanlines(self, emit)
  local w, h = self.w, self.h
  local rows = {}
  for y = 0, h - 1 do
    local row = BAYER[y % 8 + 1]
    local chars = {}
    for x = 0, w - 1 do
      chars[x + 1] = emit(x, y, row)
    end
    rows[y + 1] = '\0' .. table.concat(chars)
  end
  return table.concat(rows)
end

--- Quantize the buffer to indexed palette bytes, one filter-0 scanline at a
--- time. Returns the raw (pre-compression) PNG image data.
--- @param self canvas.Canvas
--- @param dither boolean
--- @return string
local function quantize(self, dither)
  local data = self.data
  local i = 1
  return scanlines(self, function(x, y, row)
    local r, g, b = data[i], data[i + 1], data[i + 2]
    local idx
    -- Near-neutral pixels take the gray ramp; the two branches dither at their
    -- own step size, so this test has to happen before the offset.
    local hi = r > g and r or g
    if b > hi then hi = b end
    local lo = r < g and r or g
    if b < lo then lo = b end
    if hi - lo < 10 then
      local v = (r * 0.299 + g * 0.587 + b * 0.114)
      if dither then v = v + (row[x % 8 + 1] - 31.5) * GRAY_STEP * 2 end
      idx = CUBE + clamp(math.floor(v * (GRAYS - 1) / 255 + 0.5), 0, GRAYS - 1)
    else
      local d = 0
      if dither then d = (row[x % 8 + 1] - 31.5) * CUBE_STEP * 2 end
      local ri = clamp(math.floor((r + d) * (LEVELS - 1) / 255 + 0.5), 0, LEVELS - 1)
      local gi = clamp(math.floor((g + d) * (LEVELS - 1) / 255 + 0.5), 0, LEVELS - 1)
      local bi = clamp(math.floor((b + d) * (LEVELS - 1) / 255 + 0.5), 0, LEVELS - 1)
      idx = ri * LEVELS * LEVELS + gi * LEVELS + bi
    end
    i = i + 4
    return BYTE_CHAR[idx]
  end)
end

--- Quantize to 8-bit RGB scanlines, for the opaque truecolor path.
--- @param self canvas.Canvas
--- @return string
local function scanlines_rgb(self)
  local data = self.data
  local i = 1
  return scanlines(self, function()
    local r = math.floor(clamp(data[i], 0, 255))
    local g = math.floor(clamp(data[i + 1], 0, 255))
    local b = math.floor(clamp(data[i + 2], 0, 255))
    i = i + 4
    return BYTE_CHAR[r] .. BYTE_CHAR[g] .. BYTE_CHAR[b]
  end)
end

--- Encode the buffer as straight RGBA scanlines.
--- @param self canvas.Canvas
--- @return string
local function scanlines_rgba(self)
  local data = self.data
  local i = 1
  return scanlines(self, function()
    local r = math.floor(clamp(data[i], 0, 255))
    local g = math.floor(clamp(data[i + 1], 0, 255))
    local b = math.floor(clamp(data[i + 2], 0, 255))
    local a = math.floor(clamp(data[i + 3], 0, 255))
    i = i + 4
    return BYTE_CHAR[r] .. BYTE_CHAR[g] .. BYTE_CHAR[b] .. BYTE_CHAR[a]
  end)
end

--------------------------------------------------------------------------------
-- DEFLATE
--------------------------------------------------------------------------------
-- RFC 1951. Fixed Huffman only: it needs no code-length tables, which keeps the
-- encoder small, and the palette data is repetitive enough that most of the win
-- comes from LZ77 matches rather than from optimal entropy coding.

local LEN_BASE = {
  3,
  4,
  5,
  6,
  7,
  8,
  9,
  10,
  11,
  13,
  15,
  17,
  19,
  23,
  27,
  31,
  35,
  43,
  51,
  59,
  67,
  83,
  99,
  115,
  131,
  163,
  195,
  227,
  258,
}
local LEN_EXTRA =
  { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 }
local DIST_BASE = {
  1,
  2,
  3,
  4,
  5,
  7,
  9,
  13,
  17,
  25,
  33,
  49,
  65,
  97,
  129,
  193,
  257,
  385,
  513,
  769,
  1025,
  1537,
  2049,
  3073,
  4097,
  6145,
  8193,
  12289,
  16385,
  24577,
}
local DIST_EXTRA = {
  0,
  0,
  0,
  0,
  1,
  1,
  2,
  2,
  3,
  3,
  4,
  4,
  5,
  5,
  6,
  6,
  7,
  7,
  8,
  8,
  9,
  9,
  10,
  10,
  11,
  11,
  12,
  12,
  13,
  13,
}

--- length -> (symbol, extra-bit count), built once.
local LEN_CODE, LEN_XBITS = {}, {}
for i = 1, #LEN_BASE do
  local base, extra = LEN_BASE[i], LEN_EXTRA[i]
  local count = (i == #LEN_BASE) and 1 or lshift(1, extra)
  for k = 0, count - 1 do
    local l = base + k
    if l >= 3 and l <= 258 and LEN_CODE[l] == nil then
      LEN_CODE[l], LEN_XBITS[l] = 256 + i, extra
    end
  end
end
LEN_CODE[258], LEN_XBITS[258] = 285, 0

--- distance -> (symbol, extra-bit count), built once.
local DIST_CODE, DIST_XBITS = {}, {}
for i = 1, #DIST_BASE do
  local base, extra = DIST_BASE[i], DIST_EXTRA[i]
  for k = 0, lshift(1, extra) - 1 do
    DIST_CODE[base + k], DIST_XBITS[base + k] = i - 1, extra
  end
end

--- Write bits least-significant first, the order DEFLATE packs them in.
--- @param bw table
--- @param value integer
--- @param n integer
local function bw_bits(bw, value, n)
  bw.acc = bor(bw.acc, lshift(value, bw.nbits))
  bw.nbits = bw.nbits + n
  while bw.nbits >= 8 do
    bw.out[#bw.out + 1] = BYTE_CHAR[band(bw.acc, 0xFF)]
    bw.acc = rshift(bw.acc, 8)
    bw.nbits = bw.nbits - 8
  end
end

--- Reverse `n` bits, because Huffman codes are stored most-significant first
--- while DEFLATE packs them least-significant first.
--- @param v integer
--- @param n integer
--- @return integer
local function bit_reverse(v, n)
  local r = 0
  for i = 0, n - 1 do
    r = bor(lshift(r, 1), band(rshift(v, i), 1))
  end
  return r
end

--- @param bw table
--- @param code integer
--- @param n integer
local function bw_huff(bw, code, n) bw_bits(bw, bit_reverse(code, n), n) end

--- Write one literal/length symbol in the fixed Huffman code.
--- @param bw table
--- @param sym integer
local function bw_literal(bw, sym)
  if sym <= 143 then
    bw_huff(bw, 0x30 + sym, 8)
  elseif sym <= 255 then
    bw_huff(bw, 0x190 + sym - 144, 9)
  elseif sym <= 279 then
    bw_huff(bw, sym - 256, 7)
  else
    bw_huff(bw, 0xC0 + sym - 280, 8)
  end
end

local WINDOW = 32768
local MIN_MATCH, MAX_MATCH = 3, 258
local HASH_MASK = 32767
--- How many earlier positions to try per match. Higher finds longer matches
--- (smaller output) and costs time linearly; 128 keeps a 20KB frame near 2ms.
local MAX_CHAIN = 128

--- Compress `data` as a single fixed-Huffman block.
---
--- Operates on the string directly rather than a byte table: LuaJIT refuses a
--- `string.byte(1, -1)` over a few thousand bytes ("string slice too long"), so
--- a table copy is not merely wasteful, it does not work at these sizes.
--- @param data string
--- @return table bw
local function deflate(data)
  local bw = { out = {}, acc = 0, nbits = 0 }
  bw_bits(bw, 1, 1) -- BFINAL
  bw_bits(bw, 1, 2) -- BTYPE 01 = fixed Huffman

  local n = #data
  local head, prev = {}, {}

  --- @param i integer
  --- @return integer?
  local function hash(i)
    local a, b, c = data:byte(i, i + 2)
    if c == nil then return nil end
    return band(bxor(lshift(a, 10), bxor(lshift(b, 5), c)), HASH_MASK) + 1
  end

  local i = 1
  while i <= n do
    local best_len, best_dist = 0, 0
    local h = hash(i)
    if h and i + MIN_MATCH - 1 <= n then
      local cand, chain = head[h], 0
      while cand and chain < MAX_CHAIN do
        if i - cand > WINDOW then break end
        -- Test the byte that would extend the current best match before
        -- walking the whole run: most candidates die here.
        if data:byte(cand + best_len) == data:byte(i + best_len) then
          local l = 0
          local limit = math.min(MAX_MATCH, n - i + 1)
          while l < limit and data:byte(cand + l) == data:byte(i + l) do
            l = l + 1
          end
          if l > best_len then
            best_len, best_dist = l, i - cand
            if l >= limit then break end
          end
        end
        cand = prev[cand]
        chain = chain + 1
      end
    end

    if best_len >= MIN_MATCH then
      bw_literal(bw, LEN_CODE[best_len])
      local xb = LEN_XBITS[best_len]
      if xb > 0 then bw_bits(bw, best_len - LEN_BASE[LEN_CODE[best_len] - 256], xb) end
      bw_huff(bw, DIST_CODE[best_dist], 5)
      local dx = DIST_XBITS[best_dist]
      if dx > 0 then bw_bits(bw, best_dist - DIST_BASE[DIST_CODE[best_dist] + 1], dx) end

      -- Register every position the match covers, or later matches cannot
      -- start inside it and the compression degrades to near-nothing.
      for k = 0, best_len - 1 do
        local j = i + k
        local hj = hash(j)
        if hj then
          prev[j], head[hj] = head[hj], j
        end
      end
      i = i + best_len
    else
      bw_literal(bw, data:byte(i))
      if h then
        prev[i], head[h] = head[h], i
      end
      i = i + 1
    end
  end

  bw_literal(bw, 256) -- end of block
  return bw
end

--- Flush the bit accumulator into the output buffer.
--- @param bw table
--- @return string
local function bw_finish(bw)
  if bw.nbits > 0 then bw.out[#bw.out + 1] = BYTE_CHAR[band(bw.acc, 0xFF)] end
  return table.concat(bw.out)
end

--- CRC32 table, for PNG chunk checksums.
local CRC_TABLE = {}
for n = 0, 255 do
  local c = n
  for _ = 1, 8 do
    if band(c, 1) == 1 then
      c = bxor(0xEDB88320, rshift(c, 1))
    else
      c = rshift(c, 1)
    end
  end
  CRC_TABLE[n] = c
end

--- @param s string
--- @return integer
local function crc32(s)
  local c = 0xFFFFFFFF
  for i = 1, #s do
    c = bxor(CRC_TABLE[band(bxor(c, s:byte(i)), 0xFF)], rshift(c, 8))
  end
  return bxor(c, 0xFFFFFFFF)
end

--- @param s string
--- @return integer
local function adler32(s)
  local a, b = 1, 0
  for i = 1, #s do
    a = a + s:byte(i)
    if a >= 65521 then a = a - 65521 end
    b = b + a
    b = b % 65521
  end
  return bor(lshift(b, 16), a)
end

--- @param v integer
--- @return string
local function u32(v)
  return BYTE_CHAR[band(rshift(v, 24), 0xFF)]
    .. BYTE_CHAR[band(rshift(v, 16), 0xFF)]
    .. BYTE_CHAR[band(rshift(v, 8), 0xFF)]
    .. BYTE_CHAR[band(v, 0xFF)]
end

--- Build one PNG chunk: length, type, data, CRC of type+data.
--- @param ty string
--- @param data string
--- @return string
local function chunk(ty, data)
  local body = ty .. data
  return u32(#data) .. body .. u32(crc32(body))
end

local PNG_MAGIC = '\137PNG\r\n\26\n'

--- Encode the buffer as a PNG.
---
--- Defaults to an 8-bit palette image with ordered dithering when every pixel is
--- opaque, which is roughly seven times cheaper to produce and eight times smaller
--- on the wire than truecolor at demo resolutions. Pass `{ dither = false }` to
--- skip dithering: it more than halves the byte count, which matters for animation
--- where every frame is re-encoded, transmitted, and decoded; at ~12fps the banding
--- is not perceptible. Pass `{ truecolor = true }` for 24-bit output.
---
--- A translucent pixel forces truecolor RGBA regardless of `dither` or
--- `truecolor`, because a palette image cannot carry per-pixel alpha.
--- @param opts? { truecolor?: boolean, dither?: boolean }
--- @return string png
function C:png(opts)
  opts = opts or {}
  local dither = opts.dither ~= false
  local w, h = self.w, self.h

  local opaque = true
  local data = self.data
  for i = 4, #data, 4 do
    if data[i] ~= 255 then
      opaque = false
      break
    end
  end

  if not opaque then
    local raw = scanlines_rgba(self)
    local z = '\120\1' .. bw_finish(deflate(raw)) .. u32(adler32(raw))
    local ihdr = u32(w) .. u32(h) .. string.char(8, 6, 0, 0, 0)
    return PNG_MAGIC .. chunk('IHDR', ihdr) .. chunk('IDAT', z) .. chunk('IEND', '')
  end

  if opts.truecolor then
    local raw = scanlines_rgb(self)
    local z = '\120\1' .. bw_finish(deflate(raw)) .. u32(adler32(raw))
    local ihdr = u32(w) .. u32(h) .. string.char(8, 2, 0, 0, 0)
    return PNG_MAGIC .. chunk('IHDR', ihdr) .. chunk('IDAT', z) .. chunk('IEND', '')
  end

  local raw = quantize(self, dither)
  local z = '\120\1' .. bw_finish(deflate(raw)) .. u32(adler32(raw))
  local ihdr = u32(w) .. u32(h) .. string.char(8, 3, 0, 0, 0)
  return PNG_MAGIC
    .. chunk('IHDR', ihdr)
    .. chunk('PLTE', PALETTE)
    .. chunk('IDAT', z)
    .. chunk('IEND', '')
end

--- Write the buffer to a file as PNG. Returns the path written.
--- @param path string
--- @param opts? { truecolor?: boolean, dither?: boolean }
--- @return string path
function C:save(path, opts)
  local f = assert(io.open(path, 'wb'))
  f:write(self:png(opts))
  f:close()
  return path
end

return Canvas
