--- PNG decoding against images compressed by the system zlib, and encoding
--- checked by decoding its output.

local Test = require 'canvas.vendor.test'
require 'spec.support.cpu'
local bit = require 'bit'
local canvas = require 'canvas'
local canvas_zlib = require 'canvas.zlib'
local ffi = require 'ffi'
local pixel = require 'spec.support.pixel'
local describe, it = Test.describe, Test.it
local before_each, after_each = Test.before_each, Test.after_each
local assert = Test.assert
local color = canvas.color
local png = canvas.png

--------------------------------------------------------------------------------
-- Fixtures
--------------------------------------------------------------------------------

-- The decoder is checked against PNGs whose compression and chunk checksums
-- come from the system zlib rather than from canvas.zlib, so a bug shared by
-- canvas's own encoder and decoder cannot hide here. zlib at level 9 also
-- writes dynamic-Huffman blocks, which canvas's encoder never does. Each image
-- follows a pixel formula that its test checks every pixel against.

ffi.cdef [[
unsigned long compressBound(unsigned long sourceLen);
int compress2(uint8_t *dest, unsigned long *destLen, const uint8_t *source, unsigned long sourceLen, int level);
unsigned long crc32(unsigned long crc, const uint8_t *buf, unsigned int len);
]]

--- macOS resolves `z`; Linux resolves `z` only with the zlib dev package, which
--- adds the unversioned `libz.so` symlink, so the runtime name comes second.
local zlib = (function()
  for _, name in ipairs { 'z', 'libz.so.1' } do
    local ok, lib = pcall(ffi.load, name)
    if ok then return lib end
  end
  error 'png_spec: cannot load the system zlib (tried "z" and "libz.so.1"); install zlib'
end)()

--- @param v integer
--- @return string
local function be32(v)
  return string.char(
    math.floor(v / 16777216) % 256,
    math.floor(v / 65536) % 256,
    math.floor(v / 256) % 256,
    v % 256
  )
end

