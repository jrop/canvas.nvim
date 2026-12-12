--- Snapping pixels to a fixed palette, i.e. each channel to the nearest of a
--- list of levels. An example of this is 'cube16', whose levels are the 16
--- multiples of 17, so a red of 8 becomes 0 and a red of 9 becomes 17.

local Color = require 'canvas.color'
local options = require 'canvas.options'

local M = {}

local CUBE16 = {}
for i = 0, 15 do
  CUBE16[i + 1] = i * 17
end

--- A palette as the levels each channel snaps to, plus, for xterm256, the
--- gray ramp a pixel snaps to instead when an xterm gray is nearer than any
--- cube color.
--- @class canvas.QuantizePalette
--- @field cube canvas.Levels
--- @field grays? canvas.Levels

--- @alias canvas.QuantizePreset 'cube16'|'xterm256'

--- @type table<canvas.QuantizePreset, canvas.QuantizePalette>
M.PRESETS = {
  cube16 = { cube = Color._levels(CUBE16) },
  xterm256 = { cube = Color._XTERM_CUBE, grays = Color._XTERM_GRAYS },
}

--- What `image:quantize` accepts.
--- @type canvas.OptionSpec
M.OPTIONS = {
  dither = options.enum({ 'bayer', 'none' }, 'bayer'),
}

--- @class canvas.QuantizeOpts
--- @field dither? 'bayer'|'none' `'bayer'` mixes the two levels around a color in a fixed 8x8 pattern, in proportion to how near each is, so a smooth gradient does not band and an animation does not shimmer. Defaults to `'bayer'`.

--- The 8x8 Bayer matrix, row by row: each pixel of an 8x8 tile gets its own
--- threshold, in an order that keeps similar thresholds apart, so a color
--- 30% of the way from one level to the next lights 30% of the tile's pixels
--- in an even scatter rather than a clump. `BAYER[y * 8 + x]` is in 0..1.
-- stylua: ignore
local BAYER_ORDER = {
  0, 32, 8, 40, 2, 34, 10, 42,
  48, 16, 56, 24, 50, 18, 58, 26,
  12, 44, 4, 36, 14, 46, 6, 38,
  60, 28, 52, 20, 62, 30, 54, 22,
  3, 35, 11, 43, 1, 33, 9, 41,
  51, 19, 59, 27, 49, 17, 57, 25,
  15, 47, 7, 39, 13, 45, 5, 37,
  63, 31, 55, 23, 61, 29, 53, 21,
}
--- @type number[]
local BAYER = {}
for i, m in ipairs(BAYER_ORDER) do
  BAYER[i - 1] = (m + 0.5) / 64
end

--- @param data canvas.Ptr
--- @param w integer
--- @param h integer
--- @param stride integer
--- @param palette canvas.QuantizePalette
--- @param dither boolean
function M.run(data, w, h, stride, palette, dither)
  local snap = Color._snap
  local cube, grays = palette.cube, palette.grays
  local levels = cube.values
  for y = 0, h - 1 do
    for x = 0, w - 1 do
      local p = data + y * stride + x * 4
      local r, g, b = p[0], p[1], p[2]
      local t = dither and BAYER[y % 8 * 8 + x % 8] or 0.5
      if grays and Color._xterm_rgb(r, g, b) >= 232 then
        local v = grays.values[snap(grays, math.floor((r + g + b) / 3 + 0.5), t)]
        p[0], p[1], p[2] = v, v, v
      else
        p[0], p[1], p[2] =
          levels[snap(cube, r, t)], levels[snap(cube, g, t)], levels[snap(cube, b, t)]
      end
    end
  end
end

return M
