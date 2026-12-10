--- @diagnostic disable: param-type-mismatch, missing-fields, missing-parameter
-- Every case passes a malformed value on purpose, to check it is rejected.

--- Misuse raises an error that names the problem, instead of drawing a default.

local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local pixel = require 'spec.support.pixel'
local describe, it = Test.describe, Test.it
local assert = Test.assert
local color = canvas.color

local square = canvas.path():rect(0, 0, 2, 2)

describe('option checking', function()
  it('rejects an unknown option value and lists the allowed ones', function()
    local img = canvas.image(4, 4)
    assert.raises(
      function() img:fill_path(square, color.WHITE, { mode = 'multiply' }) end,
      "mode must be one of 'over', 'add', 'replace'"
    )
    assert.raises(
      function() img:fill_path(square, color.WHITE, { rule = 'even-odd' }) end,
      'rule must be one of'
    )
    assert.raises(
      function() img:stroke_path(square, color.WHITE, { cap = 'rounded' }) end,
      'cap must be one of'
    )
    assert.raises(
      function() img:draw(img, 0, 0, { filter = 'linear' }) end,
      'filter must be one of'
    )
    assert.raises(
      function() img:text('a', 0, 0, color.WHITE, { align = 'middle' }) end,
      'align must be one of'
    )
  end)

  it('rejects an unknown option name and lists the known ones', function()
    local img = canvas.image(4, 4)
    assert.raises(
      function() img:stroke_path(square, color.WHITE, { line_width = 6 }) end,
      'unknown option "line_width"'
    )
    assert.raises(function() canvas.path():stroke { colour = 1 } end, 'unknown option "colour"')
  end)

  it('rejects an option of the wrong type', function()
    local img = canvas.image(4, 4)
    assert.raises(
      function() img:stroke_path(square, color.WHITE, { width = '2' }) end,
      'width must be a number'
    )
    assert.raises(
      function() img:fill_path(square, color.WHITE, 'over') end,
      'options must be a table'
    )
  end)
end)

describe('paint checking', function()
  it('accepts a hex string as a paint', function()
    local img = canvas.image(2, 2)
    img:fill_path(square, '#ff8000')
    assert.deep_equal({ pixel.get(img, 0, 0) }, { 255, 128, 0, 255 })
  end)

  it('names the accepted forms when a paint is not one of them', function()
    local img = canvas.image(2, 2)
    assert.raises(function() img:fill_path(square, { 255, 0, 0 }) end, 'paint must be')
    assert.raises(function() img:fill_path(square, nil) end, 'paint must be')
  end)

  it('rejects a function, which is no longer a paint', function()
    local img = canvas.image(2, 2)
    assert.raises(function()
      img:fill_path(square, function() end)
    end, 'or a pattern; got function')
  end)
end)

describe('transform checking', function()
  it('raises for a transform that collapses the plane, whatever the paint', function()
    local img = canvas.image(4, 4)
    local flat = canvas.transform():scale(0)
    assert.raises(
      function() img:fill_path(square, color.WHITE, { transform = flat }) end,
      'must be an invertible transform'
    )
    assert.raises(
      function() img:draw(img, 0, 0, { transform = flat }) end,
      'must be an invertible transform'
    )
  end)
end)

describe('argument checking', function()
  local img = canvas.image(4, 4)

  --- An error message that names the call and points at this spec's line.
  --- @param fn fun()
  --- @param text string
  local function raises_here(fn, text)
    local err = assert.raises(fn, text)
    assert.contains(err, 'errors_spec.lua:')
  end

  it('checks what kind of object an option holds', function()
    raises_here(
      function() img:fill_path(square, color.WHITE, { transform = {} }) end,
      'image:fill_path: transform must be an invertible transform'
    )
    raises_here(
      function() img:text('a', 0, 0, color.WHITE, { font = {} }) end,
      'image:text: font must be a font'
    )
    raises_here(
      function() img:fill_path(square, color.WHITE, { clip = {} }) end,
      'image:fill_path: clip must be a mask'
    )
  end)

  it('rejects size and scale together, naming each text call', function()
    local font = require 'spec.support.font'
    local both = { size = 16, scale = 2 }
    local both_with_font = { size = 16, scale = 2, font = font }
    raises_here(function() font:measure('ab', both) end, 'font:measure: size and scale')
    raises_here(function() font:layout('ab', both) end, 'font:layout: size and scale')
    raises_here(function() font:wrap('ab', 10, both) end, 'font:wrap: size and scale')
    raises_here(function() font:metrics(both) end, 'font:metrics: size and scale')
    raises_here(function() font:advance(97, both) end, 'font:advance: size and scale')
    raises_here(function() font:path('ab', 0, 0, both) end, 'font:path: size and scale')
    raises_here(
      function() img:text('ab', 0, 0, color.WHITE, both_with_font) end,
      'image:text: size and scale'
    )
  end)

  it('checks number ranges, NaN included', function()
    raises_here(
      function() img:stroke_path(square, color.WHITE, { width = -3 }) end,
      'width must be a number >= 0'
    )
    raises_here(
      function() img:stroke_path(square, color.WHITE, { width = 0 / 0 }) end,
      'width must be a number >= 0'
    )
    raises_here(
      function() img:stroke_path(square, color.WHITE, { miter_limit = 0.5 }) end,
      'miter_limit must be a number >= 1'
    )
    raises_here(
      function() img:text('a', 0, 0, color.WHITE, { scale = 0 }) end,
      'scale must be a number > 0'
    )
    raises_here(function() img:draw(img, 0, 0, { w = -5 }) end, 'w must be a number > 0')
    raises_here(
      function() img:fill_path(square, color.WHITE, { opacity = 0 / 0 }) end,
      'opacity must be a number in 0..1'
    )
  end)

  it('checks positional arguments', function()
    raises_here(function() img:fill_path '#fff' end, 'image:fill_path: path must be a path')
    raises_here(function() img:draw('x', 0, 0) end, 'image:draw: src must be an image')
    raises_here(function() img:text(1, 2, 'a') end, 'image:text: str must be a string')
    raises_here(function() canvas.path():move_to(1) end, 'path:move_to: expected numbers')
    raises_here(
      function() canvas.transform(2) end,
      'canvas.transform: expected no arguments or six numbers'
    )
    raises_here(function() img:edit(7) end, 'image:edit: expected a function')
  end)

  it('checks a paint where it is passed', function()
    raises_here(
      function() img:fill_path(square, { 255, 0, 0 }) end,
      'image:fill_path: paint must be'
    )
    raises_here(function() canvas.image(2, 2, 7) end, 'canvas.image: paint must be')
  end)

  it('checks the size and length given to image.from_bytes', function()
    raises_here(
      function() canvas.image.from_bytes(0, 1, '') end,
      'canvas.image.from_bytes: width and height must be positive integers'
    )
    raises_here(function()
      canvas.image.from_bytes(1, 1, {} --[[@as string]])
    end, 'canvas.image.from_bytes: expected a string of RGBA bytes')
    raises_here(
      function() canvas.image.from_bytes(2, 2, ('\0'):rep(15)) end,
      'canvas.image.from_bytes: 2x2 RGBA needs 16 bytes, got 15'
    )
  end)

  it('names the caller of canvas.image, through its callable table', function()
    raises_here(function() canvas.image(0, 1) end, 'canvas.image: width and height')
  end)
end)
