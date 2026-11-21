--- Compositing one image onto another: placement, clipping, scaling, filtering,
--- and the three blend modes every drawing operation shares.

local Test = require 'canvas.vendor.test'
require 'spec.support.cpu'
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

describe('image:draw', function()
  it('places a source at an integer offset, clipped to the destination', function()
    local dst = canvas.image(3, 3)
    local src = canvas.image(2, 2, color.rgb(9, 9, 9))
    dst:draw(src, 2, -1)
    assert.deep_equal(px(dst, 2, 0), { 9, 9, 9, 255 })
    assert.deep_equal(px(dst, 1, 0), { 0, 0, 0, 0 })
    assert.deep_equal(px(dst, 2, 1), { 0, 0, 0, 0 })
  end)

  it('composites source-over by default', function()
    local dst = canvas.image(1, 1, color.rgb(0, 0, 200))
    dst:draw(canvas.image(1, 1, color.rgb(200, 0, 0, 51)), 0, 0)
    -- 20% red over opaque blue.
    assert.deep_equal(px(dst, 0, 0), { 40, 0, 160, 255 })
  end)

  it('composites translucent over translucent with straight-alpha math', function()
    local dst = canvas.image(1, 1, color.rgb(0, 0, 255, 128))
    dst:draw(canvas.image(1, 1, color.rgb(255, 0, 0, 128)), 0, 0)
    -- Out alpha is 0.5 + 0.5 * 0.5; red carries 0.5 of it, blue 0.25.
    assert.deep_equal(px(dst, 0, 0), { 170, 0, 85, 192 })
  end)

  it('replaces pixels, alpha included, in replace mode', function()
    local dst = canvas.image(1, 1, color.WHITE)
    dst:draw(canvas.image(1, 1, color.rgb(1, 2, 3, 4)), 0, 0, { mode = 'replace' })
    assert.deep_equal(px(dst, 0, 0), { 1, 2, 3, 4 })
  end)

  it('accumulates light and coverage in add mode', function()
    local dst = canvas.image(1, 1, color.rgb(100, 0, 0, 128))
    local glow = canvas.image(1, 1, color.rgb(0, 100, 0, 128))
    dst:draw(glow, 0, 0, { mode = 'add' })
    assert.deep_equal(px(dst, 0, 0), { 50, 50, 0, 255 })
    dst:draw(canvas.image(1, 1, color.WHITE), 0, 0, { mode = 'add' })
    assert.deep_equal(px(dst, 0, 0), { 255, 255, 255, 255 })
  end)

  it('scales to a destination size, nearest neighbor on request', function()
    local src = canvas.image(2, 1)
    pixel.set(src, 0, 0, color.rgb(10, 0, 0))
    pixel.set(src, 1, 0, color.rgb(0, 10, 0))
    local dst = canvas.image(4, 2)
    dst:draw(src, 0, 0, { w = 4, h = 2, filter = 'nearest' })
    assert.deep_equal(px(dst, 1, 1), { 10, 0, 0, 255 })
    assert.deep_equal(px(dst, 2, 0), { 0, 10, 0, 255 })
  end)

  it('filters bilinearly by default when scaling', function()
    local src = canvas.image(2, 1)
    pixel.set(src, 0, 0, color.rgb(0, 0, 0))
    pixel.set(src, 1, 0, color.rgb(200, 0, 0))
    local dst = canvas.image(4, 1)
    dst:draw(src, 0, 0, { w = 4, h = 1 })
    -- Destination centers 0.5..3.5 land at source 0.25..1.75; the inner two
    -- sit a quarter of the way from their nearer neighbor.
    assert.deep_equal(px(dst, 0, 0), { 0, 0, 0, 255 })
    assert.deep_equal(px(dst, 1, 0), { 50, 0, 0, 255 })
    assert.deep_equal(px(dst, 2, 0), { 150, 0, 0, 255 })
    assert.deep_equal(px(dst, 3, 0), { 200, 0, 0, 255 })
  end)

  it('rounds filtered samples rather than truncating them', function()
    local src = canvas.image(2, 1)
    pixel.set(src, 0, 0, color.rgb(0, 0, 0))
    pixel.set(src, 1, 0, color.rgb(1, 0, 0))
    local dst = canvas.image(4, 1)
    dst:draw(src, 0, 0, { w = 4, h = 1 })
    -- Pixel 2 samples 3/4 of the way to red 1, i.e. 0.75, which rounds to 1.
    assert.deep_equal({ pixel.get(dst, 2, 0) }, { 1, 0, 0, 255 })
  end)

  it('does not drag colors toward black next to transparent pixels', function()
    local src = canvas.image(2, 1)
    pixel.set(src, 0, 0, color.rgb(200, 100, 0))
    local dst = canvas.image(4, 1)
    dst:draw(src, 0, 0, { w = 4, h = 1, mode = 'replace' })
    local r, g, b, a = pixel.get(dst, 1, 0)
    assert.deep_equal({ r, g, b }, { 200, 100, 0 })
    assert.equal(a, 191)
  end)

  it('draws into a view relative to its corner', function()
    local dst = canvas.image(4, 4)
    dst:view(2, 2, 2, 2):draw(canvas.image(2, 2, color.WHITE), -1, -1)
    assert.deep_equal(px(dst, 2, 2), { 255, 255, 255, 255 })
    assert.deep_equal(px(dst, 3, 3), { 0, 0, 0, 0 })
    assert.deep_equal(px(dst, 1, 1), { 0, 0, 0, 0 })
  end)

  it('places a source through a transform', function()
    -- A quarter turn about the origin, then one pixel right: the 2 x 1 source
    -- stands upright in column 0, its first pixel on top.
    local src = canvas.image(2, 1)
    pixel.set(src, 0, 0, color.rgb(200, 0, 0))
    pixel.set(src, 1, 0, color.rgb(0, 200, 0))
    local dst = canvas.image(3, 3)
    dst:draw(src, 0, 0, { transform = canvas.transform():translate(1, 0):rotate(math.pi / 2) })
    assert.deep_equal(px(dst, 0, 0), { 200, 0, 0, 255 })
    assert.deep_equal(px(dst, 0, 1), { 0, 200, 0, 255 })
    assert.deep_equal(px(dst, 1, 0), { 0, 0, 0, 0 })
  end)

  it('antialiases the edges of a rotated source', function()
    local dst = canvas.image(20, 20)
    local t = canvas.transform():translate(10, 2):rotate(math.pi / 4)
    dst:draw(canvas.image(8, 8, color.WHITE), 0, 0, { transform = t })
    local partial, get = 0, pixel.reader(dst)
    for y = 0, 19 do
      for x = 0, 19 do
        local a = select(4, get(x, y))
        if a > 0 and a < 255 then partial = partial + 1 end
      end
    end
    assert.ok(partial > 10, ('%d partly covered pixels'):format(partial))
    assert.deep_equal(px(dst, 10, 8), { 255, 255, 255, 255 })
  end)

  it('covers edge pixels partly at a fractional offset', function()
    local dst = canvas.image(4, 1)
    dst:draw(canvas.image(2, 1, color.WHITE), 0.5, 0)
    assert.deep_equal(px(dst, 0, 0), { 255, 255, 255, 128 })
    assert.deep_equal(px(dst, 1, 0), { 255, 255, 255, 255 })
    assert.deep_equal(px(dst, 2, 0), { 255, 255, 255, 128 })
  end)

  it('draws an image onto itself from its pixels as they were', function()
    local img = canvas.image(4, 1)
    pixel.set(img, 0, 0, color.rgb(10, 0, 0))
    img:draw(img, 1, 0)
    assert.deep_equal({ px(img, 1, 0), px(img, 2, 0) }, { { 10, 0, 0, 255 }, { 0, 0, 0, 0 } })
  end)
end)
