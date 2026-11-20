--- zlib streams (RFC 1950) around DEFLATE (RFC 1951), plus the CRC32 that PNG
--- chunks carry.
---
--- The encoder and decoder are deliberately asymmetric. Decoding has to accept
--- whatever another encoder wrote, so it handles stored, fixed-Huffman, and
--- dynamic-Huffman blocks. Encoding only has to be valid, so it writes one
--- fixed-Huffman block: that needs no code-length tables, and on image rows the
--- size win comes mostly from LZ77 matches rather than from tuned entropy codes.
---
--- When the host has a system zlib, the module routes every call through it
--- instead, because C is much faster at the same work; the Lua code is the
--- fallback for hosts without one. `M.backend` names the backend in use.

local bit = require 'bit'
local ffi = require 'ffi'

local band, bor, bxor, lshift, rshift = bit.band, bit.bor, bit.bxor, bit.lshift, bit.rshift

local M = {}

--------------------------------------------------------------------------------
-- Checksums
--------------------------------------------------------------------------------

local CRC_TABLE = ffi.new('uint32_t[?]', 256) --[[@as canvas.Ptr]]
for n = 0, 255 do
  local c = n
  for _ = 1, 8 do
    c = band(c, 1) == 1 and bxor(0xEDB88320, rshift(c, 1)) or rshift(c, 1)
  end
  CRC_TABLE[n] = c
end

--- CRC32 of `len` bytes at `p`, as an unsigned number.
--- @param p canvas.Ptr
--- @param len integer
--- @return integer
local function crc32(p, len)
  local c = 0xFFFFFFFF
  for i = 0, len - 1 do
    c = bxor(CRC_TABLE[band(bxor(c, p[i]), 0xFF)], rshift(c, 8))
  end
  -- `bit` works in signed 32-bit, so fold the result back into 0..2^32-1 to
  -- compare equal to a checksum read from four bytes.
  return bxor(c, 0xFFFFFFFF) % 0x100000000
end

--- @param p canvas.Ptr
--- @param len integer
--- @return integer
local function adler32(p, len)
  local a, b = 1, 0
  local i = 0
  while i < len do
    -- 5552 is the longest run zlib proves cannot overflow before the modulo;
    -- deferring it keeps the inner loop to two additions.
    local stop = math.min(len, i + 5552)
    for j = i, stop - 1 do
      a = a + p[j]
      b = b + a
    end
    a, b = a % 65521, b % 65521
    i = stop
  end
  return b * 65536 + a
end

--------------------------------------------------------------------------------
-- Shared DEFLATE tables
--------------------------------------------------------------------------------

-- Indexed from 0 by (symbol - 257) for lengths and by symbol for distances
-- (RFC 1951 section 3.2.5).
--- @type table<integer, integer>
-- stylua: ignore
local LEN_BASE = { [0] = 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 }
--- @type table<integer, integer>
-- stylua: ignore
local LEN_EXTRA = { [0] = 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 }
--- @type table<integer, integer>
-- stylua: ignore
local DIST_BASE = { [0] = 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 }
--- @type table<integer, integer>
-- stylua: ignore
local DIST_EXTRA = { [0] = 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 }

--- Code lengths of the fixed literal/length code (RFC 1951 section 3.2.6).
--- @return integer[]
local function fixed_lengths()
  local l = {}
  for i = 0, 143 do
    l[i] = 8
  end
  for i = 144, 255 do
    l[i] = 9
  end
  for i = 256, 279 do
    l[i] = 7
  end
  for i = 280, 287 do
    l[i] = 8
  end
  return l
end

--------------------------------------------------------------------------------
-- Inflate
--------------------------------------------------------------------------------

--- A canonical Huffman code in the form the decoder walks: how many codes have
--- each length, and the symbols ordered by code.
--- @class canvas.zlib.Huffman
--- @field count integer[] Codes per length, 0..15.
--- @field symbol integer[] Symbols in code order, 0-based.

--- @param lengths integer[] Code length per symbol, 0-based; 0 means unused.
--- @param n integer Number of symbols.
--- @return canvas.zlib.Huffman
local function huffman(lengths, n)
  local count, offs, symbol = {}, {}, {} --- @type integer[], integer[], integer[]
  for len = 0, 15 do
    count[len] = 0
  end
  for s = 0, n - 1 do
    count[lengths[s]] = count[lengths[s]] + 1
  end
  offs[1] = 0
  for len = 1, 14 do
    offs[len + 1] = offs[len] + count[len]
  end
  for s = 0, n - 1 do
    local len = lengths[s]
    if len ~= 0 then
      symbol[offs[len]] = s
      offs[len] = offs[len] + 1
    end
  end
  return { count = count, symbol = symbol }
