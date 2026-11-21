--- Clip masks: per-pixel coverage that limits where drawing lands.
---
--- A mask is the stateless form of the HTML canvas's `clip()`. Instead of a
--- clip region held by a drawing context, it is a value built once and passed
--- to any drawing call as `clip`, so it never has to be saved and restored. A
--- fresh mask covers nothing; filling paths into it adds their antialiased
--- coverage, the way tiny-skia's `Mask` works.

local Path = require 'canvas.path'
local backend = require 'canvas.backend'
local options = require 'canvas.options'
local transform = require 'canvas.transform'

local M = {}

--- A mask is a target on the backend: a surface of one coverage byte per
--- pixel, so it lives wherever the images it clips live.
--- @class canvas.Mask: canvas.Target
--- @field w integer
--- @field h integer
local Mask = {}
Mask.__index = Mask

--- @param v any
--- @return boolean
function M.is(v) return getmetatable(v) == Mask end

--- An empty mask, for clipping an image of the same size.
--- @param w integer
--- @param h integer
--- @return canvas.Mask
function M.new(w, h)
  options.size('canvas.mask', w, h)
  return setmetatable(
    { w = w, h = h, _surface = backend.surface(w, h, 'a8'), _x = 0, _y = 0 },
    Mask
  )
end

local FILL_OPTIONS = {
  transform = transform.OPTION,
  rule = Path.RULE_OPTION,
}

--- @class canvas.MaskFillOpts
--- @field transform? canvas.Transform Maps the path's coordinates to mask pixels.
--- @field rule? canvas.FillRule Defaults to `'nonzero'`.

--- Add a path's coverage to the mask. Overlapping shapes combine like
--- coverage does in `'over'` blending, so their union is what stays visible.
--- @param path canvas.Path
--- @param opts? canvas.MaskFillOpts
--- @return canvas.Mask self
function Mask:fill_path(path, opts)
  if not Path.is(path) then error('mask:fill_path: path must be a path', 2) end
  opts = options.check(opts, FILL_OPTIONS, 'mask:fill_path') --[[@as canvas.MaskFillOpts]]
  --- @type canvas.MaskCommand
  local cmd = {
    kind = 'mask',
    target = self,
    path = path,
    transform = opts.transform,
    rule = opts.rule --[[@as canvas.FillRule]],
  }
  backend.draw(cmd)
  return self
end

return M
