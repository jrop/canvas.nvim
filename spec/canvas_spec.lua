--- @diagnostic disable: assign-type-mismatch
--- @diagnostic disable: call-non-callable
--- @diagnostic disable: duplicate-require
--- @diagnostic disable: duplicate-set-field
--- @diagnostic disable: missing-fields
--- @diagnostic disable: need-check-nil
--- @diagnostic disable: param-type-mismatch
--- @diagnostic disable: return-type-mismatch
--- @diagnostic disable: type-not-found
--- @diagnostic disable: undefined-field
--- @diagnostic disable: unresolved-require
--- @diagnostic disable: unused

--- Tests for the pure-Lua canvas and PNG encoder.
---
--- Runs in-process (host) nvim: nothing here depends on real autocmds, timing,
--- or window geometry. The PNG assertions decode what the encoder produced, so
--- a malformed stream fails here rather than silently painting nothing in a
--- terminal.
local Canvas = require 'canvas'
local Color = Canvas.Color

-- Under `busted --coverage`, luacov's tick interval flushes every 100 hits, but
-- the parent test process exits through Neovim rather than Lua's os.exit, so
-- the final partial batch would be lost without this save.
if package.loaded['luacov.runner'] then
  ---@type { save_stats: fun() }
  local runner = package.loaded['luacov.runner']
  ---@diagnostic disable-next-line: undefined-global
  vim.api.nvim_create_autocmd('VimLeavePre', {
    callback = function() runner.save_stats() end,
  })
end

--- Read a pixel as four channels for compact assertions.
--- @param c canvas.Canvas
--- @return number r
--- @return number g
--- @return number b
--- @return number a
local function rgba(c, x, y)
  local color = c:get(x, y)
  return color.r, color.g, color.b, color.a
end

--- Build a color for the many fixture call sites.
--- @return canvas.Color
local function rgb(r, g, b, a) return Color.rgb(r, g, b, a) end

--------------------------------------------------------------------------------
-- PNG DECODER (test-only)
--------------------------------------------------------------------------------
-- Deliberately independent of the encoder: it walks chunks, inflates the
-- fixed-Huffman stream with a from-scratch bit reader, and reverses the PNG
-- filters. Sharing code with the encoder would let a symmetric bug pass.

