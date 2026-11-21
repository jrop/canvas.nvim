--- An RGBA image of straight-alpha bytes, as a handle onto a backend's
--- surface, and the drawing calls that write it: `fill`, `fill_path`,
--- `stroke_path`, `text`, and `draw`, plus `edit` and `from_bytes` for direct
--- access. Every call checks its arguments here, then hands the backend a
--- command that describes the work (see `canvas.command`). The backend
--- decides where the pixels live and how the work reaches them.
---
--- An image is a rectangle of a surface. A view is another rectangle of the
--- same surface, which is what makes a view free: drawing into it lands in
--- its parent's pixels, clipped to its rectangle and offset to its corner.

local Color = require 'canvas.color'
local Path = require 'canvas.path'
local backend = require 'canvas.backend'
local drawing = require 'canvas.drawing'
local font = require 'canvas.font'
local gradient = require 'canvas.gradient'
local options = require 'canvas.options'

local M = {}

--------------------------------------------------------------------------------
-- Paints
--------------------------------------------------------------------------------

--- What fills a shape: a color (a table or a hex string) or a gradient from
--- `canvas.gradient`. An image is drawn with `draw`.
--- @alias canvas.Paint canvas.Color | string | canvas.Gradient

--- A color, in any form `Color.try_unpack` accepts, as four rounded bytes, or
--- nil when it is not a color.
--- @return integer? r
--- @return integer g
--- @return integer b
--- @return integer a
local function channels(r, g, b, a)
  r, g, b, a = Color.try_unpack(r, g, b, a)
  if not r then return nil, 0, 0, 0 end
  return math.floor(r + 0.5), math.floor(g + 0.5), math.floor(b + 0.5), math.floor(a + 0.5)
end

--- A paint resolved for one drawing call, as a backend receives it: a color,
--- a gradient, or a source image.
--- @alias canvas.Painter canvas.ColorPaint|canvas.GradientPaint|canvas.ImagePaint

--- Fixed channels, as bytes.
--- @class canvas.ColorPaint
--- @field kind 'color'
--- @field r integer
--- @field g integer
--- @field b integer
--- @field a integer

--- A gradient, sampled at each pixel's center mapped back into the shape's own
--- coordinates.
--- @class canvas.GradientPaint
--- @field kind 'gradient'
--- @field gradient canvas.Gradient
--- @field inverse? canvas.Transform Maps an image pixel back to the shape's own coordinates.

--- A source image stretched over the rectangle at `x0, y0`, with `step_x,
--- step_y` source pixels per unit, which is how `draw` reuses the fill
--- pipeline.
--- @class canvas.ImagePaint
--- @field kind 'image'
--- @field src canvas.Image
--- @field nearest boolean Sample the nearest source pixel rather than blend four.
--- @field x0 number
--- @field y0 number
--- @field step_x number
--- @field step_y number
--- @field inverse? canvas.Transform Maps an image pixel back to the shape's own coordinates.

--- Raise unless `paint` is one of the forms a drawing call accepts. Checked at
--- the call's entry, so the error points at the caller, not at the first
--- pixel painted.
--- @param where string
--- @param paint any
local function check_paint(where, paint)
  local kind = type(paint)
  if gradient.is(paint) or Color.try_unpack(paint) then return end
  local got = kind == 'table' and 'a table without r, g, b'
    or kind == 'string' and ('%q'):format(paint)
    or kind
  error(
    ('%s: paint must be a color table { r, g, b[, a] }, a hex string, or a gradient; got %s'):format(
      where,
      got
    ),
    3
  )
end

--- Resolve a checked paint for one drawing call under its transform `t`. A
--- color is normalized to bytes once here, rather than per pixel.
--- @param paint canvas.Paint
--- @param t? canvas.Transform
--- @return canvas.ColorPaint|canvas.GradientPaint
local function painter(paint, t)
  if gradient.is(paint) then
    return {
      kind = 'gradient',
      gradient = paint --[[@as canvas.Gradient]],
      inverse = t and t:inverse(),
    }
  end
  local r, g, b, a = channels(paint)
  return {
    kind = 'color',
    r = r --[[@as integer]],
    g = g,
    b = b,
    a = a,
  }
