--- PNG encoding and decoding.
---
--- Encoding is lossless and picks the smallest exact format for the pixels it
--- is given: an image with 256 or fewer distinct colors becomes an indexed
--- palette, and translucent palette entries travel in a `tRNS` chunk; anything
--- else becomes 8-bit RGB, or RGBA when a pixel is translucent. The encoder
--- never changes a pixel: what decodes is exactly what was drawn.
---
--- Decoding accepts non-interlaced images of every color type and bit depth.
--- 16-bit channels keep their high byte, because canvas stores 8 bits per
--- channel.

local Image = require 'canvas.image'
local bit = require 'bit'
local ffi = require 'ffi'
local zlib = require 'canvas.zlib'

local arshift, band, bor, bxor, lshift, rshift =
  bit.arshift, bit.band, bit.bor, bit.bxor, bit.lshift, bit.rshift

local M = {}

local SIGNATURE = '\137PNG\r\n\26\n'

--------------------------------------------------------------------------------
-- The Paeth predictor, shared by decoding and encoding
--------------------------------------------------------------------------------

--- @param x integer
--- @return integer
local function abs(x)
  local m = arshift(x, 31)
  return bxor(x, m) - m
end

--- The Paeth predictor, i.e., whichever of `a` (left), `b` (up), and `c`
--- (up-left) is closest to `a + b - c`, ties going to `a`, then `b`.
---
--- It selects with sign masks rather than `if`s. It runs once per byte in
--- both filtering loops, and its branches go whichever way the image does, so
--- each one forked the compiled loop into side traces.
--- @param a integer
--- @param b integer
--- @param c integer
--- @return integer
local function paeth(a, b, c)
  local pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
  -- -1 when `a` loses to `b` or to `c`, and -1 when `b` loses to `c`.
  local not_a = bor(arshift(pb - pa, 31), arshift(pc - pa, 31))
  local not_b = arshift(pc - pb, 31)
  local b_or_c = bxor(b, band(bxor(b, c), not_b))
  return bxor(a, band(bxor(a, b_or_c), not_a))
end

--------------------------------------------------------------------------------
-- Decode
--------------------------------------------------------------------------------

--- @param s string
--- @param i integer 1-based
--- @return integer
local function u32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  return ((a * 256 + b) * 256 + c) * 256 + d
end

-- Samples per pixel for each color type.
--- @type table<integer, integer>
local CHANNELS = { [0] = 1, [2] = 3, [3] = 1, [4] = 2, [6] = 4 }

--- The chunks a decoder needs, checksums verified, with IDAT data joined.
--- @class canvas.png.Chunks
--- @field IHDR? string
--- @field PLTE? string
--- @field tRNS? string
--- @field IDAT string