--- @param s string
--- @return table
local function read_chunks(s)
  assert.are.same('\137PNG\r\n\26\n', s:sub(1, 8), 'PNG magic')
  local pos = 9
  local out = {}
  while pos <= #s do
    local len = s:byte(pos) * 0x1000000
      + s:byte(pos + 1) * 0x10000
      + s:byte(pos + 2) * 0x100
      + s:byte(pos + 3)
    local ty = s:sub(pos + 4, pos + 7)
    local data = s:sub(pos + 8, pos + 7 + len)
    out[#out + 1] = { type = ty, data = data }
    pos = pos + 12 + len
  end
  assert.are.same('IEND', out[#out].type, 'last chunk is IEND')
  return out
end

--- Build a canonical Huffman decode table from code lengths.
--- @param lengths integer[]
--- @return table
local function huff_table(lengths)
  local maxbits = 0
  for _, l in ipairs(lengths) do
    if l > maxbits then maxbits = l end
  end
  local bl_count = {}
  for i = 0, maxbits do
    bl_count[i] = 0
  end
  for _, l in ipairs(lengths) do
    if l > 0 then bl_count[l] = bl_count[l] + 1 end
  end
  local next_code = {}
  local code = 0
  for bits = 1, maxbits do
    code = (code + (bl_count[bits - 1] or 0)) * 2
    next_code[bits] = code
  end
  local map = {}
  for sym, l in ipairs(lengths) do
    if l > 0 then
      map[l] = map[l] or {}
      map[l][next_code[l]] = sym - 1
      next_code[l] = next_code[l] + 1
    end
  end
  return map
end

local FIXED_LIT = {}
for i = 0, 143 do
  FIXED_LIT[i + 1] = 8
end
for i = 144, 255 do
  FIXED_LIT[i + 1] = 9
end
for i = 256, 279 do
  FIXED_LIT[i + 1] = 7
end
for i = 280, 287 do
  FIXED_LIT[i + 1] = 8
end
local FIXED_DIST = {}
for i = 1, 32 do
  FIXED_DIST[i] = 5
end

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

--- Inflate a zlib stream containing one or more stored or fixed-Huffman blocks.
--- @param s string
--- @return string
local function inflate(s)
  assert.are.same(0x78, s:byte(1), 'zlib CMF')
  local pos = 3
  local reader = { s = s, bitpos = (pos - 1) * 8 }

  local function bits(n)
    local v = 0
    for i = 0, n - 1 do
      local bp = reader.bitpos
      local byte = s:byte(math.floor(bp / 8) + 1)
      assert.is_not_nil(byte, 'ran off the end of the deflate stream')
      local b = math.floor(byte / (2 ^ (bp % 8))) % 2
      v = v + b * (2 ^ i)
      reader.bitpos = bp + 1
    end
    return v
  end

  local function align()
    local rem = reader.bitpos % 8
    if rem ~= 0 then reader.bitpos = reader.bitpos + (8 - rem) end
  end

  local fixed_lit = huff_table(FIXED_LIT)
  local fixed_dist = huff_table(FIXED_DIST)

  --- @param table_ table
  --- @param maxbits integer
  --- @return integer
  local function decode(table_, maxbits)
    local code = 0
    for l = 1, maxbits do
      code = code * 2 + bits(1)
      local row = table_[l]
      if row and row[code] ~= nil then return row[code] end
    end
    error 'invalid Huffman code'
  end

  local out = {}
  while true do
    local final = bits(1)
    local btype = bits(2)
    if btype == 0 then
      align()
      local bytepos = math.floor(reader.bitpos / 8) + 1
      local len = s:byte(bytepos) + s:byte(bytepos + 1) * 256
      reader.bitpos = (bytepos + 3) * 8
      for k = 0, len - 1 do
        out[#out + 1] = string.char(s:byte(math.floor(reader.bitpos / 8) + 1 + k))
      end
      reader.bitpos = reader.bitpos + len * 8
    elseif btype == 1 then
      while true do
        local sym = decode(fixed_lit, 9)
        if sym == 256 then break end
        if sym < 256 then
          out[#out + 1] = string.char(sym)
        else
          local li = sym - 256
          assert.is_true(li >= 1 and li <= 29, 'length symbol in range')
          local len = LEN_BASE[li] + bits(LEN_EXTRA[li])
          local dsym = decode(fixed_dist, 5)
          local dist = DIST_BASE[dsym + 1] + bits(DIST_EXTRA[dsym + 1])
          -- 1-based: distance 1 is the most recent byte, at out[#out].
          local start = #out - dist + 1
          assert.is_true(start >= 1, 'back-reference within output')
          for k = 0, len - 1 do
            out[#out + 1] = out[start + k]
          end
        end
      end
    else
      error('unsupported deflate block type ' .. btype)
    end
    if final == 1 then break end
  end
  return table.concat(out)
end

--- @param s string
--- @return integer
local function adler32_check(s)
  local a, b = 1, 0
  for i = 1, #s do
    a = (a + s:byte(i)) % 65521
    b = (b + a) % 65521
  end
  return b * 0x10000 + a
end

--- Decode a PNG produced by the canvas: returns width, height, color type,
--- and the raw scanline bytes after unfiltering.
--- @param png string
--- @return table
local function decode_png(png)
  local chunks = read_chunks(png)
  local ihdr = chunks[1]
  assert.are.same('IHDR', ihdr.type)
  local w = ihdr.data:byte(1) * 0x1000000
    + ihdr.data:byte(2) * 0x10000
    + ihdr.data:byte(3) * 0x100
    + ihdr.data:byte(4)
  local h = ihdr.data:byte(5) * 0x1000000
    + ihdr.data:byte(6) * 0x10000
    + ihdr.data:byte(7) * 0x100
    + ihdr.data:byte(8)
  local depth, ctype = ihdr.data:byte(9), ihdr.data:byte(10)
  assert.are.same(8, depth, 'bit depth')

  local idat, plte
  for i = 2, #chunks do
    if chunks[i].type == 'IDAT' then idat = chunks[i].data end
    if chunks[i].type == 'PLTE' then plte = chunks[i].data end
  end
  assert.is_not_nil(idat, 'IDAT present')

  local raw = inflate(idat)
  -- Verify the trailing Adler32 so a corrupt stream cannot pass as valid.
  local tail = idat:sub(-4)
  local checksum = tail:byte(1) * 0x1000000
    + tail:byte(2) * 0x10000
    + tail:byte(3) * 0x100
    + tail:byte(4)
  assert.are.same(adler32_check(raw), checksum, 'Adler32 matches decoded data')

  local bpp = (ctype == 3 and 1) or (ctype == 6 and 4) or 3
  local stride = w * bpp
  local rows = {}
  local prev = {}
  for y = 0, h - 1 do
    local base = y * (stride + 1)
    local ftype = raw:byte(base + 1)
    local row = {}
    for x = 1, stride do
      local cur = raw:byte(base + 1 + x)
      local left = x > 1 and row[x - 1] or 0
      local up = prev[x] or 0
      local ul = (x > 1 and prev[x - 1]) or 0
      local v
      if ftype == 0 then
        v = cur
      elseif ftype == 1 then
        v = (cur + left) % 256
      elseif ftype == 2 then
        v = (cur + up) % 256
      elseif ftype == 3 then
        v = (cur + math.floor((left + up) / 2)) % 256
      else
        local p = left + up - ul
        local pa, pb, pc = math.abs(p - left), math.abs(p - up), math.abs(p - ul)
        local pred = (pa <= pb and pa <= pc) and left or (pb <= pc and up or ul)
        v = (cur + pred) % 256
      end
      row[x] = v
    end
    rows[y + 1] = row
    prev = row
  end

  return { w = w, h = h, ctype = ctype, depth = depth, rows = rows, plte = plte }
end

--- Run `fn` but fail if it does not return promptly.
---
--- A non-terminating draw loop cannot be observed as a failed assertion: it takes
--- the whole runner down with it, so the failure shows up as a hung CI job with no
--- test name attached. Counting VM instructions bounds the damage to one test, and
--- the budget is generous enough that correctness, not speed, is what it measures.
--- @param fn fun()
local function with_instruction_budget(fn)
  local INSTRUCTION_BUDGET = 4000000
  local TICK = 1000
  local max_ticks = INSTRUCTION_BUDGET / TICK
  local ticks = 0
  -- A compiled trace runs without calling debug hooks, so the JIT is off for the
  -- duration: otherwise the loop under test could spin inside a trace and the
  -- budget would never be looked at.
  local was_on = jit.status()
  jit.off()
  debug.sethook(function()
    ticks = ticks + 1
    if ticks > max_ticks then
      debug.sethook()
      error(('did not terminate within %d VM instructions'):format(INSTRUCTION_BUDGET), 0)
    end
  end, '', TICK)
  local ok, err = pcall(fn)
  debug.sethook()
  if was_on then jit.on() end
  assert(ok, err)
end

--------------------------------------------------------------------------------
-- TESTS
--------------------------------------------------------------------------------

describe('canvas: pixel buffer', function()
  it('creates a buffer with the requested size and initial color', function()
    local c = Canvas.new(4, 3, rgb(10, 20, 30))
    assert.are.same(4, c.w)
    assert.are.same(3, c.h)
    assert.are.same(#c.data, 4 * 3 * 4)
    local r0, g0, b0, a0 = rgba(c, 0, 0)
    assert.are.same(10, r0)
    assert.are.same(20, g0)
    assert.are.same(30, b0)
    assert.are.same(255, a0)
    -- The initial color fills the whole buffer, including the last pixel.
    local r1, g1, b1, a1 = rgba(c, 3, 2)
    assert.are.same(10, r1)
    assert.are.same(20, g1)
    assert.are.same(30, b1)
    assert.are.same(255, a1)
  end)

  it('clips writes and reads outside the buffer', function()
    local c = Canvas.new(2, 2)
    c:set(-1, 0, rgb(255, 0, 0))
    c:set(0, -1, rgb(255, 0, 0))
    c:set(2, 0, rgb(255, 0, 0))
    c:set(0, 2, rgb(255, 0, 0))
    for y = 0, 1 do
      for x = 0, 1 do
        assert.are.same(0, c:get(x, y).r)
      end
    end
    assert.are.same(0, c:get(99, 99).r)
  end)

  it('saturates additive blending instead of wrapping', function()
    local c = Canvas.new(1, 1, rgb(200, 200, 200))
    c:add(0, 0, rgb(100, 100, 100))
    assert.are.same(255, c:get(0, 0).r)
  end)

  it('composites source-over with straight alpha', function()
    local c = Canvas.new(1, 1, rgb(0, 0, 255, 255))
    c:blend(0, 0, rgb(255, 0, 0, 128))
    local r, g, b, a = rgba(c, 0, 0)
    assert.are.same(255, a)
    assert.are.same(0, g)
    assert.is_true(r > 100 and r < 160, 'red is blended, got ' .. r)
    assert.is_true(b > 100 and b < 160, 'blue is blended, got ' .. b)
  end)

  it('adds light at full colour while accumulating coverage', function()
    local c = Canvas.new(1, 1, rgb(0, 0, 0, 0))
    c:add(0, 0, rgb(255, 255, 255, 64))
    local r, _, _, a = rgba(c, 0, 0)
    assert.are.same(255, r, 'the halo stays bright')
    assert.is_true(math.abs(a - 64) < 1e-9, 'coverage is 64, got ' .. a)

    c:add(0, 0, rgb(255, 255, 255, 64))
    local _, _, _, a2 = rgba(c, 0, 0)
    assert.is_true(math.abs(a2 - 128) < 1e-9, 'coverage accumulates to 128, got ' .. a2)
  end)

  it('keeps opacity and brightness independent', function()
    local c = Canvas.new(1, 1, rgb(200, 100, 50, 200))
    c:fade(0.5)
    local r, _, _, a = rgba(c, 0, 0)
    assert.are.same(200, r, 'fade leaves colour alone')
    assert.is_true(math.abs(a - 100) < 1e-9, 'fade halves alpha, got ' .. a)

    c:dim(0.5)
    r = c:get(0, 0).r
    a = c:get(0, 0).a
    assert.are.same(100, r, 'dim halves colour')
    assert.is_true(math.abs(a - 100) < 1e-9, 'dim leaves alpha alone, got ' .. a)
  end)

  it('fills discs with a per-pixel shader', function()
    local c = Canvas.new(11, 11)
    c:disc_span(
      5.5,
      5.5,
      5,
      function(_, _, nx, ny) return rgb(255 * (nx + 1) / 2, 0, 255 * (ny + 1) / 2) end
    )
    -- Center is inside, the corner is well outside the radius.
    local cr, _, cb = rgba(c, 5, 5)
    assert.is_true(cr > 100 and cb > 100)
    assert.are.same(0, c:get(0, 0).r)
  end)

  it('draws connected lines at steep slopes', function()
    local c = Canvas.new(10, 10)
    c:line(0, 0, 2, 9, rgb(255, 255, 255))
    -- Every row from 0..9 must be touched, or the line is dashed.
    for y = 0, 9 do
      local touched = false
      for x = 0, 9 do
        if c:get(x, y).r == 255 then touched = true end
      end
      assert.is_true(touched, 'row ' .. y .. ' has no pixel')
    end
  end)

  it('rounds fractional endpoints so a projected line terminates', function()
    -- Bresenham steps in unit increments and only stops when the cursor lands
    -- exactly on the endpoint, so a fractional endpoint is stepped over and the
    -- loop never terminates. Camera:project returns floats, which makes this the
    -- natural way to feed a line, so the rounding has to happen inside.
    --
    -- The budget is what turns a hang into a named failure: without it this test
    -- would stall the whole runner instead of reporting anything.
    local c = Canvas.new(10, 10)
    with_instruction_budget(function() c:line(0, 0, 2.4, 9.3, rgb(255, 255, 255)) end)
    -- Rounded to (0,0)..(2,9): the same line the integer call above draws.
    for y = 0, 9 do
      local touched = false
      for x = 0, 9 do
        if c:get(x, y).r == 255 then touched = true end
      end
      assert.is_true(touched, 'row ' .. y .. ' has no pixel')
    end
    assert.are.same(255, c:get(2, 9).r, 'the far endpoint is reached, not stepped past')
  end)

  it('rounds to the nearest pixel rather than truncating', function()
    -- Truncation would pull every projected point up and to the left by most of
    -- a pixel; rounding keeps a line symmetric about its true position.
    local c = Canvas.new(10, 10)
    c:line(0.6, 4.6, 9.4, 4.4, rgb(255, 255, 255))
    assert.are.same(255, c:get(1, 5).r, 'x=0.6 rounds to 1, y=4.6 rounds to 5')
    assert.are.same(255, c:get(9, 4).r, 'x=9.4 rounds to 9, y=4.4 rounds to 4')
    assert.are.same(0, c:get(0, 4).r, 'nothing is drawn at the truncated corner')
  end)

  it('draws one pixel for a line whose endpoints round together', function()
    -- A sub-pixel line collapses to a point; without the early return the loop
    -- body would run once and the exit test would pass anyway, but the explicit
    -- case documents that the degenerate form is intentional.
    local c = Canvas.new(4, 4)
    c:line(1.2, 1.2, 0.8, 0.8, rgb(255, 255, 255))
    assert.are.same(255, c:get(1, 1).r)
  end)

  it('bilinearly upscales a source buffer', function()
    local src = Canvas.new(2, 2)
    src:set(0, 0, rgb(255, 0, 0))
    src:set(1, 0, rgb(0, 255, 0))
    src:set(0, 1, rgb(0, 0, 255))
    src:set(1, 1, rgb(255, 255, 255))
    local dst = Canvas.new(4, 4)
    dst:blit_scaled(src)
    -- A midpoint between red and green must be a blend of both.
    local color = dst:get(1, 1)
    assert.is_true(color.r > 20 and color.r < 235, 'red is blended, got ' .. color.r)
    assert.is_true(color.g > 20 and color.g < 235, 'green is blended, got ' .. color.g)
  end)

  it('resizes in place and clears', function()
    local c = Canvas.new(2, 2, rgb(255, 255, 255))
    c:resize(3, 1)
    assert.are.same(3, c.w)
    assert.are.same(1, c.h)
    assert.are.same(0, c:get(0, 0).r)
    c:clear(rgb(1, 2, 3))
    assert.are.same(1, c:get(2, 0).r)
  end)

  it('maps HSV primaries correctly', function()
    local color = Color.hsv(0, 1, 1)
    assert.are.same(255, color.r)
    assert.are.same(0, color.g)
    local color2 = Color.hsv(1 / 3, 1, 1)
    assert.are.same(255, math.floor(color2.g + 0.5))
    assert.are.same(0, math.floor(color2.r + 0.5))
  end)

  it('defaults color alpha to opaque and mixes every channel', function()
    local red = Color.rgb(255, 0, 0)
    assert.are.same(255, red.a)
    local mixed = Color.mix(red, Color.rgb(0, 0, 255, 0), 0.5)
    assert.are.same(128, math.floor(mixed.r + 0.5))
    assert.are.same(0, math.floor(mixed.g + 0.5))
    assert.are.same(128, math.floor(mixed.b + 0.5))
    assert.are.same(128, math.floor(mixed.a + 0.5))
  end)

  it('exposes Color and Math through the canvas instance', function()
    local c = Canvas.new(1, 1)
    assert.are.same(Color, c.Color)
    assert.are.same(Canvas.Math, c.Math)
  end)

  it('is deterministic in its noise functions', function()
    assert.are.same(Canvas.noise(1.5, 2.5, 7), Canvas.noise(1.5, 2.5, 7))
    assert.are_not.same(Canvas.noise(1.5, 2.5, 7), Canvas.noise(1.5, 2.5, 8))
    local n = Canvas.fbm(0.3, 0.9, 4, 1)
    assert.is_true(n >= 0 and n <= 1, 'fbm stays in range, got ' .. n)
  end)
end)

describe('canvas: PNG encoding', function()
  it('encodes a palette image at the requested size', function()
    local c = Canvas.new(9, 5)
    c:clear(rgb(200, 40, 10))
    local decoded = decode_png(c:png())
    assert.are.same(9, decoded.w)
    assert.are.same(5, decoded.h)
    assert.are.same(3, decoded.ctype, 'color type 3 = palette')
    -- 256 entries: the 6x6x6 cube plus the gray ramp.
    assert.are.same(256 * 3, #decoded.plte)
  end)

  it('encodes a truecolor image when asked', function()
    local c = Canvas.new(6, 4)
    c:clear(rgb(12, 34, 56))
    local decoded = decode_png(c:png { truecolor = true })
    assert.are.same(2, decoded.ctype, 'color type 2 = RGB')
    -- Every pixel must round-trip to the exact color: truecolor must not
    -- silently fall through the palette quantizer.
    for y = 1, 4 do
      for x = 1, 6 * 3, 3 do
        assert.are.same(12, decoded.rows[y][x])
        assert.are.same(34, decoded.rows[y][x + 1])
        assert.are.same(56, decoded.rows[y][x + 2])
      end
    end
  end)

  it('round-trips exact palette colors without dithering', function()
    -- Solid blocks of palette-exact colors must decode to those exact colors:
    -- if the index math were off by a stride, adjacent pixels would differ.
    local c = Canvas.new(7, 7)
    c:clear(rgb(51, 102, 153)) -- cube cell (1, 2, 3) with 51-step levels
    local decoded = decode_png(c:png { dither = false })
    local plte = decoded.plte
    for y = 1, 7 do
      for x = 1, 7 do
        local idx = decoded.rows[y][x]
        local r = plte:byte(idx * 3 + 1)
        local g = plte:byte(idx * 3 + 2)
        local b = plte:byte(idx * 3 + 3)
        assert.are.same(51, r)
        assert.are.same(102, g)
        assert.are.same(153, b)
      end
    end
  end)

  it('keeps a dark gradient smooth by using the gray ramp', function()
    -- A 6-level cube would band an 0..255 gradient into six steps. The gray
    -- ramp must give substantially more distinct values than that.
    local c = Canvas.new(256, 1)
    for x = 0, 255 do
      c:set(x, 0, rgb(x, x, x))
    end
    local decoded = decode_png(c:png { dither = false })
    local seen = {}
    for x = 1, 256 do
      seen[decoded.rows[1][x]] = true
    end
    local distinct = 0
    for _ in pairs(seen) do
      distinct = distinct + 1
    end
    assert.is_true(distinct >= 40, 'expected >=40 gray levels, got ' .. distinct)
  end)

  it('compresses a flat frame far below its raw size', function()
    local c = Canvas.new(160, 96)
    c:clear(rgb(8, 8, 16))
    local png = c:png()
    assert.is_true(#png < 2000, 'flat frame should compress hard, got ' .. #png .. ' bytes')
  end)

  it('produces a decodable frame for every scene primitive', function()
    -- Smoke test: exercise the drawing API together, then decode, so a stride
    -- bug in any primitive's clipping shows up as a malformed PNG.
    local c = Canvas.new(40, 24)
    c:shade(function(_, _, u, v) return rgb(255 * u, 255 * v, 64) end)
    c:fill_rect(4, 4, 10, 6, rgb(255, 255, 255))
    c:rect(0, 0, 40, 24, rgb(0, 255, 0))
    c:disc(30, 12, 8, rgb(255, 0, 0))
    c:splat(10, 10, 6, rgb(0, 0, 255), 0.8)
    c:line(0, 23, 39, 0, rgb(255, 255, 0))
    c:vline(20, 0, 23, rgb(255, 0, 255))
    c:hline(0, 39, 12, rgb(0, 255, 255))
    c:blend(5, 5, rgb(255, 255, 0, 128))
    local decoded = decode_png(c:png())
    assert.are.same(40, decoded.w)
    assert.are.same(24, decoded.h)
    assert.are.same(24, #decoded.rows)
  end)

  it('writes a file that starts with the PNG signature', function()
    local c = Canvas.new(4, 4, rgb(1, 2, 3))
    local path = os.tmpname() .. '.png'
    c:save(path)
    local f = assert(io.open(path, 'rb'))
    local head = f:read(8)
    f:close()
    os.remove(path)
    assert.are.same('\137PNG\r\n\26\n', head)
  end)
end)

describe('canvas: polygons and transparency', function()
  it('fills a convex polygon and leaves the outside untouched', function()
    local c = Canvas.new(20, 20)
    c:fill_polygon(
      { { 2, 2 }, { 17, 2 }, { 17, 17 }, { 2, 17 } },
      function() return rgb(255, 0, 0) end
    )
    -- Inside is painted, well outside is not.
    assert.are.same(255, c:get(9, 9).r)
    assert.are.same(0, c:get(0, 0).r)
    assert.are.same(0, c:get(19, 19).r)
  end)

  it('fills a triangle without filling its bounding box corners', function()
    -- A triangle's bbox has empty corners; a buggy scan would fill them.
    local c = Canvas.new(20, 20)
    c:fill_polygon({ { 0, 0 }, { 19, 0 }, { 0, 19 } }, function() return rgb(255, 255, 255) end)
    assert.are.same(255, c:get(1, 1).r, 'near the filled corner')
    assert.are.same(0, c:get(18, 18).r, 'opposite bbox corner stays empty')
  end)

  it('encodes RGBA with alpha 0 where nothing was painted', function()
    local c = Canvas.new(8, 4)
    c:transparent()
    c:fill_rect(2, 1, 3, 2, rgb(255, 255, 255))
    local decoded = decode_png(c:png())
    assert.are.same(6, decoded.ctype, 'color type 6 = RGBA')
    -- Decoded rows are 1-based byte arrays; pixel (x, y) starts at byte
    -- x * 4 + 1, so its alpha is the fourth byte.
    local function alpha(x, y) return decoded.rows[y + 1][x * 4 + 4] end
    assert.are.same(0, alpha(0, 0), 'corner is transparent')
    assert.are.same(255, alpha(2, 1), 'painted pixel is opaque')
    assert.are.same(255, alpha(4, 2), 'painted pixel is opaque')
    assert.are.same(0, alpha(7, 3), 'far corner is transparent')
  end)

  it('keeps explicit alpha instead of deriving it from brightness', function()
    -- Alpha is an independent channel: a dim pixel can be fully opaque, and a
    -- bright pixel can be translucent. The encoder must not substitute brightness
    -- for coverage.
    local c = Canvas.new(4, 4)
    c:transparent()
    c:set(0, 0, rgb(255, 255, 255, 255))
    c:set(1, 0, rgb(32, 32, 32, 32))
    local decoded = decode_png(c:png())
    local function alpha(x, y) return decoded.rows[y + 1][x * 4 + 4] end
    assert.are.same(255, alpha(0, 0), 'the bright pixel keeps its alpha')
    assert.are.same(32, alpha(1, 0), 'the dim pixel keeps its alpha')
  end)

  it('never encodes unlit pixels as opaque black', function()
    -- Overlapping glows are the case that broke: several splats drove coverage to
    -- opaque while the light at that radius was still near zero.
    local c = Canvas.new(24, 24)
    c:transparent()
    for x = 6, 18 do
      c:splat(x, 12, 3, rgb(120, 240, 160), 1)
    end
    local decoded = decode_png(c:png())
    for y = 0, 23 do
      local row = decoded.rows[y + 1]
      for x = 0, 23 do
        local r, g, b, a = row[x * 4 + 1], row[x * 4 + 2], row[x * 4 + 3], row[x * 4 + 4]
        local lit = r + g + b
        assert.is_false(a > 128 and lit < 60, ('opaque black at %d,%d'):format(x, y))
      end
    end
  end)

  it('carries alpha through an upscale', function()
    local src = Canvas.new(4, 4)
    src:transparent()
    src:fill_rect(0, 0, 2, 4, rgb(255, 255, 255))
    local dst = Canvas.new(8, 8)
    dst:transparent()
    dst:blit_scaled(src)
    local decoded = decode_png(dst:png())
    assert.are.same(6, decoded.ctype)
    local left = decoded.rows[4][1 * 4 + 4]
    local right = decoded.rows[4][7 * 4 + 4]
    assert.is_true(left > 200, 'left half stays covered, got ' .. left)
    assert.is_true(right < 60, 'right half stays transparent, got ' .. right)
  end)

  it('discards the buffer on resize', function()
    -- Resize is a fresh surface: whatever light the buffer held is gone, so an
    -- encode of the resized buffer is fully transparent.
    local c = Canvas.new(4, 4)
    c:transparent()
    c:fill_rect(0, 0, 4, 4, rgb(255, 255, 255))
    c:resize(6, 3)
    assert.are.same(6 * 3 * 4, #c.data)
    local decoded = decode_png(c:png())
    assert.are.same(0, decoded.rows[1][4], 'nothing survives the resize')
  end)
end)
