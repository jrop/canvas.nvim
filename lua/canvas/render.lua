local command = require 'canvas.command'
local ffi = require 'ffi'
local raster = require 'canvas.raster'

local M = {}

--- @class canvas.Ptr
--- @field [integer] integer
--- @operator add(integer): canvas.Ptr

--- @class canvas.Cells
--- @field [integer] number
--- @operator add(integer): canvas.Cells

--- @class canvas.Surface
--- @field w integer
--- @field h integer
--- @field format 'rgba8'|'a8' Four straight-alpha bytes per pixel, or one coverage byte.
--- @field data canvas.Ptr
--- @field stride integer Bytes from one row to the next.

--- @class canvas.Target
--- @field _surface canvas.Surface
--- @field _x integer
--- @field _y integer
--- @field w integer
--- @field h integer

--------------------------------------------------------------------------------
-- Surfaces
--------------------------------------------------------------------------------

local BYTES = { rgba8 = 4, a8 = 1 }

--- A zeroed surface, i.e. transparent black or no coverage.
--- @param w integer
--- @param h integer
--- @param format 'rgba8'|'a8'
--- @return canvas.Surface
function M.surface(w, h, format)
  local stride = w * BYTES[format]
  return {
    w = w,
    h = h,
    format = format,
    -- ffi.new zero-fills.
    data = ffi.new('uint8_t[?]', stride * h) --[[@as canvas.Ptr]],
    stride = stride,
  }
end

--- A target's top-left byte, and the bytes from one of its rows to the next.
--- @param t canvas.Target
--- @return canvas.Ptr
--- @return integer stride
local function base(t)
  local s = t._surface --[[@as canvas.Surface]]
  return s.data + t._y * s.stride + t._x * BYTES[s.format], s.stride
end

--- The target's pixels, row after row with no padding.
--- @param t canvas.Target
--- @return string
function M.read(t)
  local p, stride = base(t)
  local row = t.w * BYTES[t._surface.format]
  if stride == row then return ffi.string(p, row * t.h) end
  local rows = {}
  for y = 0, t.h - 1 do
    rows[y + 1] = ffi.string(p + y * stride, row)
  end
  return table.concat(rows)
end

--- Overwrite the target's pixels with `bytes`, laid out as `read` returns them.
--- @param t canvas.Target
--- @param bytes string
function M.write(t, bytes)
  local p, stride = base(t)
  local row = t.w * BYTES[t._surface.format]
  for y = 0, t.h - 1 do
    ffi.copy(p + y * stride, ffi.cast('const uint8_t *', bytes) + y * row, row)
  end
end

--- Call `fn(data, w, h, stride)` with the target's own pixels, which it may
--- read and change in place.
--- @param t canvas.Target
--- @param fn fun(data: canvas.Ptr, w: integer, h: integer, stride: integer)
function M.edit(t, fn)
  local p, stride = base(t)
  fn(p, t.w, t.h, stride)
end

--------------------------------------------------------------------------------
-- Blending
--------------------------------------------------------------------------------

--- The blend modes, one function each. The math runs on premultiplied values,
--- i.e. color times alpha, because every mode is a plain sum there:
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
--- Each takes the source already scaled, i.e. its alpha `sa` (or weight `ks`)
--- after coverage and the color premultiplied by it, because a run of pixels
--- shares those: the solid-color loops in `fill` work them out once per run,
--- and only the arithmetic that reads the destination runs per pixel.

--- `over` for 0 < `sa` < 1; at or past either end the result does not depend
--- on the destination, which the callers handle.
--- @param p canvas.Ptr
--- @param sa number Source alpha after coverage, in 0..1.
--- @param rs number Source color times `sa`.
--- @param gs number
--- @param bs number
local function over(p, sa, rs, gs, bs)
  local k = p[3] / 255 * (1 - sa)
  local oa = sa + k
  p[0] = math.floor((rs + p[0] * k) / oa + 0.5)
  p[1] = math.floor((gs + p[1] * k) / oa + 0.5)
  p[2] = math.floor((bs + p[2] * k) / oa + 0.5)
  p[3] = math.floor(oa * 255 + 0.5)
