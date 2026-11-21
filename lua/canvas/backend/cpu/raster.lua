--- Exact-area coverage of filled polylines: geometry only.
---
--- The rasterizer decides how much of each pixel a shape covers and hands the
--- answer back one row at a time. It never sees an image or a color, so what
--- coverage turns into, i.e. paint and blending, belongs to the caller.

local ffi = require 'ffi'

local M = {}

-- The rasterizer computes exact area coverage per pixel, the technique of
-- font-rs and stb_truetype. It does not test pixel centers: every line segment
-- deposits, into the cells of the rows it crosses, the signed area it sweeps
-- toward the right edge, and a running sum along each row then yields, for
-- every pixel, the winding-weighted fraction of it inside the shape. An example
-- of what that buys: a rectangle edge at x = 0.5 leaves exactly half coverage
-- in its column, and a circle's alphas sum to its area, so shapes are smooth
-- without supersampling.

--------------------------------------------------------------------------------
-- Scratch space
--------------------------------------------------------------------------------

--- Scratch space for one scan: accumulation cells, and per row the span of
--- cells that edges touched.
---
--- It is reused across scans and kept all-zero (spans all-empty) between them:
--- each scan zeroes exactly the cells it touched as it scans them. That makes
--- a fill cost its edge cells plus its covered pixels rather than its bounding
--- box, which matters for thin diagonal strokes: a line across a 310x320 box
--- covers about 1000 pixels of its 100,000 cells, and scanning the whole box
--- made 61 such strokes take 17ms.
--- @class canvas.raster.Scratch
--- @field cells canvas.Cells
--- @field lo canvas.Ptr First touched cell per row.
--- @field hi canvas.Ptr Last touched cell per row.
--- @field size integer Cells available.
--- @field rows integer Rows available.

--- Zeroed scratch with room for `size` cells and `rows` rows.
--- @param size integer
--- @param rows integer
--- @return canvas.raster.Scratch
local function scratch(size, rows)
  local s = {
    cells = ffi.new('double[?]', size) --[[@as canvas.Cells]],
    lo = ffi.new('int32_t[?]', rows) --[[@as canvas.Ptr]],
    hi = ffi.new('int32_t[?]', rows) --[[@as canvas.Ptr]],
    size = size,
    rows = rows,
  }
  for y = 0, rows - 1 do
    s.lo[y], s.hi[y] = 0x7FFFFFFF, -1
  end
  return s
end

--- The clean scratch waiting for the next scan, or nil while a scan holds it.
---
--- A scan takes it and puts it back only once it has cleaned up. A scan that
--- finds nothing here follows one that raised before cleaning up, and it
--- allocates its own zeroed scratch rather than trust cells that one may have
--- left dirty.
--- @type canvas.raster.Scratch?
local spare = scratch(1, 1)

--------------------------------------------------------------------------------
-- Runs
--------------------------------------------------------------------------------

--- What a scan finds: `n` runs, each the pixels `x0..x1` of row `y` that share
--- one coverage `cov`. The fields are parallel FFI arrays rather than a table
--- per run, so recording a run allocates nothing and reading one back is a
--- plain load.
--- @class canvas.raster.Runs
--- @field y canvas.Ptr
--- @field x0 canvas.Ptr
--- @field x1 canvas.Ptr
--- @field cov canvas.Cells
--- @field n integer Runs recorded.
--- @field cap integer Runs the arrays have room for.

--- Empty runs with room for `cap`.
--- @param cap integer
--- @return canvas.raster.Runs
local function new_runs(cap)
  return {
    y = ffi.new('int32_t[?]', cap) --[[@as canvas.Ptr]],
    x0 = ffi.new('int32_t[?]', cap) --[[@as canvas.Ptr]],
    x1 = ffi.new('int32_t[?]', cap) --[[@as canvas.Ptr]],
    cov = ffi.new('double[?]', cap) --[[@as canvas.Cells]],
    n = 0,
    cap = cap,
  }
end

--- Double the room in `runs`, keeping what it holds.
--- @param runs canvas.raster.Runs
local function grow(runs)
  local bigger = new_runs(runs.cap * 2)
  ffi.copy(bigger.y, runs.y, runs.n * 4)
  ffi.copy(bigger.x0, runs.x0, runs.n * 4)
  ffi.copy(bigger.x1, runs.x1, runs.n * 4)
  ffi.copy(bigger.cov, runs.cov, runs.n * 8)
  runs.y, runs.x0, runs.x1, runs.cov, runs.cap =
    bigger.y, bigger.x0, bigger.x1, bigger.cov, bigger.cap
end

--- @param runs canvas.raster.Runs
--- @param y integer
--- @param x0 integer
--- @param x1 integer
--- @param cov number
local function push(runs, y, x0, x1, cov)
  local n = runs.n
  if n == runs.cap then grow(runs) end
  runs.y[n], runs.x0[n], runs.x1[n], runs.cov[n] = y, x0, x1, cov
  runs.n = n + 1
