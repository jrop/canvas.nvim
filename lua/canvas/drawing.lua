--- The options every drawing call takes: `draw`, `fill_path`, `stroke_path`,
--- and `text` on an image, and `measure` on a font, which accepts what `text`
--- does so one options table can serve both.
---
--- They live in their own module because the image and the font both need
--- them, and the font cannot require the image, which requires the font.

local mask = require 'canvas.mask'
local options = require 'canvas.options'
local transform = require 'canvas.transform'

--- @alias canvas.BlendMode 'over'|'add'|'replace'

--- @class canvas.DrawingOpts
--- @field transform? canvas.Transform Maps the shape's own coordinates to image pixels.
--- @field mode? canvas.BlendMode Defaults to `'over'`.
--- @field opacity? number Scales coverage, in 0..1. Defaults to 1.
--- @field clip? canvas.Mask Limits drawing to the mask's coverage; must match the image's size.

--- @type canvas.OptionSpec
return {
  transform = transform.OPTION,
  mode = options.enum({ 'over', 'add', 'replace' }, 'over'),
  opacity = options.number { min = 0, max = 1, default = 1 },
  clip = options.instance(mask.is, 'a mask from canvas.mask'),
}
