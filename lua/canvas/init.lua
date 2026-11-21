--- canvas: an RGBA image library for LuaJIT that draws antialiased shapes and
--- text and encodes and decodes PNG, without an external image library.

local Image = require 'canvas.image'
local Path = require 'canvas.path'
local Transform = require 'canvas.transform'
local backend = require 'canvas.backend'

--- `canvas.image(w, h, paint?)` creates an image, and `canvas.image.from_bytes`
--- builds one from RGBA bytes.
--- @class canvas.ImageConstructor
--- @overload fun(w: integer, h: integer, paint?: canvas.Paint): canvas.Image
--- @field from_bytes fun(w: integer, h: integer, bytes: string): canvas.Image
local image = setmetatable({ from_bytes = Image.from_bytes }, {
  -- A tail call, so `Image.new`'s errors still name the caller's line rather
  -- than this function's.
  __call = function(_, ...) return Image.new(...) end,
})

return {
  image = image,
  path = Path.new,
  transform = Transform.new,
  color = require 'canvas.color',
  font = require 'canvas.font',
  gradient = require 'canvas.gradient',
  mask = require('canvas.mask').new,
  png = require 'canvas.png',
  --- Submit drawing that is still pending. Reading pixels (`bytes`, `edit`,
  --- `png.encode`) does this by itself; call it to start the work sooner,
  --- e.g. once a frame is drawn and before other work. On the CPU, drawing
  --- is done when its call returns, so this does nothing.
  flush = function() backend.flush() end,
  --- `canvas.backend()` names the backend drawing for this process, `'cpu'`
  --- or `'gpu'`, and why the GPU is not in use, when it is not.
  backend = setmetatable({ _use = backend._use, _break = backend._break }, {
    __call = function() return backend.status() end,
  }),
}