--- @param bytes string
--- @return canvas.png.Chunks
local function read_chunks(bytes)
  local base = ffi.cast('const uint8_t *', bytes) --[[@as canvas.Ptr]]
  local chunks, idat = {}, {}
  local i = 9
  while true do
    if i + 11 > #bytes then error('png.decode: truncated file', 3) end
    local len = u32(bytes, i)
    local kind = bytes:sub(i + 4, i + 7)
    if i + 11 + len > #bytes then error('png.decode: truncated ' .. kind .. ' chunk', 3) end
    if zlib.crc32(base + i + 3, len + 4) ~= u32(bytes, i + 8 + len) then
      error('png.decode: ' .. kind .. ' chunk checksum mismatch', 3)
    end
    if kind == 'IEND' then break end
    local data = bytes:sub(i + 8, i + 7 + len)
    if kind == 'IDAT' then
      idat[#idat + 1] = data
    else
      chunks[kind] = data
    end
    i = i + 12 + len
  end
  chunks.IDAT = table.concat(idat)
  return chunks
end

--- Undo each row's filter in place. `raw` holds `h` rows, each a filter-type
--- byte followed by `rowbytes` filtered bytes.
---
--- The first pixel of a row has no left neighbor, which the filters treat as
--- zero. Each loop handles those `bpp` bytes apart, so the loop over the rest
--- of the row tests nothing per byte.
--- @param raw canvas.Ptr
--- @param h integer
--- @param rowbytes integer
--- @param bpp integer
local function unfilter(raw, h, rowbytes, bpp)
  local prev = ffi.new('uint8_t[?]', rowbytes) --[[@as canvas.Ptr]]
  for y = 0, h - 1 do
    local filter = raw[y * (rowbytes + 1)]
    local row = raw + y * (rowbytes + 1) + 1
    if filter == 1 then
      for x = bpp, rowbytes - 1 do
        row[x] = row[x] + row[x - bpp]
      end
    elseif filter == 2 then
      for x = 0, rowbytes - 1 do
        row[x] = row[x] + prev[x]
      end
    elseif filter == 3 then
      for x = 0, bpp - 1 do
        row[x] = row[x] + rshift(prev[x], 1)
      end
      for x = bpp, rowbytes - 1 do
        row[x] = row[x] + rshift(row[x - bpp] + prev[x], 1)
      end
    elseif filter == 4 then
      -- With no left or up-left neighbor, Paeth predicts the byte above.
      for x = 0, bpp - 1 do
        row[x] = row[x] + prev[x]
      end
      for x = bpp, rowbytes - 1 do
        row[x] = row[x] + paeth(row[x - bpp], prev[x], prev[x - bpp])
      end
    elseif filter ~= 0 then
      error('png.decode: unknown filter type ' .. filter, 3)
    end
    prev = row
  end
end

--- The palette as four bytes per entry, alpha from `tRNS` or else opaque, and
--- the number of entries, which bounds the valid indices.
--- @param palette string The PLTE chunk.
--- @param alpha? string The tRNS chunk.
--- @return canvas.Ptr lut
--- @return integer colors
local function palette_lut(palette, alpha)
  local colors = math.min(256, math.floor(#palette / 3))
  local lut = ffi.new('uint8_t[?]', 1024) --[[@as canvas.Ptr]]
  for i = 0, colors - 1 do
    local r, g, b = palette:byte(i * 3 + 1, i * 3 + 3)
    lut[i * 4], lut[i * 4 + 1], lut[i * 4 + 2] = r, g, b
    lut[i * 4 + 3] = alpha and alpha:byte(i + 1) or 255
  end
  return lut, colors
end

--- Decode PNG bytes into an image.
--- A new image holding `w * h` pixels decoded into `out`, packed four bytes
--- each with no row padding.
--- @param w integer
--- @param h integer
--- @param out canvas.Ptr
--- @return canvas.Image
local function to_image(w, h, out)
  return Image.new(w, h):edit(function(data, _, _, stride)
    for y = 0, h - 1 do
      ffi.copy(data + y * stride, out + y * w * 4, w * 4)
    end
  end)
end

--- @param bytes string
--- @return canvas.Image
function M.decode(bytes)
  if type(bytes) ~= 'string' then error('png.decode: expected a string of PNG bytes', 2) end
  if bytes:sub(1, 8) ~= SIGNATURE then error('png.decode: not a PNG file', 2) end
  local chunks = read_chunks(bytes)
  local ihdr = chunks.IHDR
  if not ihdr or #ihdr < 13 then error('png.decode: missing IHDR', 2) end
  local w, h = u32(ihdr, 1), u32(ihdr, 5)
  local depth, ctype, interlace = ihdr:byte(9), ihdr:byte(10), ihdr:byte(13)
  if interlace ~= 0 then error('png.decode: interlaced images are not supported', 2) end
  local channels = CHANNELS[ctype]
  if not channels then error('png.decode: unknown color type ' .. ctype, 2) end
  local palette, alpha = chunks.PLTE or '', chunks.tRNS
  if ctype == 3 and palette == '' then error('png.decode: palette image without PLTE', 2) end

  local bits = channels * depth
  local rowbytes = math.ceil(w * bits / 8)
  -- Filters predict from the byte one pixel to the left, or from the previous
  -- byte when pixels are smaller than a byte.
  local bpp = math.max(1, rshift(bits, 3))
  local want = h * (rowbytes + 1)
  local ok, raw, rawlen = pcall(zlib.inflate, chunks.IDAT, want)
  if not ok then error(('png.decode: corrupt image data (%s)'):format(tostring(raw)), 2) end
  if rawlen < want then error('png.decode: image data is too short', 2) end

  unfilter(raw, h, rowbytes, bpp)

  -- Decoded into a buffer of its own, and copied into the image at the end,
  -- because the image's pixels belong to the backend.
  local out = ffi.new('uint8_t[?]', w * h * 4) --[[@as canvas.Ptr]]
  -- Only palette images read it, and it costs one 1KB table to build.
  local lut, colors = palette_lut(palette, alpha)

  -- The common 8-bit layouts get loops of their own, because the general path
  -- below decides depth and color type per sample, and those decisions were
  -- most of decode time. 8-bit RGBA rows are already canvas's own layout.
  if depth == 8 and ctype == 6 then
    for y = 0, h - 1 do
      ffi.copy(out + y * w * 4, raw + y * (rowbytes + 1) + 1, w * 4)
    end
    return to_image(w, h, out)
  end
  if depth == 8 and ctype == 2 then
    for y = 0, h - 1 do
      local row, p = raw + y * (rowbytes + 1) + 1, out + y * w * 4
      for x = 0, w - 1 do
        p[x * 4], p[x * 4 + 1], p[x * 4 + 2], p[x * 4 + 3] =
          row[x * 3], row[x * 3 + 1], row[x * 3 + 2], 255
      end
    end
    return to_image(w, h, out)
  end
  if depth == 8 and ctype == 3 then
    for y = 0, h - 1 do
      local row, p = raw + y * (rowbytes + 1) + 1, out + y * w * 4
      for x = 0, w - 1 do
        local i = row[x]
        if i >= colors then error('png.decode: palette index out of range', 2) end
        i = i * 4
        p[x * 4], p[x * 4 + 1], p[x * 4 + 2], p[x * 4 + 3] =
          lut[i], lut[i + 1], lut[i + 2], lut[i + 3]
      end
    end
    return to_image(w, h, out)
  end

  local max = lshift(1, math.min(depth, 8)) - 1
  -- Reads sample `s` of a row, i.e. one channel of one pixel, scaled to 8 bits
  -- when it is narrower than a byte. Palette indices are not scaled.
  --- @param row canvas.Ptr
  --- @param s integer
  --- @return integer
  local function sample(row, s)
    if depth == 8 then return row[s] end
    if depth == 16 then return row[s * 2] end
    local v = band(rshift(row[rshift(s * depth, 3)], 8 - depth - (s * depth) % 8), max)
    if ctype == 3 then return v end
    return math.floor(v * 255 / max + 0.5)
  end

  for y = 0, h - 1 do
    local row = raw + y * (rowbytes + 1) + 1
    local p = out + y * w * 4
    for x = 0, w - 1 do
      local s, o = x * channels, x * 4
      if ctype == 6 then
        p[o], p[o + 1], p[o + 2], p[o + 3] =
          sample(row, s), sample(row, s + 1), sample(row, s + 2), sample(row, s + 3)
      elseif ctype == 2 then
        p[o], p[o + 1], p[o + 2], p[o + 3] =
          sample(row, s), sample(row, s + 1), sample(row, s + 2), 255
      elseif ctype == 0 then
        local v = sample(row, s)
        p[o], p[o + 1], p[o + 2], p[o + 3] = v, v, v, 255
      elseif ctype == 4 then
        local v = sample(row, s)
        p[o], p[o + 1], p[o + 2], p[o + 3] = v, v, v, sample(row, s + 1)
      else
        local i = sample(row, s)
        if i >= colors then error('png.decode: palette index out of range', 2) end
        i = i * 4
        p[o], p[o + 1], p[o + 2], p[o + 3] = lut[i], lut[i + 1], lut[i + 2], lut[i + 3]
      end
    end
  end
  return to_image(w, h, out)
end

--------------------------------------------------------------------------------
-- Encode
--------------------------------------------------------------------------------

--- @param v integer
--- @return string
local function be32(v)
  return string.char(
    band(rshift(v, 24), 0xFF),
    band(rshift(v, 16), 0xFF),
    band(rshift(v, 8), 0xFF),
    band(v, 0xFF)
  )
end

--- An image's pixels as the encoder reads them: read once, as packed rows of
--- straight RGBA, wherever the image's pixels live.
--- @class canvas.png.Pixels
--- @field w integer
--- @field h integer
--- @field _data canvas.Ptr
--- @field _stride integer
--- @field _bytes string What `_data` points into, kept alive with it.

--- @param kind string
--- @param data string
--- @return string
local function chunk(kind, data)
  local body = kind .. data
  return be32(#data)
    .. body
    .. be32(zlib.crc32(ffi.cast('const uint8_t *', body) --[[@as canvas.Ptr]], #body))
end

--- A pixel's four bytes as one number, `r << 24 | g << 16 | b << 8 | a`, the
--- key a palette is built and looked up by.
--- @param p canvas.Ptr
--- @param i integer The pixel's first byte.
--- @return integer
local function key_at(p, i) return ((p[i] * 256 + p[i + 1]) * 256 + p[i + 2]) * 256 + p[i + 3] end

--- Collect the distinct colors of `img`, giving up past 256.
---
--- Translucent colors are ordered first, so the `tRNS` chunk, which lists alpha
--- per palette entry and may stop early, only has to cover them.
--- @param img canvas.png.Pixels
--- @return integer[]? keys Palette in index order, as `r << 24 | g << 16 | b << 8 | a` numbers.
--- @return table<integer, integer>? index Key to palette index.
--- @return integer translucent How many leading entries have alpha below 255.
local function palette_of(img)
  local seen, keys = {}, {}
  -- Most pixels repeat the one before them, and comparing the four bytes as
  -- one word is far cheaper than a table lookup, so only a change of color
  -- reaches `seen`. The first pixel always counts as a change, because no
  -- pixel has the sentinel's value of -1 in a number.
  local last = -1
  for y = 0, img.h - 1 do
    local p = img._data + y * img._stride
    local words = ffi.cast('const uint32_t *', p) --[[@as canvas.Ptr]]
    for x = 0, img.w - 1 do
      local word = words[x]
      if word ~= last then
        last = word
        local key = key_at(p, x * 4)
        if not seen[key] then
          if #keys == 256 then return nil, nil, 0 end
          seen[key] = true
          keys[#keys + 1] = key
        end
      end
    end
  end
  table.sort(keys, function(a, b)
    local ta, tb = a % 256 < 255, b % 256 < 255
    if ta ~= tb then return ta end
    return a < b
  end)
  local index, translucent = {}, 0
  for n, key in ipairs(keys) do
    index[key] = n - 1
    if key % 256 < 255 then translucent = n end
  end
  return keys, index, translucent
end

--- The PLTE chunk, plus a tRNS chunk when any entry is translucent.
--- @param keys integer[]
--- @param translucent integer
--- @return string
local function palette_chunks(keys, translucent)
  local colors, alphas = {}, {}
  for n, key in ipairs(keys) do
    local a = key % 256
    colors[n] = string.char(
      math.floor(key / 16777216),
      math.floor(key / 65536) % 256,
      math.floor(key / 256) % 256
    )
    if n <= translucent then alphas[n] = string.char(a) end
  end
  local out = chunk('PLTE', table.concat(colors))
  if translucent == 0 then return out end
  return out .. chunk('tRNS', table.concat(alphas))
end

--- Scanlines of palette indices. They are left unfiltered, as the PNG
--- specification recommends: indices are labels, so differences between
--- neighbors carry no meaning.
--- @param img canvas.png.Pixels
--- @param index table<integer, integer>
--- @return canvas.Ptr raw
--- @return integer len
local function indexed_rows(img, index)
  local w, h = img.w, img.h
  local len = h * (w + 1)
  local raw = ffi.new('uint8_t[?]', len) --[[@as canvas.Ptr]]
  -- As in `palette_of`, a pixel equal to the one before reuses its index.
  local last, last_index = -1, 0
  for y = 0, h - 1 do
    local p = img._data + y * img._stride
    local words = ffi.cast('const uint32_t *', p) --[[@as canvas.Ptr]]
    local o = y * (w + 1) + 1
    for x = 0, w - 1 do
      local word = words[x]
      if word ~= last then
        last, last_index = word, index[key_at(p, x * 4)]
      end
      raw[o + x] = last_index
    end
  end
  return raw, len
end

--- @param img canvas.png.Pixels
--- @return boolean
local function opaque(img)
  for y = 0, img.h - 1 do
    local p = img._data + y * img._stride
    for i = 3, img.w * 4 - 1, 4 do
      if p[i] ~= 255 then return false end
    end
  end
  return true
end

--- The image's pixels without their alpha bytes, packed row after row.
--- @param img canvas.png.Pixels
--- @return canvas.Ptr
local function rgb_pixels(img)
  local w = img.w
  local out = ffi.new('uint8_t[?]', w * img.h * 3) --[[@as canvas.Ptr]]
  for y = 0, img.h - 1 do
    local p, q = img._data + y * img._stride, out + y * w * 3
    for x = 0, w - 1 do
      q[x * 3], q[x * 3 + 1], q[x * 3 + 2] = p[x * 4], p[x * 4 + 1], p[x * 4 + 2]
    end
  end
  return out
end

--- The size of a residual as the filter heuristic scores it: the low byte of
--- `d`, read as a signed byte, made positive. Sign masks stand in for a
--- `v < 128` test, which went whichever way the image did.
--- @param d integer
--- @return integer
local function magnitude(d) return abs(arshift(lshift(d, 24), 24)) end

--- Whether `n` bytes at `a` and `b` match, compared a word at a time where
--- the length allows. It stops at the first difference, so a row that
--- differs early costs almost nothing.
--- @param a canvas.Ptr
--- @param b canvas.Ptr
--- @param n integer
--- @return boolean
local function same_bytes(a, b, n)
  local wa = ffi.cast('const uint32_t *', a) --[[@as canvas.Ptr]]
  local wb = ffi.cast('const uint32_t *', b) --[[@as canvas.Ptr]]
  local words = rshift(n, 2)
  for i = 0, words - 1 do
    if wa[i] ~= wb[i] then return false end
  end
  for i = words * 4, n - 1 do
    if a[i] ~= b[i] then return false end
  end
  return true
end

--- Filter one row into `out`, choosing the filter whose output has the
--- smallest sum of absolute values (as signed bytes). That is the heuristic
--- the PNG specification suggests: small residuals mean long runs of
--- near-zero bytes, which is what LZ77 compresses.
---
--- All five filters' residuals are computed in one pass, side by side, into
--- `cand`; trying them one at a time put a five-way branch in the inner loop,
--- which made filtering half of encode time.
--- @param row canvas.Ptr
--- @param prev canvas.Ptr The row above, or zeros for the first row.
--- @param out canvas.Ptr The filter-type byte, then `rowbytes` residuals.
--- @param cand canvas.Ptr Scratch for filters 1-4, `rowbytes` bytes each.
--- @param rowbytes integer
--- @param bpp integer Bytes per pixel, the distance to the "left" neighbor.
local function filter_row(row, prev, out, cand, rowbytes, bpp)
  local c1, c2, c3, c4 = cand, cand + rowbytes, cand + 2 * rowbytes, cand + 3 * rowbytes
  local s0, s1, s2, s3, s4 = 0, 0, 0, 0, 0
  -- The first pixel has no left neighbor, which the filters treat as zero.
  -- Handling it apart keeps a per-byte test out of the loop below.
  for x = 0, bpp - 1 do
    local cur, up = row[x], prev[x]
    local d2, d3 = cur - up, cur - rshift(up, 1)
    c1[x], c2[x], c3[x], c4[x] = cur, d2, d3, d2
    s0, s1, s2 = s0 + magnitude(cur), s1 + magnitude(cur), s2 + magnitude(d2)
    s3, s4 = s3 + magnitude(d3), s4 + magnitude(d2)
  end
  for x = bpp, rowbytes - 1 do
    local cur, up, left, up_left = row[x], prev[x], row[x - bpp], prev[x - bpp]
    local d1, d2 = cur - left, cur - up
    local d3, d4 = cur - rshift(left + up, 1), cur - paeth(left, up, up_left)
    -- Storing into uint8_t keeps the low byte, i.e., the residual mod 256.
    c1[x], c2[x], c3[x], c4[x] = d1, d2, d3, d4
    s0, s1, s2 = s0 + magnitude(cur), s1 + magnitude(d1), s2 + magnitude(d2)
    s3, s4 = s3 + magnitude(d3), s4 + magnitude(d4)
  end
  -- Ties go to the lower filter number.
  local best, score = 0, s0
  if s1 < score then
    best, score = 1, s1
  end
  if s2 < score then
    best, score = 2, s2
  end
  if s3 < score then
    best, score = 3, s3
  end
  if s4 < score then best = 4 end
  out[0] = best
  ffi.copy(out + 1, best == 0 and row or cand + (best - 1) * rowbytes, rowbytes)
end

--- Filter `rows` rows of `rowbytes` bytes, read from `src` every `stride`
--- bytes, into PNG scanlines.
--- @param src canvas.Ptr
--- @param stride integer
--- @param rows integer
--- @param rowbytes integer
--- @param bpp integer Bytes per pixel, the distance to the "left" neighbor.
--- @return canvas.Ptr raw
--- @return integer len
local function filter_rows(src, stride, rows, rowbytes, bpp)
  local len = rows * (rowbytes + 1)
  local raw = ffi.new('uint8_t[?]', len) --[[@as canvas.Ptr]]
  local cand = ffi.new('uint8_t[?]', 4 * rowbytes) --[[@as canvas.Ptr]]
  local zero = ffi.new('uint8_t[?]', rowbytes) --[[@as canvas.Ptr]]
  local prev = zero
  for y = 0, rows - 1 do
    local row, out = src + y * stride, raw + y * (rowbytes + 1)
    if y > 0 and same_bytes(row, prev, rowbytes) then
      -- A row that repeats the one above, which flat UI content is mostly
      -- made of, skips scoring: the Up filter's residuals are all zero, which
      -- no filter beats, and `raw` is zeroed already. The heuristic breaks
      -- ties toward None, which ties only when the row itself is all zero; a
      -- None byte then extends the zero run that deflate is already matching.
      out[0] = same_bytes(row, zero, rowbytes) and 0 or 2
    else
      filter_row(row, prev, out, cand, rowbytes, bpp)
    end
    prev = row
  end
  return raw, len
end

--- Encode an image as PNG bytes, losslessly.
--- @param img canvas.Image
--- @return string
function M.encode(img)
  if not Image.is(img) then error('png.encode: expected an image', 2) end
  local w, h = img.w, img.h
  if w == 0 or h == 0 then error('png.encode: cannot encode an empty image', 2) end
  local bytes = img:bytes()
  --- @type canvas.png.Pixels
  local px = {
    w = w,
    h = h,
    _data = ffi.cast('const uint8_t *', bytes) --[[@as canvas.Ptr]],
    _stride = w * 4,
    _bytes = bytes,
  }
  local keys, index, translucent = palette_of(px)
  local ctype, palette, raw, len = nil, '', nil, nil
  if keys and index then
    ctype, palette = 3, palette_chunks(keys, translucent)
    raw, len = indexed_rows(px, index)
  elseif opaque(px) then
    ctype = 2
    raw, len = filter_rows(rgb_pixels(px), w * 3, h, w * 3, 3)
  else
    ctype = 6
    raw, len = filter_rows(px._data, px._stride, h, w * 4, 4)
  end
  return SIGNATURE
    .. chunk('IHDR', be32(w) .. be32(h) .. string.char(8, ctype, 0, 0, 0))
    .. palette
    .. chunk('IDAT', zlib.deflate(raw, len))
    .. chunk('IEND', '')
end

return M