end

--- `add` for `sa` > 0.
--- @param p canvas.Ptr
--- @param sa number Source alpha after coverage, in 0..1.
--- @param rs number Source color times `sa`.
--- @param gs number
--- @param bs number
local function add(p, sa, rs, gs, bs)
  local da = p[3] / 255
  local oa = math.min(1, sa + da)
  p[0] = math.floor(math.min(255, rs + p[0] * da) / oa + 0.5)
  p[1] = math.floor(math.min(255, gs + p[1] * da) / oa + 0.5)
  p[2] = math.floor(math.min(255, bs + p[2] * da) / oa + 0.5)
  p[3] = math.floor(oa * 255 + 0.5)
end

--- `replace` for coverage `cov` < 1; full coverage is a plain store.
--- @param p canvas.Ptr
--- @param cov number
--- @param ks number The source's weight: its alpha in 0..1 times `cov`.
--- @param rk number Source color times `ks`.
--- @param gk number
--- @param bk number
local function replace(p, cov, ks, rk, gk, bk)
  local kd = p[3] / 255 * (1 - cov)
  local oa = ks + kd
  if oa <= 0 then
    p[0], p[1], p[2], p[3] = 0, 0, 0, 0
    return
  end
  p[0] = math.floor((rk + p[0] * kd) / oa + 0.5)
  p[1] = math.floor((gk + p[1] * kd) / oa + 0.5)
  p[2] = math.floor((bk + p[2] * kd) / oa + 0.5)
  p[3] = math.floor(oa * 255 + 0.5)
end

--- Store a color, rounded to bytes.
--- @param p canvas.Ptr
local function store(p, r, g, b, a)
  p[0], p[1], p[2], p[3] =
    math.floor(r + 0.5), math.floor(g + 0.5), math.floor(b + 0.5), math.floor(a + 0.5)
end

--- Composite one straight-alpha color into the pixel at `p`, scaled by
--- coverage `cov` in 0..1, for a color that changes from pixel to pixel.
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
  if mode == 'replace' then
    if cov >= 1 then return store(p, r, g, b, a) end
    local ks = a / 255 * cov
    return replace(p, cov, ks, r * ks, g * ks, b * ks)
  end
  local sa = a * cov / 255
  if sa <= 0 then return end
  if mode == 'add' then return add(p, sa, r * sa, g * sa, b * sa) end
  if sa >= 1 then return store(p, r, g, b, 255) end
  over(p, sa, r * sa, g * sa, b * sa)
end

--------------------------------------------------------------------------------
-- Paints
--------------------------------------------------------------------------------

--- Sample a source bilinearly at continuous pixel coordinates, clamped to the
--- edge. Each corner's color is weighted by its alpha as well as its distance,
--- so a transparent neighbor lowers coverage without darkening the color.
--- @param data canvas.Ptr The source's top-left pixel.
--- @param stride integer
--- @param w integer
--- @param h integer
--- @param fx number
--- @param fy number
--- @return number r
--- @return number g
--- @return number b
--- @return number a
local function bilinear(data, stride, w, h, fx, fy)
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

