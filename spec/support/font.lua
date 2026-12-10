--- The fixture font for specs: a generated TrueType font
--- (`spec/support/testfont.ttf`, 1000 units/em, ascent 800, descent -200)
--- whose glyphs are simple boxes with known advances -- 'A' is a
--- 500x700 box at advance 700, 'g' descends to -200, '?' and 'é' are
--- 300-wide boxes at advance 400, other printable glyphs are 400x500
--- boxes at advance 600, and U+FFFD is a 500x700 box at advance 700.
--- At size 10 every box edge lands on a whole pixel.

local canvas = require 'canvas'

local f = assert(io.open('spec/support/testfont.ttf', 'rb'))
local bytes = f:read '*a'
f:close()

return canvas.font.truetype(bytes, { size = 10 })