end

--- The runs waiting for the next scan, or nil while a caller holds them. A
--- scan that finds none, because a caller still holds them or raised before
--- releasing them, gets fresh runs rather than overwrite ones that may still
--- be read.
--- @type canvas.raster.Runs?
local spare_runs = new_runs(1024)

--- Hand back the runs a scan returned, for the next scan to reuse.
--- @param runs canvas.raster.Runs
function M.release(runs) spare_runs = runs end

--------------------------------------------------------------------------------
-- Deposits
--------------------------------------------------------------------------------

--- Deposit one segment's signed area. Coordinates are relative to the fill's
--- bounding box, already clipped to `0 <= x <= bw`; `cw` is the row pitch.
--- @param acc canvas.Cells
--- @param lo canvas.Ptr
--- @param hi canvas.Ptr
--- @param cw integer
--- @param bh integer
local function deposit(acc, lo, hi, cw, bh, x0, y0, x1, y1)
  if y0 == y1 then return end
  local dir = 1
  if y0 > y1 then
    dir, x0, y0, x1, y1 = -1, x1, y1, x0, y0
  end
  local dxdy = (x1 - x0) / (y1 - y0)
  -- Stepping x by dxdy can overshoot the segment's end by a rounding error,
  -- e.g. to 60.000000000000007 on a box 60 wide. That reaches a cell past the
  -- row's last one, i.e. the next row's first, and clearing this row's span
  -- would then wipe a deposit the next row has not been summed from yet.
  local xlo, xhi = math.min(x0, x1), math.max(x0, x1)
  if y0 < 0 then
    x0, y0 = x0 - y0 * dxdy, 0
  end
  if y1 > bh then y1 = bh end
  if y0 >= y1 then return end
  local x = x0
  for y = math.floor(y0), math.ceil(y1) - 1 do
    local row = y * cw
    local dy = math.min(y + 1, y1) - math.max(y, y0)
    local xnext = math.min(math.max(x + dxdy * dy, xlo), xhi)
    local d = dy * dir
    -- min and max rather than `if`s: LuaJIT compiles them without a branch,
    -- and every branch in this loop is a way out of its compiled trace. Past
    -- 100 such side traces LuaJIT stops compiling more, and the rows that
    -- leave by the rest run in the interpreter, which was a third of a frame.
    local xa, xb = math.min(x, xnext), math.max(x, xnext)
    local fa = math.floor(xa)
    local ia, ib = fa, math.ceil(xb)
    lo[y] = math.min(lo[y], ia)
    hi[y] = math.max(hi[y], ib + 1)
    if ib <= ia + 1 then
      -- The piece stays inside one cell: split its area between that cell and
      -- the next by where its midpoint falls.
      local xm = 0.5 * (x + xnext) - fa
      acc[row + ia] = acc[row + ia] + d - d * xm
      acc[row + ia + 1] = acc[row + ia + 1] + d * xm
    else
      -- The piece crosses several cells: a triangle in the first, a trapezoid
      -- strip of equal slices through the middle, and a triangle in the last.
      local s = 1 / (xb - xa)
      local x0f = xa - fa
      local a0 = 0.5 * s * (1 - x0f) * (1 - x0f)
      local x1f = xb - ib + 1
      local am = 0.5 * s * x1f * x1f
      acc[row + ia] = acc[row + ia] + d * a0
      if ib == ia + 2 then
        acc[row + ia + 1] = acc[row + ia + 1] + d * (1 - a0 - am)
      else
        local a1 = s * (1.5 - x0f)
        acc[row + ia + 1] = acc[row + ia + 1] + d * (a1 - a0)
        for xi = ia + 2, ib - 2 do
          acc[row + xi] = acc[row + xi] + d * s
        end
        local a2 = a1 + (ib - ia - 3) * s
        acc[row + ib - 1] = acc[row + ib - 1] + d * (1 - a2 - am)
      end
      acc[row + ib] = acc[row + ib] + d * am
    end
    x = xnext
  end
end

--- Deposit a segment, first clipping it horizontally to `0..bw`.
---
--- The parts outside are not dropped but flattened onto the nearer side, i.e.
--- replaced by a vertical line at x = 0 or x = bw over the same rows. That keeps
--- the winding they contribute to everything to their right: a shape that
--- starts left of the image still covers column 0 in full.
--- @param acc canvas.Cells
--- @param lo canvas.Ptr
--- @param hi canvas.Ptr
--- @param cw integer
--- @param bw integer
--- @param bh integer
local function segment(acc, lo, hi, cw, bw, bh, x0, y0, x1, y1)
  -- Split where the segment strictly crosses an edge, so each half lies on one
  -- side of it and clamping moves it onto the edge without bending it.
  local edge = x0 * x1 < 0 and 0 or (x0 - bw) * (x1 - bw) < 0 and bw or nil
  if edge then
    local ym = y0 + (y1 - y0) * (edge - x0) / (x1 - x0)
    segment(acc, lo, hi, cw, bw, bh, x0, y0, edge, ym)
    segment(acc, lo, hi, cw, bw, bh, edge, ym, x1, y1)
    return
  end
  deposit(acc, lo, hi, cw, bh, math.min(math.max(x0, 0), bw), y0, math.min(math.max(x1, 0), bw), y1)