end

local FIXED_LIT = huffman(fixed_lengths(), 288)
local FIXED_DIST = (function()
  local l = {}
  for i = 0, 29 do
    l[i] = 5
  end
  return huffman(l, 30)
end)()

-- The order code-length code lengths are sent in (RFC 1951 section 3.2.7).
local CLEN_ORDER = { [0] = 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 }

--- Decompress a zlib stream.
---
--- Returns a buffer and its length rather than a string, because the PNG
--- decoder unfilters the bytes in place and a string would be copied once more
--- only to be copied back into a buffer.
---
--- `size`, when the caller knows it, is the expected output length. It only
--- sizes the first buffer, so a wrong guess costs a regrowth, not an error.
--- @param src string
--- @param size? integer
--- @return canvas.Ptr out
--- @return integer len
local function inflate(src, size)
  local n = #src
  local p = ffi.cast('const uint8_t *', src) --[[@as canvas.Ptr]]
  if n < 6 or band(p[0], 15) ~= 8 or (p[0] * 256 + p[1]) % 31 ~= 0 then
    error('zlib: not a zlib stream', 2)
  end
  if band(p[1], 0x20) ~= 0 then error('zlib: preset dictionaries are not supported', 2) end

  local pos, bitbuf, bitcnt = 2, 0, 0
  --- @param need integer
  --- @return integer
  local function bits(need)
    local val = bitbuf
    while bitcnt < need do
      if pos >= n then error('zlib: truncated stream', 0) end
      val = bor(val, lshift(p[pos], bitcnt))
      pos = pos + 1
      bitcnt = bitcnt + 8
    end
    bitbuf = rshift(val, need)
    bitcnt = bitcnt - need
    return band(val, lshift(1, need) - 1)
  end

  -- Codes arrive one bit at a time, most significant first, so walk the
  -- lengths: at each length the codes in use form a contiguous range starting
  -- at `first`, and a code inside that range picks its symbol by offset.
  --- @param h canvas.zlib.Huffman
  --- @return integer
  local function decode(h)
    local code, first, index = 0, 0, 0
    local count, symbol = h.count, h.symbol
    for len = 1, 15 do
      code = bor(code, bits(1))
      local c = count[len]
      if code - c < first then return symbol[index + code - first] end
      index = index + c
      first = lshift(first + c, 1)
      code = lshift(code, 1)
    end
    error('zlib: invalid Huffman code', 0)
  end

  local cap = math.max(1024, size or n * 4)
  local out = ffi.new('uint8_t[?]', cap) --[[@as canvas.Ptr]]
  local o = 0
  --- @param more integer
  local function reserve(more)
    if o + more <= cap then return end
    while o + more > cap do
      cap = cap * 2
    end
    local grown = ffi.new('uint8_t[?]', cap) --[[@as canvas.Ptr]]
    ffi.copy(grown, out, o)
    out = grown
  end

  --- @param lit canvas.zlib.Huffman
  --- @param dist canvas.zlib.Huffman
  local function codes(lit, dist)
    while true do
      local sym = decode(lit)
      if sym < 256 then
        reserve(1)
        out[o] = sym
        o = o + 1
      elseif sym == 256 then
        return
      else
        sym = sym - 257
        if sym > 28 then error('zlib: invalid length code', 0) end
        local len = LEN_BASE[sym] + bits(LEN_EXTRA[sym])
        local dsym = decode(dist)
        if dsym > 29 then error('zlib: invalid distance code', 0) end
        local d = DIST_BASE[dsym] + bits(DIST_EXTRA[dsym])
        if d > o then error('zlib: distance reaches before the start', 0) end
        reserve(len)
        -- Byte by byte, because a match may overlap the bytes it produces.
        for k = 0, len - 1 do
          out[o + k] = out[o - d + k]
        end
        o = o + len
      end
    end
  end

  local final
  repeat
    final = bits(1)
    local kind = bits(2)
    if kind == 0 then
      bitbuf, bitcnt = 0, 0
      if pos + 4 > n then error('zlib: truncated stream', 0) end
      local len = p[pos] + p[pos + 1] * 256
      local nlen = p[pos + 2] + p[pos + 3] * 256
      if len + nlen ~= 65535 then error('zlib: corrupt stored block', 0) end
      pos = pos + 4
      if pos + len > n then error('zlib: truncated stream', 0) end
      reserve(len)
      ffi.copy(out + o, p + pos, len)
      o, pos = o + len, pos + len
    elseif kind == 1 then
      codes(FIXED_LIT, FIXED_DIST)
    elseif kind == 2 then
      local nlit, ndist, nclen = bits(5) + 257, bits(5) + 1, bits(4) + 4
      local clen = {}
      for i = 0, 18 do
        clen[i] = 0
      end
      for i = 0, nclen - 1 do
        clen[CLEN_ORDER[i]] = bits(3)
      end
      local clcode = huffman(clen, 19)
      local lengths = {}
      local i = 0
      while i < nlit + ndist do
        local sym = decode(clcode)
        if sym < 16 then
          lengths[i] = sym
          i = i + 1
        else
          local value, rep = 0, 0
          if sym == 16 then
            if i == 0 then error('zlib: repeat with no previous length', 0) end
            value, rep = lengths[i - 1], 3 + bits(2)
          elseif sym == 17 then
            rep = 3 + bits(3)
          else
            rep = 11 + bits(7)
          end
          if i + rep > nlit + ndist then error('zlib: too many code lengths', 0) end
          for _ = 1, rep do
            lengths[i] = value
            i = i + 1
          end
        end
      end
      local dl = {}
      for k = 0, ndist - 1 do
        dl[k] = lengths[nlit + k]
      end
      codes(huffman(lengths, nlit), huffman(dl, ndist))
    else
      error('zlib: invalid block type', 0)
    end
  until final == 1

  if pos + 4 > n then error('zlib: truncated stream', 0) end
  local want = ((p[pos] * 256 + p[pos + 1]) * 256 + p[pos + 2]) * 256 + p[pos + 3]
  if adler32(out, o) ~= want then error('zlib: checksum mismatch', 0) end
  return out, o
