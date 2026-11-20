--- Paths: subpaths of lines and Bézier curves, and the shapes built from them.
---
--- Curves stay curves until a path is filled or stroked. Flattening them into
--- line segments is deferred so that a transform, which maps a Bézier curve to
--- another Bézier curve through its control points, can scale a path up
--- without the segments becoming visible.

local options = require 'canvas.options'

local M = {}

--- @class canvas.Path
--- @field _ops table[] Commands: { 'M', x, y }, { 'L', x, y }, { 'Q', cx, cy, x, y }, { 'C', c1x, c1y, c2x, c2y, x, y }, or { 'Z' }.
--- @field _start? [number, number] The last subpath's first point, where drawing resumes after `close`.
local Path = {}
Path.__index = Path

--- @return canvas.Path
function M.new() return setmetatable({ _ops = {} }, Path) end

--- @param v any
--- @return boolean
function M.is(v) return getmetatable(v) == Path end

--------------------------------------------------------------------------------
-- Building, unchecked
--------------------------------------------------------------------------------

-- The library's own builders (shapes, SVG data, stroke outlines, glyphs) add
-- commands through these, which trust their arguments; the public builders
-- below check theirs once and then call these too.

--- @param path canvas.Path
--- @param op table
local function push(path, op) path._ops[#path._ops + 1] = op end

--- Whether a subpath is in progress, i.e. the last command is not a close.
--- @return boolean
function Path:_is_open()
  local op = self._ops[#self._ops]
  return op ~= nil and op[1] ~= 'Z'
end

--- @return canvas.Path self
function Path:_move(x, y)
  push(self, { 'M', x, y })
  self._start = { x, y }
  return self
end

--- Make sure a subpath is in progress before a segment is added. After
--- `close`, the next segment starts where the closed subpath started, as in
--- the HTML canvas, SVG, Cairo, and Skia; on an empty path, it starts at
--- `(x, y)`, the segment's first point.
--- @return boolean started Whether a fresh subpath had to begin at `(x, y)`.
function Path:_resume(x, y)
  if self:_is_open() then return false end
  if self._start then
    self:_move(self._start[1], self._start[2])
    return false
  end
  self:_move(x, y)
  return true
end

--- The current point: where the last command ended, or after `close` the
--- closed subpath's start, or (0, 0) on an empty path.
--- @return number x
--- @return number y
function Path:_current()
  local op = self._ops[#self._ops]
  if not op then return 0, 0 end
  -- A close always follows a move, which set the start.
  local start = self._start --[[@as [number, number] ]]
  if op[1] == 'Z' then return start[1], start[2] end
  return op[#op - 1], op[#op]
end

--- @return canvas.Path self
function Path:_line(x, y)
  if self:_resume(x, y) then return self end
  push(self, { 'L', x, y })
  return self
end

--- @return canvas.Path self
function Path:_quad(cx, cy, x, y)
  self:_resume(cx, cy)
  push(self, { 'Q', cx, cy, x, y })
  return self
end

--- @return canvas.Path self
function Path:_cubic(c1x, c1y, c2x, c2y, x, y)
  self:_resume(c1x, c1y)
  push(self, { 'C', c1x, c1y, c2x, c2y, x, y })
  return self
end

--- @return canvas.Path self
function Path:_close()
  if self:_is_open() then push(self, { 'Z' }) end
  return self
end

--- Append an elliptical arc as cubic segments of at most a quarter turn each,
--- connected to the current subpath by a line when one is in progress. The
--- ellipse's axes are turned by `rot` radians, which is how SVG arcs reuse it.
---
--- A quarter turn is where the standard cubic approximation of a circle, with
--- control arms of 4/3 tan(angle / 4), stays within 0.03% of the radius.
--- @param a0 number Start angle, radians.
--- @param a1 number End angle, radians.
--- @param rot? number Defaults to 0.
--- @return canvas.Path self
function Path:_elliptic_arc(cx, cy, rx, ry, a0, a1, rot)
  local cr, sr = math.cos(rot or 0), math.sin(rot or 0)
  --- A point of the unit circle, mapped onto the ellipse.
  --- @return number, number
  local function on_ellipse(u, v)
    return cx + rx * cr * u - ry * sr * v, cy + rx * sr * u + ry * cr * v
  end
  local n = math.max(1, math.ceil(math.abs(a1 - a0) / (math.pi / 2) - 1e-9))
  local step = (a1 - a0) / n
  local k = 4 / 3 * math.tan(step / 4)
  local x0, y0 = math.cos(a0), math.sin(a0)
  self:_line(on_ellipse(x0, y0))
  for i = 1, n do
    local a = a0 + step * i
    local x1, y1 = math.cos(a), math.sin(a)
    local c1x, c1y = on_ellipse(x0 - k * y0, y0 + k * x0)
    local c2x, c2y = on_ellipse(x1 + k * y1, y1 - k * x1)
    local ex, ey = on_ellipse(x1, y1)
    self:_cubic(c1x, c1y, c2x, c2y, ex, ey)
    x0, y0 = x1, y1
  end
  return self
end

--------------------------------------------------------------------------------
-- Building, public
--------------------------------------------------------------------------------

--- Start a new subpath.
--- @param x number
--- @param y number
--- @return canvas.Path self
function Path:move_to(x, y)
  options.numbers('path:move_to', x, y)
  return self:_move(x, y)
end

--- Extend the subpath with a line.
--- @param x number
--- @param y number
--- @return canvas.Path self
function Path:line_to(x, y)
  options.numbers('path:line_to', x, y)
  return self:_line(x, y)
end

--- @param cx number
--- @param cy number
--- @param x number
--- @param y number
--- @return canvas.Path self
function Path:quad_to(cx, cy, x, y)
  options.numbers('path:quad_to', cx, cy, x, y)
  return self:_quad(cx, cy, x, y)
end

--- @param c1x number
--- @param c1y number
--- @param c2x number
--- @param c2y number
--- @param x number
--- @param y number
--- @return canvas.Path self
function Path:cubic_to(c1x, c1y, c2x, c2y, x, y)
  options.numbers('path:cubic_to', c1x, c1y, c2x, c2y, x, y)
  return self:_cubic(c1x, c1y, c2x, c2y, x, y)
end

--- Close the subpath with a line back to its start. Filling closes every
--- subpath anyway; closing matters for strokes, which otherwise leave the
--- ends open.
--- @return canvas.Path self
function Path:close() return self:_close() end

--- @param where string
--- @param ... number
local function check_radii(where, ...)
  for i = 1, select('#', ...) do
    local r = select(i, ...)
    if r < 0 then error(('%s: radius must not be negative, got %s'):format(where, r), 3) end
  end
end

--- Append a circular arc from angle `a0` to `a1`, in radians: clockwise on
--- screen when `a1 > a0`, counter-clockwise when `a1 < a0`. A sweep longer
--- than a full turn is clamped to one, because winding around again would
--- double the coverage under nonzero and cancel it under even-odd.
--- @param cx number
--- @param cy number
--- @param r number
--- @param a0 number
--- @param a1 number
--- @return canvas.Path self
function Path:arc(cx, cy, r, a0, a1, ...)
  if select('#', ...) > 0 then
    error(
      'path:arc: takes no direction flag; the sweep runs from a0 to a1, so pass a1 < a0 for counter-clockwise',
      2
    )
  end
  options.numbers('path:arc', cx, cy, r, a0, a1)
  check_radii('path:arc', r)
  local turn = 2 * math.pi
  return self:_elliptic_arc(cx, cy, r, r, a0, a0 + math.max(-turn, math.min(turn, a1 - a0)))
end

--- @param x number
--- @param y number
--- @param w number
--- @param h number
--- @return canvas.Path self
function Path:rect(x, y, w, h)
  options.numbers('path:rect', x, y, w, h)
  return self:_move(x, y):_line(x + w, y):_line(x + w, y + h):_line(x, y + h):_close()
end

--- A rectangle whose corners are quarter circles of radius `r`, clamped so
--- opposite corners never overlap.
--- @param x number
--- @param y number
--- @param w number
--- @param h number
--- @param r number
--- @return canvas.Path self
function Path:rounded_rect(x, y, w, h, r)
  options.numbers('path:rounded_rect', x, y, w, h, r)
  check_radii('path:rounded_rect', r)
  r = math.min(r, w / 2, h / 2)
  local hp = math.pi / 2
  self:_move(x + r, y)
  self:_elliptic_arc(x + w - r, y + r, r, r, -hp, 0)
  self:_elliptic_arc(x + w - r, y + h - r, r, r, 0, hp)
  self:_elliptic_arc(x + r, y + h - r, r, r, hp, 2 * hp)
  self:_elliptic_arc(x + r, y + r, r, r, 2 * hp, 3 * hp)
  return self:_close()
end

--- A closed ellipse, its axes turned by `rotation` radians.
--- @param cx number
--- @param cy number
--- @param rx number
--- @param ry number
--- @param rotation? number Defaults to 0.
--- @return canvas.Path self
function Path:ellipse(cx, cy, rx, ry, rotation)
  options.numbers('path:ellipse', cx, cy, rx, ry, rotation or 0)
  check_radii('path:ellipse', rx, ry)
  local cr, sr = math.cos(rotation or 0), math.sin(rotation or 0)
  self:_move(cx + rx * cr, cy + rx * sr)
  return self:_elliptic_arc(cx, cy, rx, ry, 0, 2 * math.pi, rotation):_close()
end

--- @param cx number
--- @param cy number
--- @param r number
--- @return canvas.Path self
function Path:circle(cx, cy, r)
  options.numbers('path:circle', cx, cy, r)
  check_radii('path:circle', r)
  self:_move(cx + r, cy)
  return self:_elliptic_arc(cx, cy, r, r, 0, 2 * math.pi):_close()
end

--- A closed subpath through `points`, each `{ x, y }`.
--- @param points number[][]
--- @return canvas.Path self
function Path:polygon(points)
  if type(points) ~= 'table' then error('path:polygon: expected a list of { x, y } points', 2) end
  for i, p in ipairs(points) do
    if type(p) ~= 'table' or type(p[1]) ~= 'number' or type(p[2]) ~= 'number' then
      error(('path:polygon: point %d must be { x, y }'):format(i), 2)
    end
    if i == 1 then
      self:_move(p[1], p[2])
    else
      self:_line(p[1], p[2])
    end
  end
  return self:_close()
end

--- A copy of this path with every point, control points included, mapped
--- through `t`. Named as an adjective because, unlike the builders, it leaves
--- this path unchanged.
--- @param t canvas.Transform
--- @return canvas.Path
function Path:transformed(t)
  local out = M.new()
  for i, op in ipairs(self._ops) do
    local copy = { op[1] }
    for k = 2, #op, 2 do
      copy[k], copy[k + 1] = t:apply(op[k], op[k + 1])
    end
    out._ops[i] = copy
  end
  if self._start then out._start = { t:apply(self._start[1], self._start[2]) } end
  return out
end

--------------------------------------------------------------------------------
-- SVG path data
--------------------------------------------------------------------------------

--- Append an elliptical arc in SVG's endpoint form, from the current point
--- `(x1, y1)` to `(x2, y2)`, following the SVG specification's conversion to
--- a center and angles (SVG 1.1, appendix F.6.5 and F.6.6).
--- @param path canvas.Path
local function svg_arc(path, x1, y1, rx, ry, rot_deg, large, sweep, x2, y2)
  if x1 == x2 and y1 == y2 then return end
  rx, ry = math.abs(rx), math.abs(ry)
  if rx == 0 or ry == 0 then
    path:_line(x2, y2)
    return
  end
  local phi = math.rad(rot_deg)
  local cp, sp = math.cos(phi), math.sin(phi)
  -- The midpoint between the ends, in the ellipse's unrotated frame.
  local hx, hy = (x1 - x2) / 2, (y1 - y2) / 2
  local x1p, y1p = cp * hx + sp * hy, -sp * hx + cp * hy
  -- Radii too small to span the ends grow until they just do.
  local lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
  if lambda > 1 then
    rx, ry = rx * math.sqrt(lambda), ry * math.sqrt(lambda)
  end
  local num = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p
  local den = rx * rx * y1p * y1p + ry * ry * x1p * x1p
  local coef = math.sqrt(math.max(0, num / den)) * (large == sweep and -1 or 1)
  local cxp, cyp = coef * rx * y1p / ry, -coef * ry * x1p / rx
  local cx = cp * cxp - sp * cyp + (x1 + x2) / 2
  local cy = sp * cxp + cp * cyp + (y1 + y2) / 2
  --- @return number
  local function angle(ux, uy, vx, vy) return math.atan2(ux * vy - uy * vx, ux * vx + uy * vy) end
  local ux, uy = (x1p - cxp) / rx, (y1p - cyp) / ry
  local vx, vy = (-x1p - cxp) / rx, (-y1p - cyp) / ry
  local theta = angle(1, 0, ux, uy)
  local delta = angle(ux, uy, vx, vy)
  if not sweep and delta > 0 then delta = delta - 2 * math.pi end
  if sweep and delta < 0 then delta = delta + 2 * math.pi end

  path:_elliptic_arc(cx, cy, rx, ry, theta, theta + delta, phi)
end

-- How many numbers each command takes per repetition.
local SVG_ARGS = { M = 2, L = 2, H = 1, V = 1, C = 6, S = 4, Q = 4, T = 2, A = 7, Z = 0 }

--- Append SVG path data, i.e. the contents of a `d` attribute: every command
--- in absolute (upper case) and relative (lower case) form, implicit repeats,
--- and compact numbers such as `-.5.5` or `1e1`. Relative commands continue
--- from the path's current point.
--- @param d string
--- @return canvas.Path self
function Path:svg(d)
  if type(d) ~= 'string' then error('path:svg: expected a string of SVG path data', 2) end
  local pos, len = 1, #d
  local function skip() pos = d:find('[^%s,]', pos) or len + 1 end
  --- @return number
  local function number()
    skip()
    local num = d:match('^[+-]?%d*%.?%d*', pos)
    if not num or not num:find '%d' then
      error(('path:svg: expected a number at position %d'):format(pos), 3)
    end
    local exp = d:match('^[eE][+-]?%d+', pos + #num) or ''
    pos = pos + #num + #exp
    return tonumber(num .. exp) --[[@as number]]
  end
  -- Arc flags are single digits, which SVG lets run together, as in `0 01`.
  --- @return boolean
  local function flag()
    skip()
    local c = d:sub(pos, pos)
    if c ~= '0' and c ~= '1' then
      error(('path:svg: expected an arc flag at position %d'):format(pos), 3)
    end
    pos = pos + 1
    return c == '1'
  end
  --- @return boolean
  local function another()
    skip()
    return pos <= len and d:find('^[%d.+-]', pos) ~= nil
  end

  -- Relative data continues from wherever the path already is.
  local x, y = self:_current()
  local sx, sy = x, y
  if self._start then
    sx, sy = self._start[1], self._start[2]
  end
  local qx, qy, cx2, cy2 -- last quadratic control, last cubic second control
  local cmd
  while true do
    skip()
    if pos > len then break end
    local c = d:sub(pos, pos)
    if not SVG_ARGS[c:upper()] then error(("path:svg: unknown command '%s'"):format(c), 2) end
    cmd = c
    pos = pos + 1
    local upper = cmd:upper()
    local rel = cmd ~= upper
    repeat
      local ox, oy = rel and x or 0, rel and y or 0
      -- S and T reflect a control point only right after a curve of their
      -- own kind, so every command but those clears the remembered ones.
      local lqx, lqy, lcx, lcy = qx, qy, cx2, cy2
      qx, qy, cx2, cy2 = nil, nil, nil, nil
      if upper == 'M' then
        x, y = ox + number(), oy + number()
        self:_move(x, y)
        sx, sy = x, y
        -- Further pairs after a moveto are linetos, of the same case.
        upper = 'L'
      elseif upper == 'L' then
        x, y = ox + number(), oy + number()
        self:_line(x, y)
      elseif upper == 'H' then
        x = ox + number()
        self:_line(x, y)
      elseif upper == 'V' then
        y = oy + number()
        self:_line(x, y)
      elseif upper == 'C' then
        local c1x, c1y, c2x, c2y = ox + number(), oy + number(), ox + number(), oy + number()
        x, y = ox + number(), oy + number()
        self:_cubic(c1x, c1y, c2x, c2y, x, y)
        cx2, cy2 = c2x, c2y
      elseif upper == 'S' then
        -- The first control reflects the previous cubic's second one.
        local c1x, c1y = x, y
        if lcx then
          c1x, c1y = 2 * x - lcx, 2 * y - lcy --[[@as number]]
        end
        local c2x, c2y = ox + number(), oy + number()
        x, y = ox + number(), oy + number()
        self:_cubic(c1x, c1y, c2x, c2y, x, y)
        cx2, cy2 = c2x, c2y
      elseif upper == 'Q' then
        local qcx, qcy = ox + number(), oy + number()
        x, y = ox + number(), oy + number()
        self:_quad(qcx, qcy, x, y)
        qx, qy = qcx, qcy
      elseif upper == 'T' then
        -- The control reflects the previous quadratic's control.
        local qcx, qcy = x, y
        if lqx then
          qcx, qcy = 2 * x - lqx, 2 * y - lqy --[[@as number]]
        end
        x, y = ox + number(), oy + number()
        self:_quad(qcx, qcy, x, y)
        qx, qy = qcx, qcy
      elseif upper == 'A' then
        local rx, ry, rot = number(), number(), number()
        local large, sweep = flag(), flag()
        local ex, ey = ox + number(), oy + number()
        svg_arc(self, x, y, rx, ry, rot, large, sweep, ex, ey)
        x, y = ex, ey
      else
        self:_close()
        x, y = sx, sy
        break
      end
    until not another()
  end
  return self
end

--------------------------------------------------------------------------------
-- Flattening
--------------------------------------------------------------------------------

--- A flattened subpath: its points as a flat `{ x1, y1, x2, y2, ... }` list,
--- and whether `close` ended it.
--- @class canvas.Polyline
--- @field closed? boolean
--- @field [integer] number

--- How far a flattened segment may stray from its curve, in pixels. Chords lie
--- inside the curve, so the stray shows up as lost coverage along the edge: at
--- a 32nd of a pixel, an edge pixel's alpha is off by at most 8 of 255 levels,
--- while a quarter pixel would leave a visibly thin, faint rim.
local TOLERANCE = 1 / 32
M.TOLERANCE = TOLERANCE

--- Flatten the path into polylines.
---
--- Curves are split into equal steps in their parameter. The step count comes
--- from Wang's formula, i.e. the bound a curve's second differences put on how
--- far a chord can bow away from it: for a quadratic n = sqrt(M / (4 tol)), and
--- for a cubic n = sqrt(3 M / (4 tol)), where M is the largest second
--- difference of the control points.
--- @param tolerance? number How far a chord may stray, in this path's units. Defaults to 1/32.
--- @return canvas.Polyline[]
function Path:flatten(tolerance)
  local tol = tolerance or TOLERANCE
  local lines = {} --- @type canvas.Polyline[]
  -- Every subpath opens with 'M', because the builders above start one
  -- whenever none is in progress, so `cur` is set before any other op.
  local cur --- @type canvas.Polyline
  local x, y = 0.0, 0.0
  for _, op in ipairs(self._ops) do
    local kind = op[1]
    if kind == 'M' then
      cur = { closed = false, op[2], op[3] }
      lines[#lines + 1] = cur
      x, y = op[2], op[3]
    elseif kind == 'L' then
      cur[#cur + 1], cur[#cur + 2] = op[2], op[3]
      x, y = op[2], op[3]
    elseif kind == 'Q' then
      local cx, cy, ex, ey = op[2], op[3], op[4], op[5]
      local m = math.sqrt((x - 2 * cx + ex) ^ 2 + (y - 2 * cy + ey) ^ 2)
      local n = math.max(1, math.ceil(math.sqrt(m / (4 * tol))))
      for i = 1, n do
        local t = i / n
        local s = 1 - t
        cur[#cur + 1] = s * s * x + 2 * s * t * cx + t * t * ex
        cur[#cur + 1] = s * s * y + 2 * s * t * cy + t * t * ey
      end
      x, y = ex, ey
    elseif kind == 'C' then
      local ax, ay, bx, by, ex, ey = op[2], op[3], op[4], op[5], op[6], op[7]
      local m = math.sqrt(
        math.max(
          (x - 2 * ax + bx) ^ 2 + (y - 2 * ay + by) ^ 2,
          (ax - 2 * bx + ex) ^ 2 + (ay - 2 * by + ey) ^ 2
        )
      )
      local n = math.max(1, math.ceil(math.sqrt(3 * m / (4 * tol))))
      for i = 1, n do
        local t = i / n
        local s = 1 - t
        local w0, w1, w2, w3 = s * s * s, 3 * s * s * t, 3 * s * t * t, t * t * t
        cur[#cur + 1] = w0 * x + w1 * ax + w2 * bx + w3 * ex
        cur[#cur + 1] = w0 * y + w1 * ay + w2 * by + w3 * ey
      end
      x, y = ex, ey
    else
      cur.closed = true
      x, y = cur[1], cur[2]
    end
  end
  return lines
end

--------------------------------------------------------------------------------
-- Stroking
--------------------------------------------------------------------------------

-- A stroke is a path of small closed pieces: one rectangle per segment, one
-- wedge per join on the outside of the turn, and one cap per open end. Filling
-- that path with the nonzero rule draws the stroke: where pieces overlap the
-- coverage saturates instead of stacking, so a translucent stroke stays evenly
-- translucent. Filling it even-odd would cut holes where pieces overlap.
--
-- Two details make that union exact rather than approximate:
--
-- 1. Every piece is wound the same way. A piece wound the other way would
--    cancel the winding of whatever it overlaps and cut a hole.
-- 2. Wedges and caps are built on the outer edges of the rectangles they touch,
--    so the edge a wedge shares with a rectangle is walked once in each
--    direction. The two walks cancel, which is what keeps a seam from showing as
--    a darker line where two antialiased edges would otherwise both count.

--- @class canvas.StrokeOpts
--- @field width? number Defaults to 1.
--- @field cap? 'butt'|'round'|'square' Defaults to `'butt'`.
--- @field join? 'miter'|'round'|'bevel' Defaults to `'miter'`.
--- @field miter_limit? number Longest miter, as a multiple of the width, before falling back to a bevel. Defaults to 4.
--- @field tolerance? number How far curves and round joins may stray, in path units. Defaults to 1/32, a 32nd of a pixel at scale 1; `stroke_path` divides it by its transform's largest stretch.

--- What `Path:stroke` accepts.
--- @type canvas.OptionSpec
M.STROKE_OPTIONS = {
  width = options.number { min = 0, default = 1 },
  cap = options.enum({ 'butt', 'round', 'square' }, 'butt'),
  join = options.enum({ 'miter', 'round', 'bevel' }, 'miter'),
  -- SVG requires at least 1: a miter is never shorter than half the width.
  miter_limit = options.number { min = 1, default = 4 },
  tolerance = options.number { above = 0, default = TOLERANCE },
}

--- Append a closed piece as a subpath, rewound if needed so that every piece
--- has a positive signed area.
--- @param out canvas.Path
--- @param pts canvas.Polyline
local function piece(out, pts)
  local n, twice = #pts, 0.0
  for i = 1, n, 2 do
    local j = i + 2 > n and 1 or i + 2
    twice = twice + pts[i] * pts[j + 1] - pts[j] * pts[i + 1]
  end
  if twice < 0 then
    local rev = {} --- @type canvas.Polyline
    for i = n - 1, 1, -2 do
      rev[#rev + 1], rev[#rev + 2] = pts[i], pts[i + 1]
    end
    pts = rev
  end
  out:_move(pts[1], pts[2])
  for i = 3, n, 2 do
    out:_line(pts[i], pts[i + 1])
  end
  out:_close()
end

--- Points of an arc around (cx, cy) from angle a0 to a1, endpoints excluded,
--- spaced so no chord strays more than `tol` from the circle.
--- @param pts number[]
--- @param tol number
local function arc_points(pts, cx, cy, r, a0, a1, tol)
  local step = 2 * math.acos(math.max(-1, 1 - tol / math.max(r, tol)))
  local n = math.max(1, math.ceil(math.abs(a1 - a0) / step))
  for i = 1, n - 1 do
    local a = a0 + (a1 - a0) * i / n
    pts[#pts + 1], pts[#pts + 2] = cx + r * math.cos(a), cy + r * math.sin(a)
  end
end

--- The join wedge at vertex (x, y) between unit directions d0 and d1.
--- @param out canvas.Path
--- @param hw number Half the width.
--- @param opts canvas.StrokeOpts
local function join(out, x, y, d0x, d0y, d1x, d1y, hw, opts, tol)
  local cross = d0x * d1y - d0y * d1x
  if math.abs(cross) < 1e-9 then return end
  -- The outer side of the turn is opposite the way it turns.
  local s = cross > 0 and -1 or 1
  local o0x, o0y = -d0y * s * hw, d0x * s * hw
  local o1x, o1y = -d1y * s * hw, d1x * s * hw
  local pts = { x, y, x + o0x, y + o0y }
  local kind = opts.join
  if kind == 'round' then
    local a0, a1 = math.atan2(o0y, o0x), math.atan2(o1y, o1x)
    if a1 - a0 > math.pi then a1 = a1 - 2 * math.pi end
    if a0 - a1 > math.pi then a1 = a1 + 2 * math.pi end
    arc_points(pts, x, y, hw, a0, a1, tol)
  elseif kind == 'miter' then
    -- The miter tip sits on the bisector of the two outer normals, at the
    -- distance where both offset edges meet: hw / cos(half the angle between
    -- the normals), which as a ratio to the width is 1 / sin(half the angle
    -- between the segments).
    local bx, by = o0x + o1x, o0y + o1y
    local blen = math.sqrt(bx * bx + by * by)
    local cos_half = blen / (2 * hw)
    if cos_half > 0 and 1 / cos_half <= opts.miter_limit then
      local dist = hw / cos_half
      pts[#pts + 1], pts[#pts + 2] = x + bx / blen * dist, y + by / blen * dist
    end
  end
  pts[#pts + 1], pts[#pts + 2] = x + o1x, y + o1y
  piece(out, pts)
end

--- The cap at endpoint (x, y), where (dx, dy) is the unit direction pointing out
--- of the line.
--- @param out canvas.Path
local function cap(out, x, y, dx, dy, hw, kind, tol)
  local nx, ny = -dy * hw, dx * hw
  if kind == 'square' then
    piece(out, {
      x + nx,
      y + ny,
      x + nx + dx * hw,
      y + ny + dy * hw,
      x - nx + dx * hw,
      y - ny + dy * hw,
      x - nx,
      y - ny,
    })
  elseif kind == 'round' then
    local pts = { x + nx, y + ny }
    local a = math.atan2(ny, nx)
    -- Sweep from one side through the outward direction to the other.
    local outward = (math.cos(a - math.pi / 2) * dx + math.sin(a - math.pi / 2) * dy) > 0 and -1
      or 1
    arc_points(pts, x, y, hw, a, a + outward * math.pi, tol)
    pts[#pts + 1], pts[#pts + 2] = x - nx, y - ny
    piece(out, pts)
  end
end

--- Drop consecutive duplicate points, which have no direction to stroke.
--- @param line canvas.Polyline
--- @return number[]
local function distinct(line)
  local pts = { line[1], line[2] } --- @type number[]
  for i = 3, #line, 2 do
    local px, py = pts[#pts - 1], pts[#pts]
    if math.abs(line[i] - px) > 1e-9 or math.abs(line[i + 1] - py) > 1e-9 then
      pts[#pts + 1], pts[#pts + 2] = line[i], line[i + 1]
    end
  end
  return pts
end

--- The outline of this path's stroke, as a new path of closed pieces whose
--- nonzero fill is the stroke.
--- @param opts? canvas.StrokeOpts
--- @return canvas.Path
function Path:stroke(opts)
  return M.stroke(self, options.check(opts, M.STROKE_OPTIONS, 'path:stroke'))
end

--- `Path:stroke` with its options already checked and their defaults filled
--- in, for `stroke_path`, which checks its own.
--- @param path canvas.Path
--- @param opts canvas.StrokeOpts Checked, with defaults filled in.
--- @return canvas.Path
function M.stroke(path, opts)
  local hw = opts.width --[[@as number]] / 2
  local cap_kind = opts.cap
  local tol = opts.tolerance --[[@as number]]
  local out = M.new()
  for _, line in ipairs(path:flatten(tol)) do
    local pts = distinct(line)
    local closed = line.closed
    if closed and #pts >= 6 then
      local n = #pts
      if math.abs(pts[1] - pts[n - 1]) < 1e-9 and math.abs(pts[2] - pts[n]) < 1e-9 then
        table.remove(pts)
        table.remove(pts)
      end
    end
    local n = math.floor(#pts / 2)
    if n == 1 then
      -- A zero-length line has no direction, so its caps alone make the dot:
      -- a circle for round caps, an axis-aligned square for square caps, as
      -- in the HTML canvas and Skia, and nothing for butt caps.
      local x, y = pts[1], pts[2]
      if cap_kind == 'round' then
        local dot = { x + hw, y } --- @type canvas.Polyline
        arc_points(dot, x, y, hw, 0, 2 * math.pi, tol)
        piece(out, dot)
      elseif cap_kind == 'square' then
        piece(out, { x - hw, y - hw, x + hw, y - hw, x + hw, y + hw, x - hw, y + hw })
      end
    else
      local segs = closed and n or n - 1
      local dirs, lens = {}, {} --- @type [number, number][], number[]
      for i = 0, segs - 1 do
        local j = (i + 1) % n
        local dx, dy = pts[j * 2 + 1] - pts[i * 2 + 1], pts[j * 2 + 2] - pts[i * 2 + 2]
        local len = math.sqrt(dx * dx + dy * dy)
        dirs[i], lens[i] = { dx / len, dy / len }, len
      end

      -- At a gentle vertex, such as one inside a flattened curve, the two
      -- segments share one mitered pair of offset points instead of meeting
      -- through a join. Separate rectangles would each poke a corner past the
      -- true inner edge there, which thickens a stroked curve by a sliver at
      -- every vertex. A vertex counts as gentle when the shared miter lands
      -- inside both segments on the inner side, and when it bulges past a
      -- round or bevel join by no more than the flattening tolerance.
      local shared = {} --- @type table<integer, [number, number]>
      for i = closed and 0 or 1, closed and n - 1 or n - 2 do
        local d0, d1 = dirs[(i - 1) % segs], dirs[i % segs]
        local cos_half = math.sqrt(math.max(0, (1 + d0[1] * d1[1] + d0[2] * d1[2]) / 2))
        if cos_half > 0 then
          local m = hw / cos_half
          local tan_half = math.sqrt(math.max(0, 1 - cos_half * cos_half)) / cos_half
          local fits = hw * tan_half <= math.min(lens[(i - 1) % segs], lens[i % segs])
          local excess = opts.join == 'miter' and 0 or m - hw
          if fits and excess <= tol and 1 / cos_half <= opts.miter_limit then
            local bx, by = -(d0[2] + d1[2]), d0[1] + d1[1]
            local blen = math.sqrt(bx * bx + by * by)
            shared[i] = { bx / blen * m, by / blen * m }
          end
        end
      end

      for i = 0, segs - 1 do
        local j = (i + 1) % n
        local ax, ay, bx, by = pts[i * 2 + 1], pts[i * 2 + 2], pts[j * 2 + 1], pts[j * 2 + 2]
        local nx, ny = -dirs[i][2] * hw, dirs[i][1] * hw
        local s0, s1 = shared[i] or { nx, ny }, shared[j] or { nx, ny }
        piece(out, {
          ax + s0[1],
          ay + s0[2],
          bx + s1[1],
          by + s1[2],
          bx - s1[1],
          by - s1[2],
          ax - s0[1],
          ay - s0[2],
        })
      end
      for i = closed and 0 or 1, closed and n - 1 or n - 2 do
        if not shared[i] then
          local d0, d1 = dirs[(i - 1) % segs], dirs[i % segs]
          join(out, pts[i * 2 + 1], pts[i * 2 + 2], d0[1], d0[2], d1[1], d1[2], hw, opts, tol)
        end
      end
      if not closed then
        local first, last = dirs[0], dirs[segs - 1]
        cap(out, pts[1], pts[2], -first[1], -first[2], hw, cap_kind, tol)
        cap(out, pts[n * 2 - 1], pts[n * 2], last[1], last[2], hw, cap_kind, tol)
      end
    end
  end
  return out
end

return M