--- Average the source pixels a destination pixel covers when minifying:
--- the box of side `2 * rx` by `2 * ry` source-pixel units around the
--- corner-coordinate center (`fx`, `fy`), clamped to the source. Each
--- source pixel weighs by its overlap area times its alpha, as in
--- `bilinear`, so a transparent neighbor lowers coverage without darkening
--- the color. A box lying wholly outside the source samples the clamped
--- nearest pixel, as the nearest filter does at an antialiased edge.
--- @param data canvas.Ptr The source's top-left pixel.
--- @param stride integer
--- @param w integer
--- @param h integer
--- @param fx number
--- @param fy number
--- @param rx number Half the box width in source pixels.
--- @param ry number Half the box height in source pixels.
--- @return number r
--- @return number g
--- @return number b
--- @return number a
local function area_sample(data, stride, w, h, fx, fy, rx, ry)
  local x0, x1 = math.max(0, fx - rx), math.min(w, fx + rx)
  local y0, y1 = math.max(0, fy - ry), math.min(h, fy + ry)
  if x1 <= x0 or y1 <= y0 then
    local ix = math.min(math.max(math.floor(fx), 0), w - 1)
    local iy = math.min(math.max(math.floor(fy), 0), h - 1)
    local q = data + iy * stride + ix * 4
    return q[0], q[1], q[2], q[3]
  end
  local asum, rsum, gsum, bsum = 0.0, 0.0, 0.0, 0.0
  for j = math.floor(y0), math.ceil(y1) - 1 do
    local wy = math.min(y1, j + 1) - math.max(y0, j)
    local rowp = data + j * stride
    for i = math.floor(x0), math.ceil(x1) - 1 do
      local wx = math.min(x1, i + 1) - math.max(x0, i)
      local q = rowp + i * 4
      local wa = wx * wy * q[3]
      asum = asum + wa
      rsum = rsum + q[0] * wa
      gsum = gsum + q[1] * wa
      bsum = bsum + q[2] * wa
    end
  end
  if asum <= 0 then return 0, 0, 0, 0 end
  return rsum / asum, gsum / asum, bsum / asum, asum / ((x1 - x0) * (y1 - y0))
end

--- The color a painter gives pixel `x, y` of the target. An `image` painter
--- reads its source through `data` and `stride`, resolved once per fill.
--- @param painter canvas.Painter
--- @param data? canvas.Ptr The source's top-left pixel, for an `image` painter.
--- @param stride? integer
--- @param x integer
--- @param y integer
--- @return number r
--- @return number g
--- @return number b
--- @return number a
local function color_at(painter, data, stride, x, y)
  local kind = painter.kind
  if kind == 'color' then
    local c = painter --[[@as canvas.ColorPaint]]
    return c.r, c.g, c.b, c.a
  end
  local lx, ly = x + 0.5, y + 0.5
  local inverse = (painter --[[@as canvas.GradientPaint|canvas.ImagePaint]]).inverse
  if inverse then
    lx, ly = inverse:apply(lx, ly)
  end
  if kind == 'gradient' then
    return (painter --[[@as canvas.GradientPaint]]).gradient:at(lx, ly)
  end
  local image = painter --[[@as canvas.ImagePaint]]
  local src = image.src
  local pixels = data --[[@as canvas.Ptr]]
  local row = stride or 0
  local fx = (lx - image.x0) * image.step_x
  local fy = (ly - image.y0) * image.step_y
  if image.filter == 'area' and (image.step_x > 1 or image.step_y > 1) then
    return area_sample(pixels, row, src.w, src.h, fx, fy, image.step_x / 2, image.step_y / 2)
  end
  if not image.nearest then return bilinear(pixels, row, src.w, src.h, fx - 0.5, fy - 0.5) end
  -- An antialiased edge pixel's center can fall just outside the source.
  local at = math.floor(math.min(math.max(fy, 0), src.h - 1)) * row
    + math.floor(math.min(math.max(fx, 0), src.w - 1)) * 4
  local q = pixels + at
  return q[0], q[1], q[2], q[3]
end

--- Overwrite every pixel of the target with a painter's colors.
--- @param t canvas.Target
--- @param painter canvas.Painter
local function paint_all(t, painter)
  local data, stride = base(t)
  -- Doing this here rather than filling a rectangle path is 1.3-3x faster,
  -- e.g. 1.15ms against 3.36ms at 1280x720, and the example clears every frame.
  if painter.kind == 'color' then
    -- A color gets its own loop of plain stores. Sharing the per-pixel
    -- dispatch below with other paints let LuaJIT specialize that loop for
    -- whichever kind ran first, and made the other 5-10x slower.
    local c = painter --[[@as canvas.ColorPaint]]
    local r, g, b, a = c.r, c.g, c.b, c.a
    for y = 0, t.h - 1 do
      local p = data + y * stride
      for i = 0, (t.w - 1) * 4, 4 do
        p[i], p[i + 1], p[i + 2], p[i + 3] = r, g, b, a
      end
    end
    return
  end
  local src, src_stride
  if painter.kind == 'image' or painter.kind == 'pattern' then
    src, src_stride = base((painter --[[@as canvas.ImagePaint]]).src)
  end
  for y = 0, t.h - 1 do
    local p = data + y * stride
    for x = 0, t.w - 1 do
      -- Full-coverage replace is a plain store, rounded to bytes.
      composite(p + x * 4, 1, 'replace', color_at(painter, src, src_stride, x, y))
    end
  end
