--- An RGBA image stored as straight-alpha bytes, and the drawing calls that
--- write its pixels: `fill`, `set`, `draw`, `fill_path`, `stroke_path`, and
--- `text`, plus `from_bytes`, which copies a caller's bytes into a new image.
--- Every path-based drawing call reaches pixels through one function,
--- `cover`, which composites `canvas.raster`'s coverage; only `png.decode`,
--- filling a new image's buffer, writes pixels outside this module.
---
--- Pixels live in an FFI `uint8_t` array rather than a Lua table, because a
--- table stores each channel as an 8-byte double: a 720p table buffer costs
--- 32MB where the bytes cost 3.7MB, and the PNG encoder can hand rows of bytes
--- straight to DEFLATE instead of converting every channel to a string.
---
--- Every image addresses its pixels through a base pointer and a stride, i.e.,
--- the number of bytes from one row to the next. That is what makes a view
--- free: a view is the same memory with a different base, width, and height,
--- so drawing into it is clipped to its rectangle and offset to its corner.

local Color = require 'canvas.color'
local Path = require 'canvas.path'
local drawing = require 'canvas.drawing'
local ffi = require 'ffi'
local font = require 'canvas.font'
local gradient = require 'canvas.gradient'
local options = require 'canvas.options'
local raster = require 'canvas.raster'

local M = {}

