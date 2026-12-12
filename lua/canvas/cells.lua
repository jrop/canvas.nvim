--- An image as terminal cells: each cell shows two stacked pixels as a half
--- block, the upper pixel in the text color and the lower in the background.
--- An example of this is a 3x4 image, which becomes 2 rows of 3 cells.
---
--- Each row is a list of runs, i.e. neighboring cells sharing one `fg` and
--- `bg` as `0xRRGGBB`, so a run maps to one highlight. A pixel with alpha 0
--- leaves its color unset, so the terminal's background shows through it,
--- and so does the missing pixel under an odd last row. Any other alpha is
--- dropped, so draw onto an opaque backdrop first to blend partial alpha.

local Image = require 'canvas.image'

--- @class canvas.CellRun
--- @field text string
--- @field fg? integer
--- @field bg? integer

--- @param p canvas.Ptr
--- @return integer?
local function rgb(p)
  if p[3] == 0 then return nil end
  return p[0] * 0x10000 + p[1] * 0x100 + p[2]
end

--- @param img canvas.Image
--- @return canvas.CellRun[][]
return function(img)
  if not Image.is(img) then error('canvas.cells: expected an image', 2) end
  local rows = {}
  img:edit(function(data, w, h, stride)
    for y = 0, h - 1, 2 do
      local row = {}
      local run
      for x = 0, w - 1 do
        local top = data + y * stride + x * 4
        local text, fg, bg = '▀', rgb(top), y + 1 < h and rgb(top + stride) or nil
        if not fg then
          text, fg, bg = bg and '▄' or ' ', bg, nil
        end
        if run and run.fg == fg and run.bg == bg then
          run.text = run.text .. text
        else
          run = { text = text, fg = fg, bg = bg }
          row[#row + 1] = run
        end
      end
      rows[#rows + 1] = row
    end
  end)
  return rows
end
