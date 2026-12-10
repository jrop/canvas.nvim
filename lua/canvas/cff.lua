--- CFF outlines for `canvas.font.truetype`: the `CFF ` table of an OpenType
--- font, and the Type 2 charstrings in it, drawn as paths in font units.

local Path = require 'canvas.path'

local M = {}

--------------------------------------------------------------------------------
-- Bytes
--------------------------------------------------------------------------------

--- The unsigned big-endian integer of `size` bytes at 0-based offset `pos`.
--- @param s string
--- @param pos integer
--- @param size integer
--- @return integer
local function uint(s, pos, size)
  if pos < 0 or pos + size > #s then error('font.truetype: truncated font data', 0) end
  local v = 0
  for i = pos + 1, pos + size do
    v = v * 256 + s:byte(i)
  end
  return v
end

--- @param v integer
--- @param bits integer
--- @return integer
local function signed(v, bits)
  local half = math.floor(2 ^ (bits - 1))
  return v >= half and v - 2 * half or v
end

--- An INDEX: `count` items, item `i` (0-based) spanning `starts[i + 1]` up
--- to `starts[i + 2]`, as 0-based offsets into the font.
--- @class canvas.CffIndex
--- @field count integer
--- @field starts integer[]

--- The INDEX at `pos`, and the offset just past it.
--- @param s string
--- @param pos integer
--- @return canvas.CffIndex
--- @return integer
local function read_index(s, pos)
  local count = uint(s, pos, 2)
  if count == 0 then return { count = 0, starts = {} }, pos + 2 end
  local size = uint(s, pos + 2, 1)
  local data = pos + 3 + (count + 1) * size - 1
  local starts = {}
  for i = 0, count do
    starts[i + 1] = data + uint(s, pos + 3 + i * size, size)
  end
  return { count = count, starts = starts }, starts[count + 1]
end