--- A pointer into an FFI array of integers (bytes, or the raster's spans), as
--- the type checker should see it: indexable like a C array and movable by
--- pointer arithmetic. Neovim's `ffi` stubs model `cdata` as opaque, which
--- would flag every pixel access.
--- @class canvas.Ptr
--- @field [integer] integer
--- @operator add(integer): canvas.Ptr

--- The same for an FFI array of doubles.
--- @class canvas.Cells
--- @field [integer] number
--- @operator add(integer): canvas.Cells

--------------------------------------------------------------------------------
-- Paint and blending
--------------------------------------------------------------------------------

--- What fills a shape: a color (a table or a hex string), a gradient from
--- `canvas.gradient`, or a function of the pixel `x, y` and its position `u, v`
--- in 0..1 across the shape's bounding box, returning a color or four channel
--- numbers.
--- @alias canvas.Paint canvas.Color | string | canvas.Gradient | fun(x: integer, y: integer, u: number, v: number): (canvas.Color | string | number), number?, number?, number?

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

--- Composite one straight-alpha color into the pixel at `p`, scaled by
--- coverage `cov` in 0..1.
---
--- The math runs on premultiplied values, i.e. color times alpha, because every
--- mode is a plain sum there:
---
--- 1. `over` keeps what the source leaves uncovered: P = Ps + Pd * (1 - As).
--- 2. `add` sums light and coverage and saturates: P = min(1, Ps + Pd).
--- 3. `replace` mixes toward the source by coverage, so an antialiased edge
---    still fades into its neighbor instead of punching a hard hole.
---
--- Straight storage is recovered by dividing by the result's alpha. Each mode's
--- premultiplied color never exceeds its alpha, so the quotient stays in 0..255
--- and the store needs rounding but no clamp.
---
--- Coverage and mode come first so that a color source's four results can be
--- passed straight through as the last arguments.
--- @param p canvas.Ptr
--- @param cov number
--- @param mode canvas.BlendMode
--- @param r number
--- @param g number
--- @param b number
--- @param a number
local function composite(p, cov, mode, r, g, b, a)
  local sa = a * cov / 255
  local da = p[3] / 255
  if mode == 'over' then
    if sa >= 1 then
      p[0], p[1], p[2] = math.floor(r + 0.5), math.floor(g + 0.5), math.floor(b + 0.5)
      p[3] = 255
      return
    end
    if sa <= 0 then return end
    local k = da * (1 - sa)
    local oa = sa + k
    p[0] = math.floor((r * sa + p[0] * k) / oa + 0.5)
    p[1] = math.floor((g * sa + p[1] * k) / oa + 0.5)
    p[2] = math.floor((b * sa + p[2] * k) / oa + 0.5)
    p[3] = math.floor(oa * 255 + 0.5)
  elseif mode == 'add' then
    if sa <= 0 then return end
    local oa = math.min(1, sa + da)
    p[0] = math.floor(math.min(255, r * sa + p[0] * da) / oa + 0.5)
    p[1] = math.floor(math.min(255, g * sa + p[1] * da) / oa + 0.5)
    p[2] = math.floor(math.min(255, b * sa + p[2] * da) / oa + 0.5)
    p[3] = math.floor(oa * 255 + 0.5)
  else
    if cov >= 1 then
      p[0], p[1], p[2] = math.floor(r + 0.5), math.floor(g + 0.5), math.floor(b + 0.5)
      p[3] = math.floor(a + 0.5)
      return
    end
    local fa = a / 255
    local ks, kd = fa * cov, da * (1 - cov)
    local oa = ks + kd
    if oa <= 0 then
      p[0], p[1], p[2], p[3] = 0, 0, 0, 0
      return
    end
    p[0] = math.floor((r * ks + p[0] * kd) / oa + 0.5)
    p[1] = math.floor((g * ks + p[1] * kd) / oa + 0.5)
    p[2] = math.floor((b * ks + p[2] * kd) / oa + 0.5)
    p[3] = math.floor(oa * 255 + 0.5)
  end
end

--- Sample `img` bilinearly at continuous pixel coordinates, clamped to the
--- edge. Each corner's color is weighted by its alpha as well as its distance,
--- so a transparent neighbor lowers coverage without darkening the color.
--- @param img canvas.Image
--- @param fx number
--- @param fy number
--- @return number r
--- @return number g
--- @return number b
--- @return number a
local function bilinear(img, fx, fy)
  local w, h, data, stride = img.w, img.h, img._data, img._stride
  local x0, y0 = math.floor(fx), math.floor(fy)
  local tx, ty = fx - x0, fy - y0
  local x1, y1 = math.min(math.max(x0 + 1, 0), w - 1), math.min(math.max(y0 + 1, 0), h - 1)
  x0, y0 = math.min(math.max(x0, 0), w - 1), math.min(math.max(y0, 0), h - 1)
  local p00, p10 = data + y0 * stride + x0 * 4, data + y0 * stride + x1 * 4
  local p01, p11 = data + y1 * stride + x0 * 4, data + y1 * stride + x1 * 4
  local w00 = (1 - tx) * (1 - ty) * p00[3]
  local w10 = tx * (1 - ty) * p10[3]
  local w01 = (1 - tx) * ty * p01[3]
  local w11 = tx * ty * p11[3]
  local a = w00 + w10 + w01 + w11
  if a <= 0 then return 0, 0, 0, 0 end
  return (p00[0] * w00 + p10[0] * w10 + p01[0] * w01 + p11[0] * w11) / a,
    (p00[1] * w00 + p10[1] * w10 + p01[1] * w01 + p11[1] * w11) / a,
    (p00[2] * w00 + p10[2] * w10 + p01[2] * w01 + p11[2] * w11) / a,
    a
end

--- A paint resolved for one drawing call, in one of four kinds:
---
--- 1. `color`: fixed channels.
--- 2. `gradient`: a gradient, sampled at the pixel center mapped back into the
---    shape's own coordinates.
--- 3. `function`: a paint function, given the pixel and its `u, v` across the
---    box at `x0, y0` sized `1 / inv_w` by `1 / inv_h`, in the shape's own
---    coordinates.
--- 4. `image`: a source image stretched over the rectangle at `x0, y0`, with
---    `step_x, step_y` source pixels per unit, which is how `draw` reuses the
---    fill pipeline.
--- @class canvas.Painter
--- @field kind 'color'|'gradient'|'function'|'image'
--- @field where string The drawing call's name, for errors a paint function causes mid-fill.
--- @field r? integer
--- @field g? integer
--- @field b? integer
--- @field a? integer
--- @field gradient? canvas.Gradient
--- @field fn? function
--- @field src? canvas.Image
--- @field nearest? boolean
--- @field x0? number
--- @field y0? number
--- @field inv_w? number
--- @field inv_h? number
--- @field step_x? number
--- @field step_y? number
--- @field inverse? canvas.Transform Maps an image pixel back to the shape's own coordinates.

--- Raise unless `paint` is one of the forms a drawing call accepts. Checked at
--- the call's entry, so the error points at the caller, not at the first
--- pixel painted.
--- @param where string
--- @param paint any
local function check_paint(where, paint)
  local kind = type(paint)
  if kind == 'function' or gradient.is(paint) or Color.try_unpack(paint) then return end
  local got = kind == 'table' and 'a table without r, g, b'
    or kind == 'string' and ('%q'):format(paint)
    or kind
  error(
    ('%s: paint must be a color table { r, g, b[, a] }, a hex string, a gradient, or a function; got %s'):format(
      where,
      got
    ),
    3
  )
end

--- Resolve a checked paint for one drawing call. A color is normalized once
--- here; the other kinds are evaluated per pixel by `color_at`.
---
--- This returns data for one shared `color_at` rather than a fresh closure,
--- because LuaJIT specializes compiled loops on the identity of the function
--- they call: a new closure per fill made a full-image fill 2.4x slower.
--- @param paint canvas.Paint
--- @param where string
--- @param x0 number Left edge of a function paint's box.
--- @param y0 number Top edge of a function paint's box.
--- @param w number
--- @param h number
--- @param inverse? canvas.Transform
--- @return canvas.Painter
local function painter(paint, where, x0, y0, w, h, inverse)
  if gradient.is(paint) then
    return {
      kind = 'gradient',
      where = where,
      gradient = paint --[[@as canvas.Gradient]],
      inverse = inverse,
    }
  end
  if type(paint) == 'function' then
    return {
      kind = 'function',
      where = where,
      fn = paint,
      x0 = x0,
      y0 = y0,
      inv_w = 1 / math.max(w, 1e-9),
      inv_h = 1 / math.max(h, 1e-9),
      inverse = inverse,
    }
  end
  local r, g, b, a = channels(paint)
  return { kind = 'color', where = where, r = r, g = g, b = b, a = a }
end

--- What a paint function returned, as four bytes. Kept apart from `color_at`
--- so the rare error path does not weigh on the per-pixel one.
--- @param painter canvas.Painter
--- @return integer r
--- @return integer g
--- @return integer b
--- @return integer a
local function returned(painter, ...)
  local r, g, b, a = channels(...)
  if not r then
    error(('%s: a paint function must return %s'):format(painter.where, Color.EXPECTED), 0)
  end
  return r, g, b, a
end

--- The color a painter gives pixel `x, y`.
--- @param painter canvas.Painter
--- @param x integer
--- @param y integer
--- @return number r
--- @return number g
--- @return number b
--- @return number a
local function color_at(painter, x, y)
  local kind = painter.kind
  if kind == 'color' then return painter.r or 0, painter.g or 0, painter.b or 0, painter.a or 0 end
  local lx, ly = x + 0.5, y + 0.5
  if painter.inverse then
    lx, ly = painter.inverse:apply(lx, ly)
  end
  if kind == 'gradient' then
    return (painter.gradient --[[@as canvas.Gradient]]):at(lx, ly)
  end
  -- The function and image kinds both set x0 and y0.
  local x0, y0 = painter.x0 or 0, painter.y0 or 0
  if kind == 'image' then
    local src = painter.src --[[@as canvas.Image]]
    local fx, fy = (lx - x0) * (painter.step_x or 0), (ly - y0) * (painter.step_y or 0)
    if not painter.nearest then return bilinear(src, fx - 0.5, fy - 0.5) end
    -- An antialiased edge pixel's center can fall just outside the source.
    local q = src._data
      + math.floor(math.min(math.max(fy, 0), src.h - 1)) * src._stride
      + math.floor(math.min(math.max(fx, 0), src.w - 1)) * 4
    return q[0], q[1], q[2], q[3]
  end
  local fn = painter.fn --[[@as function]]
  return returned(
    painter,
    fn(x, y, (lx - x0) * (painter.inv_w or 0), (ly - y0) * (painter.inv_h or 0))
  )
end

--------------------------------------------------------------------------------
-- Image
--------------------------------------------------------------------------------

--- @class canvas.Image
--- @field w integer Width in pixels.
--- @field h integer Height in pixels.
--- @field _data canvas.Ptr Pointer to the top-left pixel.
--- @field _stride integer Bytes from one row to the next.
--- @field _owner canvas.Ptr The allocation `_data` points into, kept alive by every view.
local Image = {}
Image.__index = Image

--- @param v any
--- @return boolean
function M.is(v) return getmetatable(v) == Image end

--- Overwrite every pixel with a painter's colors.
--- @param img canvas.Image
--- @param painter canvas.Painter
local function fill_all(img, painter)
  -- Doing this here rather than filling a rectangle path is 1.3-3x faster,
  -- e.g. 1.15ms against 3.36ms at 1280x720, and the example clears every frame.
  if painter.kind == 'color' then
    -- A color gets its own loop of plain stores. Sharing the per-pixel
    -- dispatch below with paint functions let LuaJIT specialize that loop for
    -- whichever kind ran first, and made the other 5-10x slower.
    local r, g, b, a = painter.r, painter.g, painter.b, painter.a
    for y = 0, img.h - 1 do
      local p = img._data + y * img._stride
      for i = 0, (img.w - 1) * 4, 4 do
        p[i], p[i + 1], p[i + 2], p[i + 3] = r, g, b, a
      end
    end
    return
  end
  for y = 0, img.h - 1 do
    local p = img._data + y * img._stride
    for x = 0, img.w - 1 do
      -- Full-coverage replace is a plain store, rounded to bytes.
      composite(p + x * 4, 1, 'replace', color_at(painter, x, y))
    end
  end
end

--- @param n any
--- @return boolean
local function positive_int(n) return type(n) == 'number' and n >= 1 and n % 1 == 0 end

--- Create an image. It starts transparent unless `paint` is given.
--- @param w integer
--- @param h integer
--- @param paint? canvas.Paint
--- @return canvas.Image
function M.new(w, h, paint)
  if not positive_int(w) or not positive_int(h) then
    error('canvas.image: width and height must be positive integers', 2)
  end
  if paint ~= nil then check_paint('canvas.image', paint) end
  -- ffi.new zero-fills, which is exactly "transparent black".
  local buf = ffi.new('uint8_t[?]', w * h * 4) --[[@as canvas.Ptr]]
  local img = setmetatable({ w = w, h = h, _data = buf, _stride = w * 4, _owner = buf }, Image)
  if paint ~= nil then fill_all(img, painter(paint, 'canvas.image', 0, 0, w, h)) end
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
  if not positive_int(w) or not positive_int(h) then
    error('canvas.image.from_bytes: width and height must be positive integers', 2)
  end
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
  ffi.copy(img._data, bytes, #bytes)
  return img
end

--- Read one pixel as straight RGBA. Outside the image it is transparent black.
--- @param x number
--- @param y number
--- @return integer r
--- @return integer g
--- @return integer b
--- @return integer a
function Image:get(x, y)
  options.numbers('image:get', x, y)
  x, y = math.floor(x), math.floor(y)
  if x < 0 or y < 0 or x >= self.w or y >= self.h then return 0, 0, 0, 0 end
  local p = self._data + y * self._stride + x * 4
  return p[0], p[1], p[2], p[3]
end

--- Overwrite one pixel with a color, or with the numbers `r, g, b[, a]` that
--- `get` returns. Writes outside the image are dropped.
--- @param x number
--- @param y number
--- @param r canvas.Color|string|number
--- @param g? number
--- @param b? number
--- @param a? number
--- @return canvas.Image self
function Image:set(x, y, r, g, b, a)
  options.numbers('image:set', x, y)
  local cr, cg, cb, ca = channels(r, g, b, a)
  if not cr then error('image:set: expected ' .. Color.EXPECTED, 2) end
  x, y = math.floor(x), math.floor(y)
  if x < 0 or y < 0 or x >= self.w or y >= self.h then return self end
  local p = self._data + y * self._stride + x * 4
  p[0], p[1], p[2], p[3] = cr, cg, cb, ca
  return self
end

--- Overwrite every pixel with a paint. A function paint receives the pixel and
--- its center in 0..1 across the image.
--- @param paint canvas.Paint
--- @return canvas.Image self
function Image:fill(paint)
  check_paint('image:fill', paint)
  fill_all(self, painter(paint, 'image:fill', 0, 0, self.w, self.h))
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
    _data = self._data + y * self._stride + x * 4,
    _stride = self._stride,
    _owner = self._owner,
  }, Image)