end

--------------------------------------------------------------------------------
-- Deflate
--------------------------------------------------------------------------------

-- Fixed-Huffman codes, bit-reversed once here, because DEFLATE packs Huffman
-- codes most-significant bit first into an otherwise least-significant-first
-- stream; reversing per symbol would dominate the encoder.
--- @param code integer
--- @param n integer
--- @return integer
local function reverse(code, n)
  local r = 0
  for i = 0, n - 1 do
    r = bor(lshift(r, 1), band(rshift(code, i), 1))
  end
  return r
end

local LIT_CODE, LIT_BITS = {}, fixed_lengths()
do
  local next_code = { [7] = 0, [8] = 0x30, [9] = 0x190 } --- @type table<integer, integer>
  -- 280..287 continue the 8-bit codes after 0..143 (0x30..0xBF), at 0xC0.
  for s = 0, 287 do
    local len = LIT_BITS[s]
    local code
    if s >= 280 then
      code = 0xC0 + s - 280
    else
      code = next_code[len]
      next_code[len] = code + 1
    end
    LIT_CODE[s] = reverse(code, len)
  end
end

local DIST_CODE = {}
for s = 0, 29 do
  DIST_CODE[s] = reverse(s, 5)
end

-- Length and distance to (symbol, extra bits), precomputed for every value.
local LEN_SYM, DIST_SYM = {}, {} --- @type integer[], integer[]
for s = 0, 28 do
  for l = LEN_BASE[s], LEN_BASE[s] + lshift(1, LEN_EXTRA[s]) - 1 do
    LEN_SYM[l] = s
  end
end
for s = 0, 29 do
  for d = DIST_BASE[s], DIST_BASE[s] + lshift(1, DIST_EXTRA[s]) - 1 do
    DIST_SYM[d] = s
  end
end

local WINDOW = 32768
local HASH_SIZE = 32768
local MIN_MATCH, MAX_MATCH = 3, 258
--- How many earlier positions to try per match. Longer chains find longer
--- matches and cost time linearly; 64 keeps image rows near their best size.
local MAX_CHAIN = 64