end

--------------------------------------------------------------------------------
-- Coverage
--------------------------------------------------------------------------------

-- Below 1/1000 of a pixel nothing would change once rounded to a byte.
local MIN_COVERAGE = 1e-3

-- `fill` blends in one of the functions below, picked once per call. A solid
-- color gets one function per blend mode, each with its own loop, because
-- LuaJIT compiles a loop specialized for the first case it meets: with one
-- shared loop, text (`over`) and strokes (`add`) each branched off the code
-- compiled for the other. The three differ only in their blend, and in what
-- each can settle once per run before its pixel loop.

--- Blend a solid color over `runs` in `over` mode.
--- @param data canvas.Ptr The target's top-left pixel.
--- @param stride integer
--- @param runs canvas.raster.Runs
--- @param c canvas.ColorPaint
--- @param opacity number
local function cover_over(data, stride, runs, c, opacity)
  local r, g, b, a = c.r, c.g, c.b, c.a
  for i = 0, runs.n - 1 do
    local cov = runs.cov[i] * opacity
    local sa = a * cov / 255
    if cov > MIN_COVERAGE and sa > 0 then
      local p = data + runs.y[i] * stride
      if sa >= 1 then
        for x = runs.x0[i], runs.x1[i] do
          store(p + x * 4, r, g, b, 255)
        end
      else
        local rs, gs, bs = r * sa, g * sa, b * sa
        for x = runs.x0[i], runs.x1[i] do
          over(p + x * 4, sa, rs, gs, bs)
        end
      end
    end
  end
end

--- Blend a solid color over `runs` in `add` mode.
--- @param data canvas.Ptr The target's top-left pixel.
--- @param stride integer
--- @param runs canvas.raster.Runs
--- @param c canvas.ColorPaint
--- @param opacity number
local function cover_add(data, stride, runs, c, opacity)
  local r, g, b, a = c.r, c.g, c.b, c.a
  for i = 0, runs.n - 1 do
    local cov = runs.cov[i] * opacity
    local sa = a * cov / 255
    if cov > MIN_COVERAGE and sa > 0 then
      local p = data + runs.y[i] * stride
      local rs, gs, bs = r * sa, g * sa, b * sa
      for x = runs.x0[i], runs.x1[i] do
        add(p + x * 4, sa, rs, gs, bs)
      end
    end
  end
end

--- Blend a solid color over `runs` in `replace` mode.
--- @param data canvas.Ptr The target's top-left pixel.
--- @param stride integer
--- @param runs canvas.raster.Runs
--- @param c canvas.ColorPaint
--- @param opacity number
local function cover_replace(data, stride, runs, c, opacity)
  local r, g, b, a = c.r, c.g, c.b, c.a
  for i = 0, runs.n - 1 do
    local cov = runs.cov[i] * opacity
    if cov > MIN_COVERAGE then
      local p = data + runs.y[i] * stride
      if cov >= 1 then
        for x = runs.x0[i], runs.x1[i] do
          store(p + x * 4, r, g, b, a)
        end
      else
        local ks = a / 255 * cov
        local rk, gk, bk = r * ks, g * ks, b * ks
        for x = runs.x0[i], runs.x1[i] do
          replace(p + x * 4, cov, ks, rk, gk, bk)
        end
      end
    end
  end
end

--- Blend a painter whose color changes from pixel to pixel over `runs`.
--- @param data canvas.Ptr The target's top-left pixel.
--- @param stride integer
--- @param runs canvas.raster.Runs
--- @param painter canvas.Painter
--- @param src? canvas.Ptr An `image` painter's source pixels.
--- @param src_stride? integer
--- @param mode canvas.BlendMode
--- @param opacity number
local function cover_paint(data, stride, runs, painter, src, src_stride, mode, opacity)
  for i = 0, runs.n - 1 do
    local cov = runs.cov[i] * opacity
    if cov > MIN_COVERAGE then
      local y = runs.y[i]
      local p = data + y * stride
      for x = runs.x0[i], runs.x1[i] do
        composite(p + x * 4, cov, mode, color_at(painter, src, src_stride, x, y))
      end
    end
  end