end

--- An independent copy of this image or view, with its own pixels.
--- @return canvas.Image
function Image:clone()
  local out = M.new(math.max(1, self.w), math.max(1, self.h))
  out.w, out.h = self.w, self.h
  for y = 0, self.h - 1 do
    ffi.copy(out._data + y * out._stride, self._data + y * self._stride, self.w * 4)
  end
  return out
end

--- The pixels as straight RGBA bytes, row-major, with no padding between rows.
--- @return string
function Image:bytes()
  local row = self.w * 4
  if self._stride == row then return ffi.string(self._data, row * self.h) end
  local rows = {}
  for y = 0, self.h - 1 do
    rows[y + 1] = ffi.string(self._data + y * self._stride, row)
  end
  return table.concat(rows)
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

--- What `cover` hands `raster.scan` for each run of covered pixels.
--- @class canvas.image.Job
--- @field data canvas.Ptr
--- @field stride integer
--- @field w integer
--- @field clip? canvas.Ptr The clip mask's bytes, or nil.
--- @field mode canvas.BlendMode
--- @field opacity number
--- @field painter canvas.Painter
--- @field solid boolean Whether the painter is a color, given by r, g, b, a.
--- @field r number
--- @field g number
--- @field b number
--- @field a number

--- Composite one run of pixels that share coverage `cov`.
--- @param job canvas.image.Job
--- @param y integer
--- @param x_first integer
--- @param x_last integer
--- @param cov number
local function cover_run(job, y, x_first, x_last, cov)
  cov = cov * job.opacity
  -- Below 1/1000 of a pixel nothing would change once rounded to a byte.
  if cov <= 1e-3 then return end
  local p, mode, painter, clip = job.data + y * job.stride, job.mode, job.painter, job.clip
  if job.solid and not clip then
    -- A color skips the per-pixel paint dispatch, for the reason `fill_all`
    -- gives.
    local r, g, b, a = job.r, job.g, job.b, job.a
    for x = x_first, x_last do
      composite(p + x * 4, cov, mode, r, g, b, a)
    end
    return
  end
  if not clip then
    for x = x_first, x_last do
      composite(p + x * 4, cov, mode, color_at(painter, x, y))
    end
    return
  end
  local row = clip + y * job.w
  for x = x_first, x_last do
    local c = cov * row[x] / 255
    if c > 1e-3 then composite(p + x * 4, c, mode, color_at(painter, x, y)) end
  end