--- A DICT's operands by operator; a two-byte operator `12 x` is `1200 + x`.
--- @param s string
--- @param pos integer
--- @param stop integer
--- @return table<integer, number[]>
local function read_dict(s, pos, stop)
  local out, operands = {}, {} --- @type table<integer, number[]>, number[]
  while pos < stop do
    local b = uint(s, pos, 1)
    if b <= 21 then
      local op = b
      if b == 12 then
        op = 1200 + uint(s, pos + 1, 1)
        pos = pos + 1
      end
      out[op], operands = operands, {}
      pos = pos + 1
    elseif b == 28 then
      operands[#operands + 1] = signed(uint(s, pos + 1, 2), 16)
      pos = pos + 3
    elseif b == 29 then
      operands[#operands + 1] = signed(uint(s, pos + 1, 4), 32)
      pos = pos + 5
    elseif b == 30 then
      local digits = {}
      repeat
        pos = pos + 1
        local byte = uint(s, pos, 1)
        for _, nibble in ipairs { math.floor(byte / 16), byte % 16 } do
          digits[#digits + 1] = ({ [10] = '.', [11] = 'e', [12] = 'e-', [14] = '-', [15] = '' })[nibble]
            or nibble
        end
      until byte % 16 == 15 or math.floor(byte / 16) == 15
      operands[#operands + 1] = tonumber(table.concat(digits)) or 0
      pos = pos + 1
    elseif b <= 246 then
      operands[#operands + 1] = b - 139
      pos = pos + 1
    elseif b <= 250 then
      operands[#operands + 1] = (b - 247) * 256 + uint(s, pos + 1, 1) + 108
      pos = pos + 2
    else
      operands[#operands + 1] = -(b - 251) * 256 - uint(s, pos + 1, 1) - 108
      pos = pos + 2
    end
  end
  return out
end

--------------------------------------------------------------------------------
-- Table
--------------------------------------------------------------------------------

--- A parsed `CFF ` table. A CID-keyed font has one set of local
--- subroutines per font DICT, picked per glyph by FDSelect; any other font
--- has one set, in `subrs[1]`.
--- @class canvas.Cff
--- @field _s string Font bytes.
--- @field _charstrings canvas.CffIndex
--- @field _gsubrs canvas.CffIndex
--- @field _subrs canvas.CffIndex[]
--- @field _fdselect integer? Offset of the FDSelect data.

--- The local subroutines of the Private DICT that `entry` (a DICT's
--- `Private` operands: size and offset) points to.
--- @param s string
--- @param base integer
--- @param entry number[]?
--- @return canvas.CffIndex
local function local_subrs(s, base, entry)
  if not entry then return { count = 0, starts = {} } end
  local private = base + entry[2] --[[@as integer]]
  local subrs = read_dict(s, private, private + entry[1] --[[@as integer]])[19]
  if not subrs then return { count = 0, starts = {} } end
  return (
    read_index(s, private + subrs[1] --[[@as integer]])
  )
end

--- @param s string Font bytes.
--- @param base integer Offset of the `CFF ` table.
--- @return canvas.Cff
function M.parse(s, base)
  local _, at = read_index(s, base + uint(s, base + 2, 1))
  local tops
  tops, at = read_index(s, at)
  _, at = read_index(s, at)
  local gsubrs = read_index(s, at)
  local top = read_dict(s, tops.starts[1], tops.starts[2])
  local cff = {
    _s = s,
    _charstrings = (
      read_index(s, base + top[17][1] --[[@as integer]])
    ),
    _gsubrs = gsubrs,
    _subrs = {},
  }
  if not top[1236] then
    cff._subrs[1] = local_subrs(s, base, top[18])
    return cff
  end
  local fds = read_index(s, base + top[1236][1] --[[@as integer]])
  for i = 1, fds.count do
    local fd = read_dict(s, fds.starts[i], fds.starts[i + 1])
    cff._subrs[i] = local_subrs(s, base, fd[18])
  end
  cff._fdselect = base + top[1237][1] --[[@as integer]]
  return cff
end

--- The local subroutines glyph `gid` calls.
--- @param cff canvas.Cff
--- @param gid integer
--- @return canvas.CffIndex
local function subrs_of(cff, gid)
  local sel = cff._fdselect
  if not sel then return cff._subrs[1] end
  local s = cff._s
  if uint(s, sel, 1) == 0 then return cff._subrs[uint(s, sel + 1 + gid, 1) + 1] end
  local lo, hi = 0, uint(s, sel + 1, 2) - 1
  while lo < hi do
    local mid = math.ceil((lo + hi) / 2)
    if uint(s, sel + 3 + mid * 3, 2) <= gid then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return cff._subrs[uint(s, sel + 3 + lo * 3 + 2, 1) + 1]
end

--- The number a charstring adds to a subroutine number to index its INDEX.
--- @param index canvas.CffIndex
--- @return integer
local function bias(index)
  if index.count < 1240 then return 107 end
  if index.count < 33900 then return 1131 end
  return 32768
end

--------------------------------------------------------------------------------
-- Charstrings
--------------------------------------------------------------------------------

--- The state of one glyph's charstring as it runs: the operand stack, the
--- pen, the stem hints counted so far (which size each hint mask), whether
--- the advance width that may lead the first operator was dealt with, and
--- the path drawn.
--- @class canvas.CffRun
--- @field cff canvas.Cff
--- @field subrs canvas.CffIndex
--- @field stack number[]
--- @field n integer
--- @field x number
--- @field y number
--- @field stems integer
--- @field width_seen boolean
--- @field path canvas.Path

--- @param run canvas.CffRun
local function move(run, dx, dy)
  run.x, run.y = run.x + dx, run.y + dy
  run.path:_close():_move(run.x, run.y)
end

--- @param run canvas.CffRun
local function line(run, dx, dy)
  run.x, run.y = run.x + dx, run.y + dy
  run.path:_line(run.x, run.y)
end

--- @param run canvas.CffRun
local function curve(run, dxa, dya, dxb, dyb, dxc, dyc)
  local xa, ya = run.x + dxa, run.y + dya
  local xb, yb = xa + dxb, ya + dyb
  run.x, run.y = xb + dxc, yb + dyc
  run.path:_cubic(xa, ya, xb, yb, run.x, run.y)
end

--- The first operand an operator reads: 2 when the stack holds one more
--- operand than the operator takes, i.e. the glyph's advance width, which
--- only the first stack-clearing operator can carry.
--- @param run canvas.CffRun
--- @param extra boolean Whether the stack holds the width, if any is left.
--- @return integer
local function first_arg(run, extra)
  if run.width_seen then return 1 end
  run.width_seen = true
  return extra and 2 or 1
end

--- Lines whose direction alternates, starting horizontal when `horizontal`.
--- @param run canvas.CffRun
--- @param horizontal boolean
local function alternating_lines(run, horizontal)
  for i = 1, run.n do
    local d = run.stack[i]
    if horizontal then
      line(run, d, 0)
    else
      line(run, 0, d)
    end
    horizontal = not horizontal
  end
end

--- Curves whose tangents alternate between horizontal and vertical,
--- starting horizontal when `horizontal`; the last curve may take a fifth
--- operand for its final, otherwise zero, offset.
--- @param run canvas.CffRun
--- @param horizontal boolean
local function alternating_curves(run, horizontal)
  local st, i = run.stack, 1
  while i + 3 <= run.n do
    local last = run.n - i == 4 and st[i + 4] or 0
    if horizontal then
      curve(run, st[i], 0, st[i + 1], st[i + 2], last, st[i + 3])
    else
      curve(run, 0, st[i], st[i + 1], st[i + 2], st[i + 3], last)
    end
    horizontal = not horizontal
    i = i + 4
  end
end

--- Run the charstring from `pos` to `stop`, the glyph's or a subroutine's.
--- @param run canvas.CffRun
--- @param pos integer
--- @param stop integer
--- @param depth integer
--- @return boolean ended Whether `endchar` ended the glyph.
local function execute(run, pos, stop, depth)
  if depth > 10 then error('font.truetype: CFF subroutines nested too deeply', 0) end
  local s, st = run.cff._s, run.stack
  while pos < stop do
    local b = s:byte(pos + 1)
    pos = pos + 1
    if b >= 32 or b == 28 then
      local v
      if b <= 246 and b ~= 28 then
        v = b - 139
      elseif b <= 250 and b ~= 28 then
        v = (b - 247) * 256 + uint(s, pos, 1) + 108
        pos = pos + 1
      elseif b <= 254 and b ~= 28 then
        v = -(b - 251) * 256 - uint(s, pos, 1) - 108
        pos = pos + 1
      elseif b == 28 then
        v = signed(uint(s, pos, 2), 16)
        pos = pos + 2
      else
        v = signed(uint(s, pos, 4), 32) / 65536
        pos = pos + 4
      end
      run.n = run.n + 1
      st[run.n] = v
    elseif b == 10 or b == 29 then
      local index = b == 10 and run.subrs or run.cff._gsubrs
      local i = st[run.n] + bias(index)
      run.n = run.n - 1
      if i < 0 or i >= index.count then
        error('font.truetype: CFF subroutine number out of range', 0)
      end
      if execute(run, index.starts[i + 1], index.starts[i + 2], depth + 1) then return true end
    elseif b == 11 then
      return false
    else
      local op = b
      if b == 12 then
        op = 1200 + uint(s, pos, 1)
        pos = pos + 1
      end
      if op == 1 or op == 3 or op == 18 or op == 23 then
        local a = first_arg(run, run.n % 2 == 1)
        run.stems = run.stems + math.floor((run.n - a + 1) / 2)
      elseif op == 19 or op == 20 then
        local a = first_arg(run, run.n % 2 == 1)
        run.stems = run.stems + math.floor((run.n - a + 1) / 2)
        pos = pos + math.ceil(run.stems / 8)
      elseif op == 21 then
        local a = first_arg(run, run.n > 2)
        move(run, st[a], st[a + 1])
      elseif op == 22 then
        move(run, st[first_arg(run, run.n > 1)], 0)
      elseif op == 4 then
        move(run, 0, st[first_arg(run, run.n > 1)])
      elseif op == 14 then
        local a = first_arg(run, run.n % 2 == 1)
        if run.n - a + 1 >= 4 then
          error('font.truetype: CFF accented glyphs (seac) are not supported', 0)
        end
        run.path:_close()
        return true
      elseif op == 5 then
        for i = 1, run.n - 1, 2 do
          line(run, st[i], st[i + 1])
        end
      elseif op == 6 or op == 7 then
        alternating_lines(run, op == 6)
      elseif op == 8 then
        for i = 1, run.n - 5, 6 do
          curve(run, st[i], st[i + 1], st[i + 2], st[i + 3], st[i + 4], st[i + 5])
        end
      elseif op == 24 then
        local i = 1
        while i + 7 <= run.n do
          curve(run, st[i], st[i + 1], st[i + 2], st[i + 3], st[i + 4], st[i + 5])
          i = i + 6
        end
        line(run, st[i], st[i + 1])
      elseif op == 25 then
        local i = 1
        while i + 7 <= run.n do
          line(run, st[i], st[i + 1])
          i = i + 2
        end
        curve(run, st[i], st[i + 1], st[i + 2], st[i + 3], st[i + 4], st[i + 5])
      elseif op == 26 then
        local i, dx = 1, 0.0
        if run.n % 2 == 1 then
          i, dx = 2, st[1]
        end
        while i + 3 <= run.n do
          curve(run, dx, st[i], st[i + 1], st[i + 2], 0, st[i + 3])
          i, dx = i + 4, 0
        end
      elseif op == 27 then
        local i, dy = 1, 0.0
        if run.n % 2 == 1 then
          i, dy = 2, st[1]
        end
        while i + 3 <= run.n do
          curve(run, st[i], dy, st[i + 1], st[i + 2], st[i + 3], 0)
          i, dy = i + 4, 0
        end
      elseif op == 30 or op == 31 then
        alternating_curves(run, op == 31)
      elseif op == 1234 then
        curve(run, st[1], 0, st[2], st[3], st[4], 0)
        curve(run, st[5], 0, st[6], -st[3], st[7], 0)
      elseif op == 1235 then
        curve(run, st[1], st[2], st[3], st[4], st[5], st[6])
        curve(run, st[7], st[8], st[9], st[10], st[11], st[12])
      elseif op == 1236 then
        curve(run, st[1], st[2], st[3], st[4], st[5], 0)
        curve(run, st[6], 0, st[7], st[8], st[9], -(st[2] + st[4] + st[8]))
      elseif op == 1237 then
        local dx = st[1] + st[3] + st[5] + st[7] + st[9]
        local dy = st[2] + st[4] + st[6] + st[8] + st[10]
        if math.abs(dx) > math.abs(dy) then
          dx, dy = st[11], -dy
        else
          dx, dy = -dx, st[11]
        end
        curve(run, st[1], st[2], st[3], st[4], st[5], st[6])
        curve(run, st[7], st[8], st[9], st[10], dx, dy)
      else
        local name = op >= 1200 and ('12 %d'):format(op - 1200) or tostring(op)
        error(('font.truetype: CFF charstring operator %s is not supported'):format(name), 0)
      end
      run.n = 0
    end
  end
  return false
end

--- Glyph `gid`'s outline in font units, y up.
--- @param cff canvas.Cff
--- @param gid integer
--- @return canvas.Path
function M.glyph_path(cff, gid)
  local path = Path.new()
  local charstrings = cff._charstrings
  if gid >= charstrings.count then return path end
  --- @type canvas.CffRun
  local run = {
    cff = cff,
    subrs = subrs_of(cff, gid),
    stack = {},
    n = 0,
    x = 0,
    y = 0,
    stems = 0,
    width_seen = false,
    path = path,
  }
  execute(run, charstrings.starts[gid + 1], charstrings.starts[gid + 2], 0)
  return path:_close()
end

return M