end

--------------------------------------------------------------------------------
-- Scanning
--------------------------------------------------------------------------------

--- The extent of `polylines`: the smallest box holding every point.
--- @param polylines canvas.Polyline[]
--- @return number minx
--- @return number miny
--- @return number maxx
--- @return number maxy
function M.bounds(polylines)
  local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
  for _, line in ipairs(polylines) do
    for i = 1, #line, 2 do
      local x, y = line[i], line[i + 1]
      if x < minx then minx = x end
      if x > maxx then maxx = x end
      if y < miny then miny = y end
      if y > maxy then maxy = y end
    end
  end
  return minx, miny, maxx, maxy
end

--- Compute the coverage of closed polylines over a `w` x `h` grid of pixels,
--- as runs of pixels in a row that share one coverage in 0..1. Pixels in no
--- run have none. Pass the runs to `release` once they have been read.
---
--- Runs rather than single pixels are what keep a fill cheap: coverage only
--- changes in cells an edge passed through, so a shape's interior arrives as
--- one run per row instead of one per pixel.
---
--- The scan records runs rather than handing each to a callback, so that its
--- loop compiles apart from what the caller does with them. LuaJIT compiles a
--- loop together with the functions it calls, specialized for the first case it
--- meets; a callback that blended pixels made every blend mode and paint kind
--- branch off that one compiled loop, until LuaJIT discarded all compiled code
--- and recompiled it, over and over, and some runs fell back to the
--- interpreter at 5x the frame time.
---
--- Every polyline counts as closed: the last point joins the first.
--- @param polylines canvas.Polyline[]
--- @param w integer
--- @param h integer
--- @param rule canvas.FillRule
--- @return canvas.raster.Runs
function M.scan(polylines, w, h, rule)
  local runs = spare_runs or new_runs(1024)
  spare_runs = nil
  runs.n = 0

  local evenodd = rule == 'evenodd'
  local minx, miny, maxx, maxy = M.bounds(polylines)
  local bx0, by0 = math.max(0, math.floor(minx)), math.max(0, math.floor(miny))
  local bx1, by1 = math.min(w, math.ceil(maxx)), math.min(h, math.ceil(maxy))
  if bx1 <= bx0 or by1 <= by0 then return runs end

  local bw, bh = bx1 - bx0, by1 - by0
  -- Two spare cells per row: a segment clipped to the right edge deposits at
  -- x = bw, and a piece inside one cell also writes the cell after it.
  local cw = bw + 2
  local need = cw * bh
  local buf = spare
  spare = nil
  if not buf or buf.size < need or buf.rows < bh then
    buf =
      scratch(math.max(need, buf and buf.size * 2 or 0), math.max(bh, buf and buf.rows * 2 or 0))
  end
  local acc, span_lo, span_hi = buf.cells, buf.lo, buf.hi

  for _, line in ipairs(polylines) do
    local n = #line
    if n >= 4 then
      for i = 1, n, 2 do
        local j = i + 2 > n and 1 or i + 2
        segment(
          acc,
          span_lo,
          span_hi,
          cw,
          bw,
          bh,
          line[i] - bx0,
          line[i + 1] - by0,
          line[j] - bx0,
          line[j + 1] - by0
        )
      end
    end
  end

  for y = 0, bh - 1 do
    local lo, hi = span_lo[y], span_hi[y]
    if lo <= hi then
      local row = y * cw
      local py = by0 + y
      -- The running sum turns deposits into winding, which the fill rule turns
      -- into coverage. Only a cell with a deposit can change it, so a run
      -- extends across every cell without one.
      local sum, run_x, run_c = 0.0, lo, 0.0
      for x = lo, math.min(hi, bw - 1) do
        local d = acc[row + x]
        if d ~= 0 then
          sum = sum + d
          local c = math.abs(sum)
          if evenodd then
            c = c % 2
            if c > 1 then c = 2 - c end
          elseif c > 1 then
            c = 1
          end
          if c ~= run_c then
            if run_c > 0 and x > run_x then push(runs, py, bx0 + run_x, bx0 + x - 1, run_c) end
            run_x, run_c = x, c
          end
        end
      end
      local last = math.min(hi, bw - 1)
      if run_c > 0 and last >= run_x then push(runs, py, bx0 + run_x, bx0 + last, run_c) end
      ffi.fill(acc + row + lo, (hi - lo + 1) * 8)
      span_lo[y], span_hi[y] = 0x7FFFFFFF, -1
    end
  end
  spare = buf
  return runs
end

return M
