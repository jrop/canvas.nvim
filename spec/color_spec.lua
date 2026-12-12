--- @diagnostic disable: assign-type-mismatch, missing-fields, param-type-mismatch
-- Some cases pass malformed values on purpose, to check they are rejected.

--- Color constructors.

local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color

describe('color', function()
  it('unpacks any accepted color form into channels clamped to 0..255', function()
    assert.deep_equal({ color.unpack(color.rgb(300, -20, 10)) }, { 255, 0, 10, 255 })
    assert.deep_equal({ color.unpack '#ff8000' }, { 255, 128, 0, 255 })
    assert.deep_equal({ color.unpack(1, 2, 3) }, { 1, 2, 3, 255 })
    assert.raises(function() color.unpack { 255, 0, 0 } end, 'expected a color')
  end)

  it('mixes hex strings, and clamps t to 0..1', function()
    assert.deep_equal(color.mix('#ffffff', '#000000', 0.5), color.rgb(127.5, 127.5, 127.5))
    assert.deep_equal(color.mix(color.BLACK, color.WHITE, 2), color.WHITE)
  end)

  it('builds colors from channels, defaulting alpha to opaque', function()
    assert.deep_equal(color.rgb(1, 2, 3), { r = 1, g = 2, b = 3, a = 255 })
    assert.deep_equal(color.rgb(1, 2, 3, 4), { r = 1, g = 2, b = 3, a = 4 })
  end)

  it('parses hex strings in short, long, and alpha forms', function()
    assert.deep_equal(color.hex '#ff8800', color.rgb(255, 136, 0))
    assert.deep_equal(color.hex 'F80', color.rgb(255, 136, 0))
    assert.deep_equal(color.hex '#ff880080', color.rgb(255, 136, 0, 128))
    assert.raises(function() color.hex '#ff88' end, 'hex color')
    assert.raises(function() color.hex '#gg8800' end, 'hex color')
  end)

  it('unpacks 0xRRGGBB integers, the form nvim_get_hl returns', function()
    assert.deep_equal(color.int(0x1e90ff), color.rgb(30, 144, 255))
    assert.deep_equal(color.int(0x1e90ff, 9), color.rgb(30, 144, 255, 9))
  end)

  it('converts HSV with hue wrapping around 1', function()
    assert.deep_equal(color.hsv(0, 1, 1), color.rgb(255, 0, 0))
    assert.deep_equal(color.hsv(1 / 3, 1, 1), color.rgb(0, 255, 0))
    assert.deep_equal(color.hsv(1.5, 1, 1), color.rgb(0, 255, 255))
  end)

  it(
    'mixes by coverage, so fading toward transparent keeps the color',
    function()
      assert.deep_equal(
        color.mix(color.rgb(0, 0, 0, 0), color.rgb(200, 100, 50, 255), 0.5),
        color.rgb(200, 100, 50, 127.5)
      )
    end
  )

  it('finds the nearest xterm palette index, a cube color or a gray', function()
    assert.equal(color.xterm(0x000000), 16)
    assert.equal(color.xterm(0xff0000), 196)
    assert.equal(color.xterm(0xffffff), 231)
    assert.equal(color.xterm(0x808080), 244)
    assert.equal(color.xterm(0x5f87d7), 68)
  end)

  it('writes truecolor ANSI codes, and the default color for nil', function()
    assert.equal(color.ansi(0xff8c28, 'fg'), '\27[38;2;255;140;40m')
    assert.equal(color.ansi(0xff8c28, 'bg'), '\27[48;2;255;140;40m')
    assert.equal(color.ansi(nil, 'fg'), '\27[39m')
    assert.equal(color.ansi(nil, 'bg'), '\27[49m')
    assert.raises(function() color.ansi(0, 'front') end, "color.ansi: side must be 'fg' or 'bg'")
  end)
end)