end

--- Composite a painter through the coverage of closed polylines: the one
--- place where the path-based drawing calls write pixels.
--- @param img canvas.Image
--- @param polylines canvas.Polyline[]
--- @param rule canvas.FillRule
--- @param painter canvas.Painter
--- @param opts canvas.DrawingOpts Checked, with defaults filled in.
local function cover(img, polylines, rule, painter, opts)
  raster.scan(polylines, img.w, img.h, rule, cover_run, {
    data = img._data,
    stride = img._stride,
    w = img.w,
    clip = opts.clip and opts.clip._data,
    mode = opts.mode,
    opacity = opts.opacity,
    painter = painter,
    solid = painter.kind == 'color',
    r = painter.r or 0,
    g = painter.g or 0,
    b = painter.b or 0,
    a = painter.a or 0,
  })
end

--- Fill a checked path with a checked paint, under checked options.
--- @param img canvas.Image
--- @param path canvas.Path
--- @param paint canvas.Paint
--- @param rule canvas.FillRule
--- @param opts canvas.DrawingOpts
--- @param where string
local function fill(img, path, paint, rule, opts, where)
  local t = opts.transform
  -- Flattening after transforming keeps curves within tolerance at any scale.
  local polylines = (t and path:transformed(t) or path):flatten()
  -- A paint function's u, v span the whole shape in its own coordinates, not
  -- just its visible part, so its box is set up before any coverage arrives.
  local minx, miny, maxx, maxy = 0.0, 0.0, 0.0, 0.0
  if type(paint) == 'function' then
    minx, miny, maxx, maxy = raster.bounds(t and path:flatten() or polylines)
  end
  local p = painter(paint, where, minx, miny, maxx - minx, maxy - miny, t and t:inverse())
  cover(img, polylines, rule, p, opts)
end

--- What `fill_path` accepts.
--- @type canvas.OptionSpec
local FILL_OPTIONS =
  options.extend(drawing, { rule = options.enum({ 'nonzero', 'evenodd' }, 'nonzero') })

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
  fill(self, path, paint, o.rule --[[@as canvas.FillRule]], o, 'image:fill_path')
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
  fill(self, Path.stroke(path, o), paint, 'nonzero', o, 'image:stroke_path')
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
  local p = font.path(o.font --[[@as canvas.Font]], str, x, y, o)
  fill(self, p, paint, 'nonzero', o, 'image:text')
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
  if src._owner == self._owner then src = src:clone() end
  local t = o.transform
  local quad =
    Path.new():_move(x, y):_line(x + dw, y):_line(x + dw, y + dh):_line(x, y + dh):_close()
  cover(self, (t and quad:transformed(t) or quad):flatten(), 'nonzero', {
    kind = 'image',
    where = 'image:draw',
    src = src,
    nearest = o.filter == 'nearest',
    x0 = x,
    y0 = y,
    step_x = src.w / dw,
    step_y = src.h / dh,
    inverse = t and t:inverse(),
  }, o)
  return self
end

return M
