--- Clip masks: per-pixel coverage that limits where drawing lands.
---
--- A mask is the stateless form of the HTML canvas's `clip()`. Instead of a
--- clip region held by a drawing context, it is a value built once and passed
--- to any drawing call as `clip`, so it never has to be saved and restored. A
--- fresh mask covers nothing; filling paths into it adds their antialiased
--- coverage, the way tiny-skia's `Mask` works.

local Path = require 'canvas.path'
local ffi = require 'ffi'
local options = require 'canvas.options'
local raster = require 'canvas.raster'
local transform = require 'canvas.transform'

local M = {}

--- @class canvas.Mask
--- @field w integer
--- @field h integer
--- @field _data canvas.Ptr One coverage byte per pixel, row-major.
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
  if type(w) ~= 'number' or type(h) ~= 'number' or w < 1 or h < 1 or w % 1 ~= 0 or h % 1 ~= 0 then
    error('canvas.mask: width and height must be positive integers', 2)
  end
  return setmetatable({
    w = w,
    h = h,
    _data = ffi.new('uint8_t[?]', w * h) --[[@as canvas.Ptr]],
  }, Mask)
end

local FILL_OPTIONS = {
  transform = transform.OPTION,
  rule = options.enum({ 'nonzero', 'evenodd' }, 'nonzero'),
}

--- @class canvas.MaskFillOpts
--- @field transform? canvas.Transform Maps the path's coordinates to mask pixels.
--- @field rule? canvas.FillRule Defaults to `'nonzero'`.

--- Add coverage `cov` to one run of the mask's pixels. A stable function
--- rather than a closure per fill, for the reason `raster.scan` gives.
--- @param mask canvas.Mask
--- @param y integer
--- @param x_first integer
--- @param x_last integer
--- @param cov number
local function add_run(mask, y, x_first, x_last, cov)
  local row = mask._data + y * mask.w
  for x = x_first, x_last do
    local old = row[x] / 255
    row[x] = math.floor((cov + old * (1 - cov)) * 255 + 0.5)
  end
end

--- Add a path's coverage to the mask. Overlapping shapes combine like
--- coverage does in `'over'` blending, so their union is what stays visible.
--- @param path canvas.Path
--- @param opts? canvas.MaskFillOpts
--- @return canvas.Mask self
function Mask:fill_path(path, opts)
  if not Path.is(path) then error('mask:fill_path: path must be a path', 2) end
  opts = options.check(opts, FILL_OPTIONS, 'mask:fill_path') --[[@as canvas.MaskFillOpts]]
  local t = opts.transform
  local polylines = (t and path:transformed(t) or path):flatten()
  raster.scan(polylines, self.w, self.h, opts.rule --[[@as canvas.FillRule]], add_run, self)
  return self
end

return M
