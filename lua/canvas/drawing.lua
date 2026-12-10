--- The options every drawing call takes: `draw`, `fill_path`, `stroke_path`,
--- and `text` on an image, and `measure` on a font, which accepts what `text`
--- does so one options table can serve both.
---
--- They live in their own module because the image and the font both need
--- them, and the font cannot require the image, which requires the font.

local Path = require 'canvas.path'
local mask = require 'canvas.mask'
local options = require 'canvas.options'
local transform = require 'canvas.transform'

--- @alias canvas.BlendMode 'over'|'add'|'replace'

--- A rectangle in target pixels, for `clip`.
--- @class canvas.Rect
--- @field x number
--- @field y number
--- @field w number
--- @field h number

--- What `clip` accepts: a mask, a path (in target coordinates), or a rect.
--- The image module resolves paths and rects to masks before drawing.
--- @param v any
--- @return boolean
local function is_clip(v)
  if mask.is(v) or Path.is(v) then return true end
  if type(v) ~= 'table' then return false end
  for _, k in ipairs { 'x', 'y', 'w', 'h' } do
    local n = v[k]
    if type(n) ~= 'number' or n ~= n or math.abs(n) == math.huge then return false end
  end
  return v.w >= 0 and v.h >= 0
end

--- @class canvas.DrawingOpts
--- @field transform? canvas.Transform Maps the shape's own coordinates to image pixels.
--- @field mode? canvas.BlendMode Defaults to `'over'`.
--- @field opacity? number Scales coverage, in 0..1. Defaults to 1.
--- @field clip? canvas.Mask|canvas.Path|canvas.Rect Limits drawing to the mask's coverage, the path's fill, or the rect. A mask must match the image's size.

--- @type canvas.OptionSpec
return {
  transform = transform.OPTION,
  mode = options.enum({ 'over', 'add', 'replace' }, 'over'),
  opacity = options.number { min = 0, max = 1, default = 1 },
  clip = options.instance(is_clip, 'a mask from canvas.mask, a path, or a rect { x, y, w, h }'),
}
