--- Half-block cells: an image as rows of colored text runs.

local Pixel = require 'spec.support.pixel'
local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color

describe('cells', function()
  it('shows two stacked pixels as an upper half block over a background', function()
    local img = canvas.image(1, 2)
    Pixel.set(img, 0, 0, color.rgb(255, 0, 0))
    Pixel.set(img, 0, 1, color.rgb(0, 0, 255))
    assert.deep_equal(canvas.cells(img), { { { text = '▀', fg = 0xff0000, bg = 0x0000ff } } })
  end)

  it('joins neighboring cells of the same colors into one run, row by row', function()
    local img = Pixel.fill(canvas.image(3, 4), function(x, y)
      if y >= 2 then return 0, 0, 0 end
      return x < 2 and 255 or 0, 0, 0
    end)
    assert.deep_equal(canvas.cells(img), {
      { { text = '▀▀', fg = 0xff0000, bg = 0xff0000 }, { text = '▀', fg = 0, bg = 0 } },
      { { text = '▀▀▀', fg = 0, bg = 0 } },
    })
  end)

  it('treats the missing pixels below an odd last row as transparent', function()
    local img = canvas.image(2, 4, '#ff0000'):view(0, 0, 2, 3)
    assert.deep_equal(canvas.cells(img), {
      { { text = '▀▀', fg = 0xff0000, bg = 0xff0000 } },
      { { text = '▀▀', fg = 0xff0000 } },
    })
  end)

  it('leaves the colors of fully transparent pixels unset', function()
    local img = canvas.image(3, 2)
    Pixel.set(img, 0, 0, color.rgb(255, 0, 0))
    Pixel.set(img, 1, 1, color.rgb(0, 255, 0))
    assert.deep_equal(canvas.cells(img), {
      { { text = '▀', fg = 0xff0000 }, { text = '▄', fg = 0x00ff00 }, { text = ' ' } },
    })
  end)

  it('rejects anything but an image', function()
    --- @diagnostic disable-next-line: param-type-mismatch
    assert.raises(function() canvas.cells '#ff0000' end, 'canvas.cells: expected an image')
  end)
end)
