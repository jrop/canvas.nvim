--- Quantizing an image's colors to a fixed palette.

local Pixel = require 'spec.support.pixel'
local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color

describe('image:quantize', function()
  it("snaps each channel to the nearest of 16 levels under 'cube16'", function()
    local img = canvas.image(1, 1, color.rgb(8, 9, 250))
    img:quantize('cube16', { dither = 'none' })
    assert.deep_equal({ Pixel.get(img, 0, 0) }, { 0, 17, 255, 255 })
  end)

  it("snaps a color to the nearest of the xterm cube's colors under 'xterm256'", function()
    local img = canvas.image(1, 1, color.rgb(60, 100, 200))
    img:quantize('xterm256', { dither = 'none' })
    assert.deep_equal({ Pixel.get(img, 0, 0) }, { 95, 95, 215, 255 })
  end)

  it("snaps to the xterm gray ramp where a gray is nearer than the cube's colors", function()
    local img = canvas.image(1, 1, color.rgb(128, 128, 128))
    img:quantize('xterm256', { dither = 'none' })
    assert.deep_equal({ Pixel.get(img, 0, 0) }, { 128, 128, 128, 255 })
  end)

  it('dithers by default, mixing the two levels around a color by how near each is', function()
    local img = canvas.image(8, 8, color.rgb(155, 0, 0))
    img:quantize 'xterm256'
    local get, counts = Pixel.reader(img), {}
    for y = 0, 7 do
      for x = 0, 7 do
        local key = table.concat({ get(x, y) }, ',')
        counts[key] = (counts[key] or 0) + 1
      end
    end
    assert.deep_equal(counts, { ['135,0,0,255'] = 32, ['175,0,0,255'] = 32 })
  end)

  it("keeps a palette's own colors, dithered or not", function()
    local cases = {
      cube16 = { { 17, 34, 255 }, { 0, 0, 0 } },
      xterm256 = { { 95, 215, 0 }, { 8, 8, 8 }, { 238, 238, 238 }, { 255, 255, 255 } },
    }
    for preset, colors in pairs(cases) do
      for _, c in ipairs(colors) do
        for _, dither in ipairs { 'bayer', 'none' } do
          local img = canvas.image(8, 8, color.rgb(c[1], c[2], c[3]))
          img:quantize(preset, { dither = dither })
          local get = Pixel.reader(img)
          for y = 0, 7 do
            for x = 0, 7 do
              assert.deep_equal({ get(x, y) }, { c[1], c[2], c[3], 255 })
            end
          end
        end
      end
    end
  end)

  it('leaves alpha as it was', function()
    local img = canvas.image(1, 1, color.rgb(60, 100, 200, 100))
    img:quantize 'cube16'
    local _, _, _, a = Pixel.get(img, 0, 0)
    assert.equal(a, 100)
  end)

  it('rejects an unknown preset or dither by name', function()
    local img = canvas.image(1, 1)
    assert.raises(
      --- @diagnostic disable-next-line: param-type-mismatch
      function() img:quantize 'cube8' end,
      "image:quantize: preset must be one of 'cube16', 'xterm256', got \"cube8\""
    )
    assert.raises(
      --- @diagnostic disable-next-line: param-type-mismatch
      function() img:quantize('cube16', { dither = 'floyd' }) end,
      'image:quantize: dither must be one of'
    )
  end)
end)