--- Compress `len` bytes at `src` into a zlib stream.
--- @param src canvas.Ptr
--- @param len integer
--- @return string
local function deflate(src, len)
  -- 9 bits per literal is the fixed code's worst case, so this never grows.
  local out = ffi.new('uint8_t[?]', math.floor(len * 9 / 8) + 64) --[[@as canvas.Ptr]]
  out[0], out[1] = 0x78, 0x01
  local o, acc, nbits = 2, 0, 0
  --- @param value integer
  --- @param n integer
  local function put(value, n)
    acc = bor(acc, lshift(value, nbits))
    nbits = nbits + n
    while nbits >= 8 do
      out[o] = band(acc, 0xFF)
      o = o + 1
      acc = rshift(acc, 8)
      nbits = nbits - 8
    end
  end

  put(1, 1) -- BFINAL
  put(1, 2) -- BTYPE 01: fixed Huffman

  -- head[h] is the latest position (plus one) whose next three bytes hash to h,
  -- and prev[i] chains each position to the one before it with the same hash.
  local head = ffi.new('int32_t[?]', HASH_SIZE) --[[@as canvas.Ptr]]
  local prev = ffi.new('int32_t[?]', len + 1) --[[@as canvas.Ptr]]
  --- @param i integer
  local function insert(i)
    local h = band(bxor(lshift(src[i], 10), lshift(src[i + 1], 5), src[i + 2]), HASH_SIZE - 1)
    prev[i] = head[h]
    head[h] = i + 1
    return prev[i]
  end

  local i = 0
  while i < len do
    local best_len, best_dist = 0, 0
    if i + MIN_MATCH <= len then
      local cand = insert(i) - 1
      local limit = math.min(MAX_MATCH, len - i)
      local chain = 0
      while cand >= 0 and chain < MAX_CHAIN and i - cand <= WINDOW do
        -- Most candidates fail on the byte that would beat the current best,
        -- so test that byte before walking the run.
        if src[cand + best_len] == src[i + best_len] then
          local l = 0
          while l < limit and src[cand + l] == src[i + l] do
            l = l + 1
          end
          if l > best_len then
            best_len, best_dist = l, i - cand
            if l == limit then break end
          end
        end
        cand = prev[cand] - 1
        chain = chain + 1
      end
    end

    if best_len >= MIN_MATCH then
      local ls = LEN_SYM[best_len]
      put(LIT_CODE[257 + ls], LIT_BITS[257 + ls])
      if LEN_EXTRA[ls] > 0 then put(best_len - LEN_BASE[ls], LEN_EXTRA[ls]) end
      local ds = DIST_SYM[best_dist]
      put(DIST_CODE[ds], 5)
      if DIST_EXTRA[ds] > 0 then put(best_dist - DIST_BASE[ds], DIST_EXTRA[ds]) end
      -- Every position inside the match must join the chains, or later
      -- matches could not start inside it and compression would collapse.
      for k = i + 1, math.min(i + best_len, len - MIN_MATCH + 1) - 1 do
        insert(k)
      end
      i = i + best_len
    else
      put(LIT_CODE[src[i]], LIT_BITS[src[i]])
      i = i + 1
    end
  end
  put(LIT_CODE[256], LIT_BITS[256])
  if nbits > 0 then put(0, 8 - nbits) end

  local a = adler32(src, len)
  out[o], out[o + 1], out[o + 2], out[o + 3] =
    rshift(a, 24), band(rshift(a, 16), 0xFF), band(rshift(a, 8), 0xFF), band(a, 0xFF)
  return ffi.string(out, o + 4)
end

--------------------------------------------------------------------------------
-- System zlib
--------------------------------------------------------------------------------

-- The host's zlib runs the same three operations much faster: about 25x for
-- inflate and 2.5x for deflate on a megabyte of image rows, and its deflate
-- also writes dynamic-Huffman blocks, which came out about 20% smaller. macOS
-- and Linux distributions ship it, but Windows does not, and neither do NixOS's
-- default library paths, so the Lua above stays the fallback for those hosts.

local Z_OK, Z_MEM_ERROR, Z_BUF_ERROR = 0, -4, -5
local Z_DEFAULT_COMPRESSION = -1

