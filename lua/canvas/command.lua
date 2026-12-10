local Path = require 'canvas.path'

local M = {}

--- What every command shares. The kinds:
---
--- - `fill`: fill `path` by `rule`.
--- - `stroke`: fill `path`'s stroke outline. The outline is made in the path's
---   own coordinates and then transformed, so a scale stretches the width too.
--- - `text`: fill `font`'s glyphs for `str` at `x, y`, laid out by `layout`.
--- - `image`: fill the rectangle `x, y, w, h` with its paint's source
---   stretched over it.
--- - `paint`: overwrite every pixel of the target with `paint`.
--- - `mask`: add `path`'s coverage to a mask, by `rule`.
---
--- The type checker does not narrow a command by its `kind`, so code that
--- branches on it casts once per branch.
--- @class canvas.Command
--- @field kind 'fill'|'stroke'|'text'|'image'|'paint'|'mask'
--- @field target canvas.Target The image, view, or mask drawn into.
--- @field transform? canvas.Transform Maps the command's own coordinates onto the target.

--- What the commands that paint an image's pixels share: `fill`, `stroke`,
--- `text`, and `image`.
--- @class canvas.DrawCommand: canvas.Command
--- @field paint canvas.Painter
--- @field mode canvas.BlendMode
--- @field opacity number
--- @field clip? canvas.Mask

--- @class canvas.FillCommand: canvas.DrawCommand
--- @field path canvas.Path In its own coordinates.
--- @field rule canvas.FillRule

--- @class canvas.StrokeCommand: canvas.DrawCommand
--- @field path canvas.Path In its own coordinates.
--- @field stroke canvas.StrokeOpts Width, caps, joins, and tolerance.

--- @class canvas.TextCommand: canvas.DrawCommand
--- @field font canvas.Font
--- @field str string UTF-8.
--- @field x number Where the text is anchored.
--- @field y number
--- @field layout canvas.TextPathOpts Scale, spacing, alignment.

--- @class canvas.ImageCommand: canvas.DrawCommand
--- @field paint canvas.ImagePaint
--- @field x number The placed rectangle.
--- @field y number
--- @field w number
--- @field h number

--- @class canvas.PaintCommand: canvas.Command
--- @field paint canvas.Painter

--- @class canvas.MaskCommand: canvas.Command
--- @field path canvas.Path In its own coordinates.
--- @field rule canvas.FillRule

--- The command as closed polylines in the target's coordinates, and the fill
--- rule they take, for `fill`, `stroke`, `text`, `image`, and `mask` commands.
--- @param cmd canvas.Command
--- @return canvas.Polyline[]
--- @return canvas.FillRule
function M.outline(cmd)
  local t, kind = cmd.transform, cmd.kind
  if kind == 'fill' or kind == 'mask' then
    local fill = cmd --[[@as canvas.FillCommand]]
    -- Flattening after transforming keeps curves within tolerance at any scale.
    return (t and fill.path:transformed(t) or fill.path):flatten(), fill.rule
  end

  -- The other kinds are straight lines from the start, so a transform only
  -- moves their points.
  local lines --- @type canvas.Polyline[]
  if kind == 'stroke' then
    local stroke = cmd --[[@as canvas.StrokeCommand]]
    lines = Path.stroke_polylines(stroke.path, stroke.stroke)
  elseif kind == 'text' then
    local text = cmd --[[@as canvas.TextCommand]]
    lines = require('canvas.font').outlines(text.font, text.str, text.x, text.y, text.layout)
  else
    local r = cmd --[[@as canvas.ImageCommand]]
    local x, y, w, h = r.x, r.y, r.w, r.h
    lines = { { closed = true, x, y, x + w, y, x + w, y + h, x, y + h } }
  end
  if t then
    for _, line in ipairs(lines) do
      for i = 1, #line, 2 do
        line[i], line[i + 1] = t:apply(line[i], line[i + 1])
      end
    end
  end
  return lines, 'nonzero'
end

return M
