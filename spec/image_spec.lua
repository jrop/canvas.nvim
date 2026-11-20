--- Image buffer: construction, pixel access, fills, views, and raw bytes.

local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color

--- @param img canvas.Image
--- @param x integer
--- @param y integer
--- @return integer[]
local function px(img, x, y) return { img:get(x, y) } end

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

  it('reads back what set wrote, flooring fractional coordinates', function()
    local img = canvas.image(4, 4)
    img:set(1.7, 2.2, color.rgb(1, 2, 3))
    assert.deep_equal(px(img, 1, 2), { 1, 2, 3, 255 })
  end)

  it('ignores writes and returns transparent outside the image', function()
    local img = canvas.image(2, 2)
    img:set(-1, 0, color.WHITE)
    img:set(2, 0, color.WHITE)
    assert.deep_equal(px(img, -1, 0), { 0, 0, 0, 0 })
    assert.deep_equal(px(img, 0, 5), { 0, 0, 0, 0 })
    assert.deep_equal(px(img, 0, 0), { 0, 0, 0, 0 })
  end)

  it('keeps straight color through translucent storage', function()
    local img = canvas.image(1, 1)
    img:set(0, 0, color.rgb(200, 100, 50, 128))
    assert.deep_equal(px(img, 0, 0), { 200, 100, 50, 128 })
  end)

  it('fills with a function of the pixel and its center in 0..1', function()
    local img = canvas.image(2, 2)
    local seen = {}
    img:fill(function(x, y, u, v)
      seen[#seen + 1] = { x, y, u, v }
      return x * 100, y * 100, 7
    end)
    assert.deep_equal(seen[1], { 0, 0, 0.25, 0.25 })
    assert.deep_equal(seen[4], { 1, 1, 0.75, 0.75 })
    assert.deep_equal(px(img, 1, 1), { 100, 100, 7, 255 })
  end)

  it('accepts a color table returned from a paint function', function()
    local img = canvas.image(1, 1)
    img:fill(function() return color.rgb(9, 8, 7, 6) end)
    assert.deep_equal(px(img, 0, 0), { 9, 8, 7, 6 })
  end)

  it('clamps and rounds channel values on the way in', function()
    local img = canvas.image(1, 1)
    img:fill(function() return 300, -5, 10.6 end)
    assert.deep_equal(px(img, 0, 0), { 255, 0, 11, 255 })
  end)

  it('exports straight RGBA bytes row by row', function()
    local img = canvas.image(2, 1)
    img:set(0, 0, color.rgb(1, 2, 3))
    img:set(1, 0, color.rgb(4, 5, 6, 0))
    assert.equal(img:bytes(), '\1\2\3\255\4\5\6\0')
  end)
end)

describe('image.from_bytes', function()
  it('builds the image that bytes() describes', function()
    local img = canvas.image(3, 2)
    img:fill(function(x, y) return x * 80, y * 120, 7, 200 + x end)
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
    img:fill(function(x, y) return x * 50, y * 60, 1 end)
    local v = img:view(1, 1, 3, 2)
    assert.equal(canvas.image.from_bytes(3, 2, v:bytes()):bytes(), v:bytes())
  end)

  it('copies the bytes, so drawing into it leaves the string alone', function()
    local bytes = canvas.image(1, 1, color.WHITE):bytes()
    canvas.image.from_bytes(1, 1, bytes):set(0, 0, color.BLACK)
    assert.equal(bytes, '\255\255\255\255')
  end)
end)

describe('image views', function()
  it('share pixels with the parent at an offset', function()
    local img = canvas.image(4, 4)
    local v = img:view(1, 2, 2, 2)
    assert.equal(v.w, 2)
    assert.equal(v.h, 2)
    v:set(0, 0, color.WHITE)
    assert.deep_equal(px(img, 1, 2), { 255, 255, 255, 255 })
    img:set(2, 3, color.rgb(5, 5, 5))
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
    inner:set(0, 0, color.rgb(3, 3, 3))
    assert.deep_equal(px(inner, 0, 0), { 3, 3, 3, 255 })
  end)

  it('export only their own pixels', function()
    local img = canvas.image(3, 2, color.rgb(1, 1, 1))
    img:set(1, 1, color.rgb(9, 9, 9))
    assert.equal(img:view(1, 1, 2, 1):bytes(), '\9\9\9\255\1\1\1\255')
  end)

  it('clone into an independent image', function()
    local img = canvas.image(2, 2, color.rgb(1, 2, 3))
    local copy = img:view(1, 0, 1, 2):clone()
    img:set(1, 0, color.WHITE)
    assert.deep_equal({ copy.w, copy.h }, { 1, 2 })
    assert.deep_equal(px(copy, 0, 0), { 1, 2, 3, 255 })
  end)
end)