--- @param kind string
--- @param data string
--- @return string
local function chunk(kind, data)
  local body = kind .. data
  return be32(#data) .. body .. be32(tonumber(zlib.crc32(0, body, #body)) --[[@as integer]])
end

--- @param data string
--- @param level integer
--- @return string
local function compress(data, level)
  local len = ffi.new('unsigned long[1]', zlib.compressBound(#data)) --[[@as integer[] ]]
  local out = ffi.new('uint8_t[?]', len[0])
  assert.equal(zlib.compress2(out, len, data, #data, level), 0)
  return ffi.string(out, len[0])
end

--- @param a integer
--- @param b integer
--- @param c integer
--- @return integer
local function paeth(a, b, c)
  local p = a + b - c
  local pa, pb, pc = math.abs(p - a), math.abs(p - b), math.abs(p - c)
  if pa <= pb and pa <= pc then return a end
  return pb <= pc and b or c
end

--- Filter row i (0-based) with filter type i % 5, so every type is exercised.
--- @param rows integer[][] Byte rows, 1-based.
--- @param bpp integer
--- @return string
local function filter(rows, bpp)
  local out, prev = {}, {} --- @type string[], integer[]
  for i, row in ipairs(rows) do
    local kind = (i - 1) % 5
    out[#out + 1] = string.char(kind)
    for j, cur in ipairs(row) do
      local a = j > bpp and row[j - bpp] or 0
      local b = prev[j] or 0
      local c = j > bpp and prev[j - bpp] or 0
      local pred = 0
      if kind == 1 then
        pred = a
      elseif kind == 2 then
        pred = b
      elseif kind == 3 then
        pred = math.floor((a + b) / 2)
      elseif kind == 4 then
        pred = paeth(a, b, c)
      end
      out[#out + 1] = string.char((cur - pred) % 256)
    end
    prev = row
  end
  return table.concat(out)
end

--- @class FixtureOpts
--- @field extra? string Chunks between IHDR and IDAT.
--- @field level? integer zlib level; 9 by default, 0 for stored blocks.
--- @field idat_parts? integer How many IDAT chunks to split the stream across.
--- @field interlace? integer The IHDR interlace flag.
--- @field mangle? fun(z: string): string Rewrites the zlib stream, to corrupt it.

--- @param w integer
--- @param h integer
--- @param depth integer
--- @param ctype integer
--- @param rows integer[][]
--- @param bpp integer
--- @param opts? FixtureOpts
--- @return string
local function encode(w, h, depth, ctype, rows, bpp, opts)
  opts = opts or {}
  local z = compress(filter(rows, bpp), opts.level or 9)
  if opts.mangle then z = opts.mangle(z) end
  local parts = opts.idat_parts or 1
  local step = math.ceil(#z / parts)
  local idats = {}
  for i = 1, #z, step do
    idats[#idats + 1] = chunk('IDAT', z:sub(i, i + step - 1))
  end
  local ihdr = be32(w) .. be32(h) .. string.char(depth, ctype, 0, 0, opts.interlace or 0)
  return '\137PNG\r\n\26\n'
    .. chunk('IHDR', ihdr)
    .. (opts.extra or '')
    .. table.concat(idats)
    .. chunk('IEND', '')
end

--- Rows of `h` rows of `w` pixels, each pixel's samples from `f(x, y)`.
--- @param w integer
--- @param h integer
--- @param f fun(x: integer, y: integer): integer[]
--- @return integer[][]
local function rows_of(w, h, f)
  local rows = {}
  for y = 0, h - 1 do
    local row = {}
    for x = 0, w - 1 do
      for _, v in ipairs(f(x, y)) do
        row[#row + 1] = v
      end
    end
    rows[y + 1] = row
  end
  return rows
end

--- Pack samples of `depth` bits into bytes, most significant first, padding
--- the last byte of the row with zeros.
--- @param values integer[]
--- @param depth integer
--- @return integer[]
local function pack(values, depth)
  local out, acc, n = {}, 0, 0
  for _, v in ipairs(values) do
    acc, n = bit.bor(bit.lshift(acc, depth), v), n + depth
    if n == 8 then
      out[#out + 1], acc, n = acc, 0, 0
    end
  end
  if n > 0 then out[#out + 1] = bit.lshift(acc, 8 - n) end
  return out
end

--- @param x integer
--- @param y integer
--- @return integer[]
local function rgba8(x, y) return { x * 16, y * 16, (x * y) % 256, 255 - x * 8 } end

local RGBA8 = rows_of(16, 16, rgba8)

--- @type table<string, fun(): string>
local FIXTURES = {
  ['rgba8.png'] = function() return encode(16, 16, 8, 6, RGBA8, 4) end,
  ['rgba8_stored.png'] = function() return encode(16, 16, 8, 6, RGBA8, 4, { level = 0 }) end,
  ['rgba8_split.png'] = function() return encode(16, 16, 8, 6, RGBA8, 4, { idat_parts = 3 }) end,
  ['interlaced.png'] = function() return encode(16, 16, 8, 6, RGBA8, 4, { interlace = 1 }) end,
  -- r = 10x, g = 10y, b = 200.
  ['rgb8.png'] = function()
    return encode(12, 7, 8, 2, rows_of(12, 7, function(x, y) return { x * 10, y * 10, 200 } end), 3)
  end,
  -- The high byte of red is 20x + y; every low byte is junk the decoder drops.
  ['rgb16.png'] = function()
    local rows = rows_of(5, 3, function(x, y) return { 20 * x + y, 77, 3, 232, 255, 255 } end)
    return encode(5, 3, 16, 2, rows, 6)
  end,
  -- 1-bit gray, 10 wide so rows end mid-byte: set where x + y is even.
  ['gray1.png'] = function()
    local rows = {}
    for y = 0, 2 do
      local bits = {}
      for x = 0, 9 do
        bits[x + 1] = (x + y) % 2 == 0 and 1 or 0
      end
      rows[y + 1] = pack(bits, 1)
    end
    return encode(10, 3, 1, 0, rows, 1)
  end,
  -- gray = 30x, alpha = 60y.
  ['graya8.png'] = function()
    return encode(4, 4, 8, 4, rows_of(4, 4, function(x, y) return { 30 * x, 60 * y } end), 2)
  end,
  -- 4-bit palette: index (x + y) mod 16, entry i = (16i, 255 - 16i, 7), and the
  -- first four entries have alpha 60i.
  ['pal4.png'] = function()
    local plte, trns = {}, {}
    for i = 0, 15 do
      plte[#plte + 1] = string.char(16 * i, 255 - 16 * i, 7)
    end
    for i = 0, 3 do
      trns[#trns + 1] = string.char(60 * i)
    end
    local rows = {}
    for y = 0, 4 do
      local idx = {}
      for x = 0, 6 do
        idx[x + 1] = (x + y) % 16
      end
      rows[y + 1] = pack(idx, 4)
    end
    local extra = chunk('PLTE', table.concat(plte)) .. chunk('tRNS', table.concat(trns))
    return encode(7, 5, 4, 3, rows, 1, { extra = extra })
  end,
  -- The header is valid, and the first block claims the reserved type 3.
  ['corrupt_idat.png'] = function()
    return encode(16, 16, 8, 6, RGBA8, 4, {
      mangle = function(z) return z:sub(1, 2) .. '\255\255\255\255' .. z:sub(7) end,
    })
  end,
  ['truncated_idat.png'] = function()
    return encode(16, 16, 8, 6, RGBA8, 4, {
      mangle = function(z) return z:sub(1, math.floor(#z / 2)) end,
    })
  end,
  -- A two-entry palette whose rows use index 5, at 8 bits (the decoder's own
  -- loop for 8-bit palettes) and at 4 bits (its general path).
  ['pal8_bad_index.png'] = function()
    local extra = chunk('PLTE', '\0\0\0\255\255\255')
    return encode(3, 2, 8, 3, { { 0, 1, 5 }, { 1, 0, 1 } }, 1, { extra = extra })
  end,
  ['pal4_bad_index.png'] = function()
    local extra = chunk('PLTE', '\0\0\0\255\255\255')
    return encode(3, 2, 4, 3, { pack({ 0, 1, 5 }, 4), pack({ 1, 0, 1 }, 4) }, 1, { extra = extra })
  end,
  -- A valid image with the first byte of its IHDR checksum (byte 30) flipped.
  ['bad_crc.png'] = function()
    local good =
      encode(12, 7, 8, 2, rows_of(12, 7, function(x, y) return { x * 10, y * 10, 200 } end), 3)
    return good:sub(1, 29) .. string.char(255 - good:byte(30)) .. good:sub(31)
  end,
}

--- @param name string
--- @return string
local function fixture(name) return FIXTURES[name]() end

--------------------------------------------------------------------------------
-- Specs
--------------------------------------------------------------------------------

--- @param img canvas.Image
--- @param x integer
--- @param y integer
--- @return integer[]
local function px(img, x, y) return { pixel.get(img, x, y) } end

--- Every pixel of `img` against a formula, so a single wrong filter row or
--- misplaced bit names the pixel instead of failing a whole-image comparison.
--- @param img canvas.Image
--- @param want fun(x: integer, y: integer): integer[]
local function each_pixel(img, want)
  for y = 0, img.h - 1 do
    for x = 0, img.w - 1 do
      assert.deep_equal(px(img, x, y), want(x, y), ('pixel %d,%d'):format(x, y))
    end
  end
end

--- Read the IHDR color type and the chunk names, for format assertions.
--- @param bytes string
--- @return integer color_type
--- @return string[] chunks
local function inspect(bytes)
  local names = {}
  local i = 9
  while i <= #bytes do
    local a, b, c, d = bytes:byte(i, i + 3)
    local len = ((a * 256 + b) * 256 + c) * 256 + d
    names[#names + 1] = bytes:sub(i + 4, i + 7)
    i = i + 12 + len
  end
  return bytes:byte(26), names
end

--- The filter-type byte of each row in an encoder's single IDAT chunk.
--- @param bytes string
--- @param rowbytes integer
--- @param h integer
--- @return integer[]
local function filter_types(bytes, rowbytes, h)
  local at = bytes:find('IDAT', 1, true) or error 'no IDAT chunk'
  local a, b, c, d = bytes:byte(at - 4, at - 1)
  local len = ((a * 256 + b) * 256 + c) * 256 + d
  local raw = canvas_zlib.inflate(bytes:sub(at + 4, at + 3 + len))
  local types = {}
  for y = 0, h - 1 do
    types[#types + 1] = raw[y * (rowbytes + 1)]
  end
  return types
end

--- The BTYPE of the first DEFLATE block: 0 stored, 1 fixed, 2 dynamic Huffman.
--- It sits in bits 1-2 of the byte after the two-byte zlib header.
--- @param bytes string
--- @return integer
local function first_block_type(bytes)
  local at = bytes:find('IDAT', 1, true) or error 'no IDAT chunk'
  return math.floor(bytes:byte(at + 6) / 2) % 4
end

describe('zlib', function()
  -- The suite already needs the system zlib for its fixtures, so a host where
  -- canvas cannot load it is a loader bug, not a missing library.
  it('loads the system zlib on a host that has one', function()
    assert.ok(canvas_zlib._backends.system, 'no system backend')
    assert.equal(canvas_zlib.backend, 'system')
  end)

  it('inflates with each backend what the other deflated', function()
    -- Any bytes do; a repeated PNG gives both literals and long matches. The
    -- local keeps the string alive under the pointer cast from it.
    local data = fixture('rgba8.png'):rep(64)
    local src = ffi.cast('const uint8_t *', data) --[[@as canvas.Ptr]]
    local lua = canvas_zlib._backends.lua
    local system = canvas_zlib._backends.system or error 'no system backend'
    for _, pair in ipairs { { lua, system, 'lua -> system' }, { system, lua, 'system -> lua' } } do
      local out, len = pair[2].inflate(pair[1].deflate(src, #data))
      assert.equal(ffi.string(out, len), data, pair[3])
    end
  end)
end)

-- Every PNG case runs once per zlib backend, because a host with the system
-- zlib would otherwise never exercise the Lua fallback.
for _, backend in ipairs { 'system', 'lua' } do
  local suffix = (' (%s zlib)'):format(backend)
  local default = canvas_zlib.backend

  describe('png.decode' .. suffix, function()
    before_each(function() canvas_zlib._use(backend) end)
    after_each(function() canvas_zlib._use(default) end)

    it('decodes 8-bit RGBA through every filter type and dynamic Huffman blocks', function()
      local bytes = fixture 'rgba8.png'
      assert.equal(first_block_type(bytes), 2)
      local img = png.decode(bytes)
      assert.equal(img.w, 16)
      assert.equal(img.h, 16)
      each_pixel(img, rgba8)
    end)

    it('decodes stored (uncompressed) DEFLATE blocks', function()
      local bytes = fixture 'rgba8_stored.png'
      assert.equal(first_block_type(bytes), 0)
      each_pixel(png.decode(bytes), rgba8)
    end)

    it('joins image data split across several IDAT chunks', function()
      local bytes = fixture 'rgba8_split.png'
      assert.deep_equal(select(2, inspect(bytes)), { 'IHDR', 'IDAT', 'IDAT', 'IDAT', 'IEND' })
      each_pixel(png.decode(bytes), rgba8)
    end)

    it('decodes 8-bit RGB as opaque', function()
      each_pixel(
        png.decode(fixture 'rgb8.png'),
        function(x, y) return { x * 10, y * 10, 200, 255 } end
      )
    end)

    it('keeps the high byte of 16-bit channels', function()
      each_pixel(
        png.decode(fixture 'rgb16.png'),
        function(x, y) return { 20 * x + y, 3, 255, 255 } end
      )
    end)

    it('unpacks 1-bit gray rows that end mid-byte', function()
      each_pixel(png.decode(fixture 'gray1.png'), function(x, y)
        local v = (x + y) % 2 == 0 and 255 or 0
        return { v, v, v, 255 }
      end)
    end)

    it('decodes gray with alpha', function()
      each_pixel(
        png.decode(fixture 'graya8.png'),
        function(x, y) return { 30 * x, 30 * x, 30 * x, 60 * y } end
      )
    end)

    it('decodes 4-bit palette images with per-entry alpha', function()
      each_pixel(png.decode(fixture 'pal4.png'), function(x, y)
        local i = (x + y) % 16
        return { 16 * i, 255 - 16 * i, 7, i < 4 and 60 * i or 255 }
      end)
    end)

    it('rejects interlaced images by name', function()
      assert.raises(function() png.decode(fixture 'interlaced.png') end, 'interlaced')
    end)

    it('rejects a chunk whose checksum does not match', function()
      assert.raises(function() png.decode(fixture 'bad_crc.png') end, 'checksum')
    end)

    it('rejects bytes without the PNG signature', function()
      assert.raises(function() png.decode 'GIF89a' end, 'not a PNG')
    end)

    it('rejects image data that is not valid DEFLATE', function()
      assert.raises(function() png.decode(fixture 'corrupt_idat.png') end, 'corrupt image data')
    end)

    it('rejects image data that ends mid-stream', function()
      assert.raises(function() png.decode(fixture 'truncated_idat.png') end, 'corrupt image data')
    end)

    it('rejects a palette index past the end of PLTE', function()
      for _, name in ipairs { 'pal8_bad_index.png', 'pal4_bad_index.png' } do
        assert.raises(function() png.decode(fixture(name)) end, 'palette index out of range', name)
      end
    end)
  end)

  describe('png.encode' .. suffix, function()
    before_each(function() canvas_zlib._use(backend) end)
    after_each(function() canvas_zlib._use(default) end)

    it('round-trips an opaque image with few colors as an exact palette', function()
      local img = canvas.image(5, 3, color.rgb(100, 149, 237))
      pixel.set(img, 2, 1, color.rgb(1, 2, 3))
      local bytes = png.encode(img)
      local ctype, chunks = inspect(bytes)
      assert.equal(ctype, 3)
      assert.deep_equal(chunks, { 'IHDR', 'PLTE', 'IDAT', 'IEND' })
      local back = png.decode(bytes)
      assert.equal(back:bytes(), img:bytes())
    end)

    it('carries translucency in a palette through tRNS', function()
      local img = canvas.image(4, 4, color.rgb(10, 20, 30))
      pixel.set(img, 0, 0, color.rgb(200, 0, 0, 77))
      pixel.set(img, 1, 0, color.TRANSPARENT)
      local bytes = png.encode(img)
      local ctype, chunks = inspect(bytes)
      assert.equal(ctype, 3)
      assert.deep_equal(chunks, { 'IHDR', 'PLTE', 'tRNS', 'IDAT', 'IEND' })
      assert.equal(png.decode(bytes):bytes(), img:bytes())
    end)

    it('uses RGB when an opaque image has more than 256 colors', function()
      local img = canvas.image(32, 32)
      pixel.fill(img, function(x, y) return x * 8, y * 8, 99 end)
      local bytes = png.encode(img)
      assert.equal((inspect(bytes)), 2)
      assert.equal(png.decode(bytes):bytes(), img:bytes())
    end)

    it('uses RGBA when a many-colored image has translucent pixels', function()
      local img = canvas.image(32, 32)
      pixel.fill(img, function(x, y) return x * 8, y * 8, 99, 255 - x end)
      local bytes = png.encode(img)
      assert.equal((inspect(bytes)), 6)
      assert.equal(png.decode(bytes):bytes(), img:bytes())
    end)

    it('encodes a view as its own image', function()
      local img = canvas.image(6, 6)
      pixel.fill(img, function(x, y) return x * 40, y * 40, 0 end)
      local v = img:view(2, 1, 3, 4)
      assert.equal(png.decode(png.encode(v)):bytes(), v:bytes())
    end)

    it('compresses a flat image far below its raw size', function()
      local bytes = png.encode(canvas.image(200, 100, color.rgb(4, 4, 12)))
      assert.ok(#bytes < 600, ('%d bytes'):format(#bytes))
    end)

    it('shrinks smooth gradients by filtering rows', function()
      local img = canvas.image(320, 180)
      pixel.fill(
        img,
        function(x, y)
          return math.floor((x + 0.5) / 320 * 255 + 0.5),
            math.floor((y + 0.5) / 180 * 255 + 0.5),
            128
        end
      )
      local bytes = png.encode(img)
      assert.ok(#bytes < 40000, ('%d bytes'):format(#bytes))
    end)

    -- Repeated rows skip filter scoring, so this pins what the scoring would
    -- have chosen: Up for a repeat, but None for a repeat that is all zero,
    -- because None wins the tie and keeps deflate's run of zeros unbroken.
    it('filters a repeated row with Up, or None when it is all zero', function()
      local img = canvas.image(300, 6)
      pixel.fill(img, function(x, y)
        if y == 2 or y == 3 then return 0, 0, 0, 0 end
        return x % 256, 7, 9, 100 + x % 100
      end)
      local bytes = png.encode(img)
      assert.equal((inspect(bytes)), 6)
      assert.deep_equal(filter_types(bytes, 300 * 4, 6), { 1, 2, 0, 0, 1, 2 })
      assert.equal(png.decode(bytes):bytes(), img:bytes())
    end)
  end)
end