--- The loaded library, or nil when the host has none.
--- @return ffi.namespace*?
local function load_system()
  -- C declarations share one namespace per Lua state, and a second declaration
  -- of a name is silently ignored rather than rejected. So if another module
  -- had declared `crc32` with other types, canvas would call zlib through
  -- those types. Private names bound to zlib's symbols cannot collide.
  ffi.cdef [[
    unsigned long canvas_zlib_compressBound(unsigned long sourceLen)
      __asm__("compressBound");
    int canvas_zlib_compress2(uint8_t *dest, unsigned long *destLen,
                              const uint8_t *source, unsigned long sourceLen, int level)
      __asm__("compress2");
    int canvas_zlib_uncompress(uint8_t *dest, unsigned long *destLen,
                               const uint8_t *source, unsigned long sourceLen)
      __asm__("uncompress");
    unsigned long canvas_zlib_crc32(unsigned long crc, const uint8_t *buf, unsigned int len)
      __asm__("crc32");
  ]]
  -- macOS resolves `z`. Linux resolves `z` only when the zlib dev package
  -- adds the unversioned `libz.so` symlink, so the runtime name comes second.
  for _, name in ipairs { 'z', 'libz.so.1' } do
    local ok, lib = pcall(ffi.load, name)
    -- Symbols bind on first use, so touch each one now: a library that loads
    -- but lacks one must be rejected here, not at the first PNG.
    if
      ok
      and pcall(
        function()
          return lib.canvas_zlib_compressBound,
            lib.canvas_zlib_compress2,
            lib.canvas_zlib_uncompress,
            lib.canvas_zlib_crc32
        end
      )
    then
      return lib
    end
  end
  return nil
end

--- @param z ffi.namespace*
--- @return canvas.zlib.Backend
local function system_backend(z)
  --- @param p canvas.Ptr
  --- @param len integer
  --- @return integer
  local function sys_crc32(p, len)
    return tonumber(z.canvas_zlib_crc32(0, p, len)) --[[@as integer]]
  end

  --- @param src string
  --- @param size? integer
  --- @return canvas.Ptr out
  --- @return integer len
  local function sys_inflate(src, size)
    local n = #src
    -- `uncompress` needs the whole output buffer up front and reports only
    -- that it filled, so a short guess is retried twice as large. DEFLATE
    -- cannot expand its input more than 1032-fold, so a buffer past that
    -- cannot be short of room: zlib before 1.2.9 reports a truncated stream as
    -- a full buffer, and this bound stops that from doubling forever.
    local most = n * 1032 + 1024
    local cap = math.min(math.max(1024, size or n * 4), most)
    local len = ffi.new('unsigned long[1]', 0) --[[@as integer[] ]]
    while true do
      local out = ffi.new('uint8_t[?]', cap) --[[@as canvas.Ptr]]
      len[0] = cap
      local rc = z.canvas_zlib_uncompress(out, len, src, n)
      if rc == Z_OK then
        return out, tonumber(len[0]) --[[@as integer]]
      end
      if rc == Z_MEM_ERROR then error('zlib: out of memory', 0) end
      if rc ~= Z_BUF_ERROR or cap >= most then error('zlib: corrupt or truncated stream', 0) end
      cap = math.min(cap * 2, most)
    end
  end

  --- @param src canvas.Ptr
  --- @param len integer
  --- @return string
  local function sys_deflate(src, len)
    local size = ffi.new('unsigned long[1]', z.canvas_zlib_compressBound(len)) --[[@as integer[] ]]
    local out = ffi.new('uint8_t[?]', tonumber(size[0])) --[[@as canvas.Ptr]]
    local rc = z.canvas_zlib_compress2(out, size, src, len, Z_DEFAULT_COMPRESSION)
    if rc ~= Z_OK then error('zlib: compression failed with code ' .. rc, 0) end
    return ffi.string(out, size[0])
  end

  return { crc32 = sys_crc32, inflate = sys_inflate, deflate = sys_deflate }
end

--------------------------------------------------------------------------------
-- Backend selection
--------------------------------------------------------------------------------

--- One implementation of the operations PNG needs. Both backends produce and
--- accept standard zlib streams, so either decodes what the other encoded.
--- @class canvas.zlib.Backend
--- @field crc32 fun(p: canvas.Ptr, len: integer): integer
--- @field inflate fun(src: string, size?: integer): canvas.Ptr, integer
--- @field deflate fun(src: canvas.Ptr, len: integer): string

local system = load_system()

--- Every backend this host can run, keyed by name. The specs run PNG through
--- each one, because on a host with zlib the Lua path would otherwise go
--- untested.
--- @class canvas.zlib.Backends
--- @field lua canvas.zlib.Backend
--- @field system? canvas.zlib.Backend

--- @type canvas.zlib.Backends
M._backends = {
  lua = { crc32 = crc32, inflate = inflate, deflate = deflate },
  system = system and system_backend(system),
}

--- Route `crc32`, `inflate`, and `deflate` through the named backend.
--- @param name 'lua'|'system'
function M._use(name)
  local b = M._backends[name] or error('zlib: no ' .. tostring(name) .. ' backend on this host', 2)
  M.crc32, M.inflate, M.deflate = b.crc32, b.inflate, b.deflate
  M.backend = name
end

M._use(system and 'system' or 'lua')

return M
