--- A tiny BDF font with a 4-pixel line: ascent 3, descent 1. Its glyphs have
--- offsets and a descender, which the built-in font's glyphs lack, so specs
--- that place glyphs use it to check those cases too.
---   'A' (65) is a 2x3 block sitting on the baseline, advance 3.
---   'g' (103) is 1x2 with its lower pixel below the baseline, advance 2.
---   U+00E9 is a single dot one pixel above the baseline, advance 2.
---   '?' (63) is a 1x1 dot at the top left, advance 2, used as the fallback.

local canvas = require 'canvas'

return canvas.font.bdf [[
STARTFONT 2.1
FONT -test-tiny
SIZE 4 75 75
FONTBOUNDINGBOX 2 4 0 -1
STARTPROPERTIES 2
FONT_ASCENT 3
FONT_DESCENT 1
ENDPROPERTIES
CHARS 4
STARTCHAR A
ENCODING 65
DWIDTH 3 0
BBX 2 3 0 0
BITMAP
C0
C0
C0
ENDCHAR
STARTCHAR g
ENCODING 103
DWIDTH 2 0
BBX 1 2 0 -1
BITMAP
80
80
ENDCHAR
STARTCHAR eacute
ENCODING 233
DWIDTH 2 0
BBX 1 1 0 1
BITMAP
80
ENDCHAR
STARTCHAR question
ENCODING 63
DWIDTH 2 0
BBX 1 1 0 2
BITMAP
80
ENDCHAR
ENDFONT
]]