end

--- Blend any painter over `runs` through a clip mask's coverage.
--- @param data canvas.Ptr The target's top-left pixel.
--- @param stride integer
--- @param runs canvas.raster.Runs
--- @param painter canvas.Painter
--- @param src? canvas.Ptr An `image` painter's source pixels.
--- @param src_stride? integer
--- @param mode canvas.BlendMode
--- @param opacity number
--- @param clip canvas.Ptr The mask's top-left byte.
--- @param clip_stride integer
local function cover_clipped(
  data,
  stride,
  runs,
  painter,
  src,
  src_stride,
  mode,
  opacity,
  clip,
  clip_stride
)
  for i = 0, runs.n - 1 do
    local cov = runs.cov[i] * opacity
    if cov > MIN_COVERAGE then
      local y = runs.y[i]
      local p, row = data + y * stride, clip + y * clip_stride
      for x = runs.x0[i], runs.x1[i] do
        local c = cov * row[x] / 255
        if c > MIN_COVERAGE then
          composite(p + x * 4, c, mode, color_at(painter, src, src_stride, x, y))
        end
      end
    end
  end
end

--- Composite a painter through the coverage of closed polylines, given in the
--- target's coordinates.
--- @param t canvas.Target
--- @param polylines canvas.Polyline[]
--- @param rule canvas.FillRule
--- @param painter canvas.Painter
--- @param mode canvas.BlendMode
--- @param opacity number
--- @param clip? canvas.Target A mask the size of the target.
local function fill(t, polylines, rule, painter, mode, opacity, clip)
  local data, stride = base(t)
  local src, src_stride
  if painter.kind == 'image' or painter.kind == 'pattern' then
    src, src_stride = base((painter --[[@as canvas.ImagePaint]]).src)
  end
  local runs = raster.scan(polylines, t.w, t.h, rule)
  if clip then
    local clip_data, clip_stride = base(clip)
    cover_clipped(
      data,
      stride,
      runs,
      painter,
      src,
      src_stride,
      mode,
      opacity,
      clip_data,
      clip_stride
    )
  elseif painter.kind ~= 'color' then
    cover_paint(data, stride, runs, painter, src, src_stride, mode, opacity)
  elseif mode == 'over' then
    cover_over(data, stride, runs, painter, opacity)
  elseif mode == 'add' then
    cover_add(data, stride, runs, painter, opacity)
  else
    cover_replace(data, stride, runs, painter, opacity)
  end
  raster.release(runs)
end

--- Add the coverage of closed polylines to a mask. Overlapping shapes combine
--- like coverage does in `over` blending, so their union is what stays
--- visible.
--- @param t canvas.Target A mask.
--- @param polylines canvas.Polyline[]
--- @param rule canvas.FillRule
local function fill_mask(t, polylines, rule)
  local data, stride = base(t)
  local runs = raster.scan(polylines, t.w, t.h, rule)
  for i = 0, runs.n - 1 do
    local row, cov = data + runs.y[i] * stride, runs.cov[i]
    for x = runs.x0[i], runs.x1[i] do
      local old = row[x] / 255
      row[x] = math.floor((cov + old * (1 - cov)) * 255 + 0.5)
    end
  end
  raster.release(runs)
end

--- Draw a command now.
--- @param cmd canvas.Command
function M.draw(cmd)
  local t = cmd.target
  if cmd.kind == 'paint' then
    return paint_all(t, (cmd --[[@as canvas.PaintCommand]]).paint)
  end
  local polylines, rule = command.outline(cmd)
  if cmd.kind == 'mask' then return fill_mask(t, polylines, rule) end
  local d = cmd --[[@as canvas.DrawCommand]]
  fill(t, polylines, rule, d.paint, d.mode, d.opacity, d.clip)
end

return M
