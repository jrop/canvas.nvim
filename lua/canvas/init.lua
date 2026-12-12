--- canvas: an RGBA image library for LuaJIT that draws antialiased shapes and
--- text and encodes and decodes PNG, without an external image library.

local Image = require 'canvas.image'
local Path = require 'canvas.path'
local Transform = require 'canvas.transform'

--- `canvas.image(w, h, paint?)` creates an image, and `canvas.image.from_bytes`
--- builds one from RGBA bytes.
--- @class canvas.ImageConstructor
--- @overload fun(w: integer, h: integer, paint?: canvas.Paint): canvas.Image
--- @field from_bytes fun(w: integer, h: integer, bytes: string): canvas.Image
local image = setmetatable({ from_bytes = Image.from_bytes, decode = Image.decode }, {
  -- A tail call, so `Image.new`'s errors still name the caller's line rather
  -- than this function's.
  __call = function(_, ...) return Image.new(...) end,
})

return {
  image = image,
  path = Path.new,
  cells = require 'canvas.cells',
  transform = Transform.new,
  color = require 'canvas.color',
  font = require 'canvas.font',
  gradient = require 'canvas.gradient',
  pattern = Image.pattern,
  mask = require('canvas.mask').new,
  png = require 'canvas.png',
}
