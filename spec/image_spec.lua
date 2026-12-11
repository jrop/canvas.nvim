--- Image buffer: construction, pixel access, fills, views, and raw bytes.

local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local pixel = require 'spec.support.pixel'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color

--- @param img canvas.Image
--- @param x integer
--- @param y integer
--- @return integer[]
local function px(img, x, y) return { pixel.get(img, x, y) } end

describe('image', function()
  it('starts transparent unless given a fill color', function()
    assert.deep_equal(px(canvas.image(2, 2), 1, 1), { 0, 0, 0, 0 })
    assert.deep_equal(px(canvas.image(2, 2, color.rgb(10, 20, 30)), 1, 1), { 10, 20, 30, 255 })
  end)

  it('rejects non-positive and fractional sizes', function()
    assert.raises(function() canvas.image(0, 4) end, 'positive integers')
    assert.raises(function()
      canvas.image(2.5 --[[@as integer]], 4)
    end, 'positive integers')
  end)

  it('hands edit its pixels, size, and stride, and keeps what edit writes', function()
    local img = canvas.image(3, 2)
    local seen
    img:edit(function(data, w, h, stride)
      seen = { w, h, stride }
      local p = data + 1 * stride + 2 * 4
      p[0], p[1], p[2], p[3] = 1, 2, 3, 4
    end)
    assert.deep_equal(seen, { 3, 2, 12 })
    assert.deep_equal(px(img, 2, 1), { 1, 2, 3, 4 })
  end)

  it('rejects edit without a function', function()
    assert.raises(function()
      ---@diagnostic disable-next-line: param-type-mismatch
      canvas.image(1, 1):edit(nil)
    end, 'image:edit: expected a function')
  end)

  it('keeps straight color through translucent storage', function()
    local img = canvas.image(1, 1)
    pixel.set(img, 0, 0, color.rgb(200, 100, 50, 128))
    assert.deep_equal(px(img, 0, 0), { 200, 100, 50, 128 })
  end)

  it('clamps and rounds channel values on the way in', function()
    local img = canvas.image(1, 1)
    img:fill(color.rgb(300, -5, 10.6))
    assert.deep_equal(px(img, 0, 0), { 255, 0, 11, 255 })
  end)

  it('exports straight RGBA bytes row by row', function()
    local img = canvas.image(2, 1)
    pixel.set(img, 0, 0, color.rgb(1, 2, 3))
    pixel.set(img, 1, 0, color.rgb(4, 5, 6, 0))
    assert.equal(img:bytes(), '\1\2\3\255\4\5\6\0')
  end)
end)

describe('image.from_bytes', function()
  it('builds the image that bytes() describes', function()
    local img = canvas.image(3, 2)
    pixel.fill(img, function(x, y) return x * 80, y * 120, 7, 200 + x end)
    local back = canvas.image.from_bytes(3, 2, img:bytes())
    assert.equal(back.w, 3)
    assert.equal(back.h, 2)
    assert.equal(back:bytes(), img:bytes())
    assert.deep_equal(px(back, 2, 1), { 160, 120, 7, 202 })
  end)

  -- A view's rows sit a parent's width apart, so its bytes are repacked; the
  -- image built from them must have its own tight rows.
  it('round-trips a view through its packed bytes', function()
    local img = canvas.image(5, 4)
    pixel.fill(img, function(x, y) return x * 50, y * 60, 1 end)
    local v = img:view(1, 1, 3, 2)
    assert.equal(canvas.image.from_bytes(3, 2, v:bytes()):bytes(), v:bytes())
  end)

  it('copies the bytes, so drawing into it leaves the string alone', function()
    local bytes = canvas.image(1, 1, color.WHITE):bytes()
    pixel.set(canvas.image.from_bytes(1, 1, bytes), 0, 0, color.BLACK)
    assert.equal(bytes, '\255\255\255\255')
  end)
end)

describe('image views', function()
  it('share pixels with the parent at an offset', function()
    local img = canvas.image(4, 4)
    local v = img:view(1, 2, 2, 2)
    assert.equal(v.w, 2)
    assert.equal(v.h, 2)
    pixel.set(v, 0, 0, color.WHITE)
    assert.deep_equal(px(img, 1, 2), { 255, 255, 255, 255 })
    pixel.set(img, 2, 3, color.rgb(5, 5, 5))
    assert.deep_equal(px(v, 1, 1), { 5, 5, 5, 255 })
  end)

  it('clip drawing to their own rectangle', function()
    local img = canvas.image(4, 1)
    img:view(1, 0, 2, 1):fill(color.WHITE)
    assert.equal(img:bytes(), '\0\0\0\0' .. ('\255'):rep(8) .. '\0\0\0\0')
  end)

  it("clip at the parent's right and bottom edges", function()
    local img = canvas.image(4, 4)
    local v = img:view(3, 1, 5, 9)
    assert.equal(v.w, 1)
    assert.equal(v.h, 3)
    local empty = img:view(9, 9, 2, 2)
    assert.equal(empty.w, 0)
    empty:fill(color.WHITE)
    assert.equal(empty:bytes(), '')
  end)

  it('refuse a corner left of or above the parent, which would shift coordinates', function()
    assert.raises(function() canvas.image(4, 4):view(-1, 0, 2, 2) end, 'corner')
    assert.raises(function() canvas.image(4, 4):view(0, -1, 2, 2) end, 'corner')
  end)

  it('nest, and a nested view keeps the root alive', function()
    local inner = canvas.image(4, 4):view(1, 1, 3, 3):view(1, 1, 1, 1)
    collectgarbage()
    collectgarbage()
    pixel.set(inner, 0, 0, color.rgb(3, 3, 3))
    assert.deep_equal(px(inner, 0, 0), { 3, 3, 3, 255 })
  end)

  it("edit their own rectangle, with the parent's rows", function()
    local img = canvas.image(4, 3)
    img:view(1, 1, 2, 2):edit(function(data, w, h, stride)
      assert.deep_equal({ w, h, stride }, { 2, 2, 16 })
      data[0], data[1], data[2], data[3] = 7, 7, 7, 7
    end)
    assert.deep_equal(px(img, 1, 1), { 7, 7, 7, 7 })
  end)

  it('export only their own pixels', function()
    local img = canvas.image(3, 2, color.rgb(1, 1, 1))
    pixel.set(img, 1, 1, color.rgb(9, 9, 9))
    assert.equal(img:view(1, 1, 2, 1):bytes(), '\9\9\9\255\1\1\1\255')
  end)

  it('clone into an independent image', function()
    local img = canvas.image(2, 2, color.rgb(1, 2, 3))
    local copy = img:view(1, 0, 1, 2):clone()
    pixel.set(img, 1, 0, color.WHITE)
    assert.deep_equal({ copy.w, copy.h }, { 1, 2 })
    assert.deep_equal(px(copy, 0, 0), { 1, 2, 3, 255 })
  end)

  it('decodes PNG by sniffing, and refuses other formats', function()
    local png = canvas.png.encode(canvas.image(2, 1, color.rgb(255, 0, 0)))
    assert.deep_equal(px(canvas.image.decode(png), 0, 0), { 255, 0, 0, 255 })
    assert.raises(
      function() return canvas.image.decode(require 'spec.support.red_jpeg') end,
      'JPEG'
    )
  end)
end)