end

--------------------------------------------------------------------------------
-- Image
--------------------------------------------------------------------------------

--- @class canvas.Image: canvas.Target
--- @field w integer Width in pixels.
--- @field h integer Height in pixels.
local Image = {}
Image.__index = Image

--- @param v any
--- @return boolean
function M.is(v) return getmetatable(v) == Image end

--- Create an image. It starts transparent unless `paint` is given.
--- @param w integer
--- @param h integer
--- @param paint? canvas.Paint
--- @return canvas.Image
function M.new(w, h, paint)
  options.size('canvas.image', w, h)
  if paint ~= nil then check_paint('canvas.image', paint) end
  local img =
    setmetatable({ w = w, h = h, _surface = backend.surface(w, h, 'rgba8'), _x = 0, _y = 0 }, Image)
  if paint ~= nil then backend.draw { kind = 'paint', target = img, paint = painter(paint) } end
  return img
end

--- Create an image from straight RGBA bytes, row-major with no padding, which
--- is the layout `img:bytes()` returns. It is the way in for pixels decoded
--- elsewhere, so the length must match the size exactly: a short or long
--- string means the caller's width, height, or pixel format is wrong, and
--- guessing would draw a skewed image instead of reporting it.
--- @param w integer
--- @param h integer
--- @param bytes string
--- @return canvas.Image
function M.from_bytes(w, h, bytes)
  options.size('canvas.image.from_bytes', w, h)
  if type(bytes) ~= 'string' then
    error('canvas.image.from_bytes: expected a string of RGBA bytes', 2)
  end
  if #bytes ~= w * h * 4 then
    error(
      ('canvas.image.from_bytes: %dx%d RGBA needs %d bytes, got %d'):format(w, h, w * h * 4, #bytes),
      2
    )
  end
  local img = M.new(w, h)
  backend.write(img, bytes)
  return img
end

--- Read and change the pixels in place: `fn(data, w, h, stride)` gets a
--- `uint8_t` pointer to the top-left pixel's red byte, with each pixel four
--- straight-alpha bytes and `stride` bytes from one row to the next.
---
--- This is the way to touch pixels one at a time. It hands over the whole
--- image in one call, rather than one call per pixel, because pixels may live
--- on a GPU, where each call is a round trip. The pointer is valid only during
--- `fn`.
--- @param fn fun(data: canvas.Ptr, w: integer, h: integer, stride: integer)
--- @return canvas.Image self
function Image:edit(fn)
  if type(fn) ~= 'function' then error('image:edit: expected a function', 2) end
  if self.w > 0 and self.h > 0 then backend.edit(self, fn) end
  return self
end

--- Overwrite every pixel with a paint. A gradient is laid out across the
--- image's own pixel coordinates.
--- @param paint canvas.Paint
--- @return canvas.Image self
function Image:fill(paint)
  check_paint('image:fill', paint)
  if self.w > 0 and self.h > 0 then
    backend.draw { kind = 'paint', target = self, paint = painter(paint) }
  end
  return self
end

--- A sub-image sharing this image's pixels. A view may extend past the
--- image's right and bottom edges, which clip it, or lie wholly beyond them,
--- which leaves it empty.
--- @param x number
--- @param y number
--- @param w number
--- @param h number
--- @return canvas.Image
function Image:view(x, y, w, h)
  options.numbers('image:view', x, y, w, h)
  x, y, w, h = math.floor(x), math.floor(y), math.floor(w), math.floor(h)
  -- Clipping at the left or top would move the view's corner, and with it
  -- every coordinate drawn into the view, so it raises instead.
  if x < 0 or y < 0 then
    error(('image:view: the corner (%d, %d) lies left of or above the image'):format(x, y), 2)
  end
  local x1, y1 = math.min(self.w, x + w), math.min(self.h, y + h)
  return setmetatable({
    w = math.max(0, x1 - x),
    h = math.max(0, y1 - y),
    _surface = self._surface,
    _x = self._x + x,
    _y = self._y + y,
  }, Image)
end

--- An independent copy of this image or view, with its own pixels.
--- @return canvas.Image
function Image:clone()
  local out = M.new(math.max(1, self.w), math.max(1, self.h))
  out.w, out.h = self.w, self.h
  if self.w > 0 and self.h > 0 then backend.write(out, self:bytes()) end
  return out
end

--- The pixels as straight RGBA bytes, row-major, with no padding between rows.
--- @return string
function Image:bytes()
  if self.w == 0 or self.h == 0 then return '' end
  return backend.read(self)
end

--------------------------------------------------------------------------------
-- Drawing
--------------------------------------------------------------------------------

-- Each drawing call checks its arguments and options once, at its entry, so
-- every error points at the caller; the functions below the entries trust
-- them.

--- @param where string
--- @param img canvas.Image
--- @param clip? canvas.Mask
local function check_clip(where, img, clip)
  if clip and (clip.w ~= img.w or clip.h ~= img.h) then
    error(
      ('%s: clip mask is %dx%d but the image is %dx%d'):format(where, clip.w, clip.h, img.w, img.h),
      3
    )
  end
end

--- @param where string
--- @param path any
local function check_path(where, path)
  if not Path.is(path) then
    error(('%s: path must be a path from canvas.path()'):format(where), 3)
  end
end

--- Hand a command to the backend: the one place the drawing calls reach
--- pixels. A command describes the work; the backend decides how to do it.
--- @param img canvas.Image
--- @param cmd canvas.Command
local function draw(img, cmd)
  if img.w == 0 or img.h == 0 then return end
  cmd.target = img
  backend.draw(cmd)
end

--- A command of `kind` painted by `paint`, with the fields it takes from its
--- checked options: the transform, the blend, and the clip. Checked options
--- carry their defaults, so these are set; `draw` sets the target.
--- @param kind 'fill'|'stroke'|'text'|'image'
--- @param opts canvas.DrawingOpts Checked.
--- @param paint canvas.Painter
--- @return canvas.DrawCommand
local function command(kind, opts, paint)
  --- @type canvas.DrawCommand
  return {
    kind = kind,
    target = nil --[[@as canvas.Target]],
    transform = opts.transform,
    paint = paint,
    mode = opts.mode --[[@as canvas.BlendMode]],
    opacity = opts.opacity --[[@as number]],
    clip = opts.clip,
  }
end

--- What `fill_path` accepts.
--- @type canvas.OptionSpec
local FILL_OPTIONS = options.extend(drawing, { rule = Path.RULE_OPTION })

--- @class canvas.FillOpts: canvas.DrawingOpts
--- @field rule? canvas.FillRule Defaults to `'nonzero'`.

--- Fill a path with antialiased coverage. Every subpath counts as closed.
--- @param path canvas.Path
--- @param paint canvas.Paint
--- @param opts? canvas.FillOpts
--- @return canvas.Image self
function Image:fill_path(path, paint, opts)
  check_path('image:fill_path', path)
  check_paint('image:fill_path', paint)
  local o = options.check(opts, FILL_OPTIONS, 'image:fill_path') --[[@as canvas.FillOpts]]
  check_clip('image:fill_path', self, o.clip)
  local cmd = command('fill', o, painter(paint, o.transform)) --[[@as canvas.FillCommand]]
  cmd.path, cmd.rule = path, o.rule --[[@as canvas.FillRule]]
  draw(self, cmd)
  return self
end

--- What `stroke_path` accepts. Its tolerance has no default here, because the
--- default depends on the transform.
--- @type canvas.OptionSpec
local STROKE_OPTIONS =
  options.extend(drawing, Path.STROKE_OPTIONS, { tolerance = options.number { above = 0 } })

--- @class canvas.StrokePathOpts: canvas.StrokeOpts, canvas.DrawingOpts

--- Stroke a path with antialiased coverage, i.e. fill its stroke outline.
---
--- The path is stroked in its own coordinates and the outline transformed
--- afterwards, as in Skia and the HTML canvas: a non-uniform scale stretches
--- the line width along with the shape. The outline is flattened finely
--- enough for the size it will be drawn at, so a scaled-up stroke stays smooth.
--- @param path canvas.Path
--- @param paint canvas.Paint
--- @param opts? canvas.StrokePathOpts
--- @return canvas.Image self
function Image:stroke_path(path, paint, opts)
  check_path('image:stroke_path', path)
  check_paint('image:stroke_path', paint)
  local o = options.check(opts, STROKE_OPTIONS, 'image:stroke_path') --[[@as canvas.StrokePathOpts]]
  check_clip('image:stroke_path', self, o.clip)
  local t = o.transform
  o.tolerance = o.tolerance or Path.TOLERANCE / (t and t:_max_scale() or 1)
  local cmd = command('stroke', o, painter(paint, t)) --[[@as canvas.StrokeCommand]]
  cmd.path, cmd.stroke = path, o
  draw(self, cmd)
  return self
end

--- Draw text with a bitmap font, i.e. fill the font's path for it. Without
--- alignment options, `x, y` is the top-left corner of the first line.
--- @param str string UTF-8.
--- @param x number
--- @param y number
--- @param paint canvas.Paint
--- @param opts? canvas.TextOpts
--- @return canvas.Image self
function Image:text(str, x, y, paint, opts)
  if type(str) ~= 'string' then
    error(('image:text: str must be a string, got %s'):format(type(str)), 2)
  end
  options.numbers('image:text', x, y)
  check_paint('image:text', paint)
  local o = options.check(opts, font.TEXT_OPTIONS, 'image:text') --[[@as canvas.TextOpts]]
  check_clip('image:text', self, o.clip)
  local cmd = command('text', o, painter(paint, o.transform)) --[[@as canvas.TextCommand]]
  cmd.font, cmd.str, cmd.x, cmd.y, cmd.layout =
    o.font, --[[@as canvas.Font]]
    str,
    x,
    y,
    o
  draw(self, cmd)
  return self
end

--- What `draw` accepts.
--- @type canvas.OptionSpec
local DRAW_OPTIONS = options.extend(drawing, {
  w = options.number { above = 0 },
  h = options.number { above = 0 },
  filter = options.enum({ 'bilinear', 'nearest' }, 'bilinear'),
})

--- @class canvas.DrawOpts: canvas.DrawingOpts
--- @field w? number Width of the placed rectangle; defaults to the source width.
--- @field h? number Height of the placed rectangle; defaults to the source height.
--- @field filter? 'bilinear'|'nearest' Defaults to `'bilinear'`.

--- Composite `src` stretched over the rectangle `x, y, w, h`, mapped through
--- an optional transform.
---
--- The placed rectangle is filled like any path, with a paint that samples the
--- source at the point mapping onto each pixel's center, so its edges get the
--- same antialiased coverage. At an integer offset with no scaling or
--- transform, coverage is exactly 1 and every sample lands on a source pixel
--- center, so the copy is exact under either filter.
--- @param src canvas.Image
--- @param x number
--- @param y number
--- @param opts? canvas.DrawOpts
--- @return canvas.Image self
function Image:draw(src, x, y, opts)
  if not M.is(src) then error('image:draw: src must be an image', 2) end
  options.numbers('image:draw', x, y)
  local o = options.check(opts, DRAW_OPTIONS, 'image:draw') --[[@as canvas.DrawOpts]]
  check_clip('image:draw', self, o.clip)
  if src.w == 0 or src.h == 0 then return self end
  local dw, dh = o.w or src.w, o.h or src.h
  -- Drawing an image onto itself would read pixels it has already written.
  if src._surface == self._surface then src = src:clone() end
  -- The placed rectangle is filled like any path, with a paint that samples
  -- the source at the point mapping onto each pixel's center.
  local t = o.transform
  --- @type canvas.ImagePaint
  local paint = {
    kind = 'image',
    src = src,
    nearest = o.filter == 'nearest',
    x0 = x,
    y0 = y,
    step_x = src.w / dw,
    step_y = src.h / dh,
    inverse = t and t:inverse(),
  }
  local cmd = command('image', o, paint) --[[@as canvas.ImageCommand]]
  cmd.x, cmd.y, cmd.w, cmd.h = x, y, dw, dh
  draw(self, cmd)
  return self
end

return M
