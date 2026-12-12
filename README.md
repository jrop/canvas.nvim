# canvas.nvim

canvas.nvim is a pure-LuaJIT image library: it draws antialiased shapes and
outline text into an RGBA buffer, and it encodes and decodes PNG without an image
library, an external process, or a temporary file. An example of this is a
plugin that draws a sparkline into a 200×40 image, calls `canvas.png.encode`,
and hands the bytes to [img.nvim](https://github.com/jrop/img.nvim) to place in
a window, in the same Lua call.

The repository is a library, not a plugin. It is meant to be vendored into
another Lua project, or placed on the Lua module path. It needs LuaJIT, because
it stores pixels in FFI byte arrays and uses the `bit` library; the LuaJIT that
Neovim embeds is enough. Nothing else is required: when the host has a system zlib, which macOS and
Linux distributions ship, PNG compression runs through it via the FFI, and
otherwise through the library's own Lua implementation. The specs run on Neovim
0.10.4, 0.11.7, 0.12.7, 0.13.0, and nightly.

This README follows the four Diátaxis modes. A tutorial teaches the library
from a blank image; how-to guides solve specific tasks; the reference lists
signatures, defaults, and conventions; the explanation discusses why the design
is the way it is.

| If you want to…                | Read                                         |
| ------------------------------ | -------------------------------------------- |
| Learn the library from scratch | [Tutorial](#tutorial-draw-and-save-an-image) |
| Solve a specific task          | [How-to guides](#how-to-guides)              |
| Look up a signature or default | [Reference](#reference)                      |
| Understand a design decision   | [Explanation](#explanation)                  |

## Tutorial: draw and save an image

_This section is learning-oriented: follow the steps from start to finish._

This tutorial builds a 200×120 PNG. It runs the script on Neovim's embedded
LuaJIT; the script uses no Neovim API, so any LuaJIT would run it too.

### 1. Create the script

From the repository root, create `hello.lua`. The script creates an opaque dark
image, fills an orange disc, and writes the encoded bytes to `hello.png`.

```lua
-- hello.lua
local canvas = require 'canvas'
local color = canvas.color

local img = canvas.image(200, 120, '#04040c')
img:fill_path(canvas.path():circle(100, 60, 40), '#ff8c28')

local f = assert(io.open('hello.png', 'wb'))
f:write(canvas.png.encode(img))
f:close()
```

A color is a hex string or a table such as `color.rgb(255, 140, 40)`. Every
channel, alpha included, runs 0..255, so `color.rgb(255, 0, 0, 128)` is
half-transparent red, and an alpha of 0.5 is almost invisible.

### 2. Run the script

Add this checkout to the runtimepath, so `require 'canvas'` finds
`lua/canvas/init.lua`.

```sh
nvim --clean --cmd "set runtimepath+=$PWD" -l hello.lua
```

Open `hello.png` in any image viewer. The disc sits in the middle of a dark
rectangle, and its edge is smooth, because every edge pixel is covered in
proportion to how much of it lies inside the circle.

### 3. Outline the disc and add a caption

Add these two lines before the file is written. Later calls draw over earlier
ones, so the outline and the caption land on top of the disc.

```lua
img:stroke_path(canvas.path():circle(100, 60, 40), color.WHITE, { width = 2 })
img:text('hello, canvas', 100, 106, '#e6f0ff', { align = 'center' })
```

`stroke_path` centers a 2-pixel line on the circle. `text` uses the built-in
8×8 font, and `align = 'center'` centers the line on `x = 100`.

### 4. Run it again

Run the same command. The new `hello.png` shows the outlined disc and the
caption below it. You have now used the three core operations: create an
image, draw into it, and encode it.

## How-to guides

_This section is problem-oriented: each guide states a task and the steps that
complete it._

Unless a guide creates its own image, its code assumes
`local canvas = require 'canvas'`, `local color = canvas.color`, and an existing
image named `img`.

### Install canvas

Vendor canvas into your plugin with
[nvim-bundle](https://github.com/jrop/nvim-bundle#install):

```sh
nvim-bundle install jrop/canvas.nvim@master canvas
```

This bundles `canvas` and its `color`, `font`, and `math` modules into one
file, `lua/<your-plugin>/vendor/canvas.lua`, and records the commit it used in
`nvim-bundle.json`. Your code loads it with
`local Canvas = require '<your-plugin>.vendor.canvas'`. canvas.nvim has no
release tag yet, so the command follows the `master` branch, and
`nvim-bundle update canvas` moves the vendored file to the branch's newest
commit.

Without nvim-bundle, installation means making `require 'canvas'` resolve from
a checkout, in one of the following two ways.

**Add the checkout to the Lua module path.** This works for any LuaJIT process.

```lua
package.path = '/path/to/canvas.nvim/lua/?.lua;/path/to/canvas.nvim/lua/?/init.lua;'
  .. package.path
```

**Add the checkout to Neovim's runtimepath.**

```vim
set runtimepath+=/path/to/canvas.nvim
```

### Draw shapes

Build a path, then fill it, stroke it, or both. Paths take any mix of lines and
curves, and the shape builders append closed subpaths.

```lua
local p = canvas.path():rounded_rect(10, 10, 120, 60, 8)
img:fill_path(p, color.hex '#2e3440')
img:stroke_path(p, color.hex '#88c0d0', { width = 1.5 })

local chart = canvas.path():move_to(10, 90)
for i, v in ipairs { 4, 9, 6, 12, 8 } do
  chart:line_to(10 + i * 25, 90 - v * 5)
end
img:stroke_path(chart, color.hex '#a3be8c', { width = 2, join = 'round', cap = 'round' })
```

A one-pixel line drawn along a whole-pixel coordinate covers half of two rows,
so it looks gray and two pixels tall. Put it on a half-pixel coordinate, such as
`y = 20.5`, to cover exactly one row.

Options are checked: an unknown option or value, such as `cap = 'rounded'` or
`line_width = 2`, raises an error that lists what is accepted.

### Paint with a gradient

Any place that takes a color also takes a gradient. A linear gradient runs
between two points and a radial one from a center outward, both given in the
shape's own coordinates, with color stops at offsets in 0..1.

```lua
local stops = { { 0, '#5e81ac' }, { 1, '#b48ead' } }
img:fill_path(canvas.path():rect(0, 0, img.w, 20), canvas.gradient.linear(0, 0, img.w, 0, stops))
img:fill_path(canvas.path():circle(40, 60, 20), canvas.gradient.radial(40, 60, 20, stops))
```

For anything a gradient cannot express, change the pixels directly with
`edit`. It hands a function the whole image at once, as a pointer to straight
RGBA bytes, rather than calling it once per pixel, because per-pixel calls
would dominate the drawing they describe.

```lua
-- Darken every other column.
img:edit(function(data, w, h, stride)
  for y = 0, h - 1 do
    for x = 0, w - 1, 2 do
      local p = data + y * stride + x * 4
      p[0], p[1], p[2] = p[0] / 2, p[1] / 2, p[2] / 2
    end
  end
end)
```

### Rotate, scale, or move anything

Every drawing call takes a `transform` option, which maps the shape, text, or
image from its own coordinates onto the image. Chained steps apply to points
in reverse order of writing, so this rotates each item about its own origin and
then moves it to the gauge's center.

```lua
local t = canvas.transform():translate(60, 60):rotate(math.rad(-30))
local needle = canvas.path():polygon { { 0, -2 }, { 40, 0 }, { 0, 2 } }
img:fill_path(needle, color.hex '#bf616a', { transform = t })
img:text('rpm', 0, 4, color.WHITE, { transform = t })
img:draw(icon, -8, -24, { w = 16, h = 16, transform = t })
```

Gradients are measured in the shape's own coordinates, so they turn with the
shape. A stroke is drawn first and then
transformed, so a non-uniform scale stretches the line width too.

The chained steps change the transform they are called on. Use `clone` to
build on a shared transform without changing it, and `multiply` to combine
two.

```lua
local gauge = canvas.transform():translate(60, 60)
local needle_t = gauge:clone():rotate(angle)
```

### Draw and measure text

Measure with the font and options you draw with, so the box and the glyphs
agree.

```lua
local font = canvas.font.default()
local opts = { font = font, size = 32 }
local w, h = font:measure('canvas.nvim', opts)
img:text('canvas.nvim', math.floor((img.w - w) / 2), img.h - h - 4, color.WHITE, opts)
```

For alignment around a point, pass `align` (`'left'`, `'center'`, `'right'`)
and `valign` (`'top'`, `'middle'`, `'bottom'`, `'baseline'`) instead of
measuring.

### Find a font

`canvas.font.default()` loads the font the user's `vim.g.canvas_font`,
`vim.g.font`, and `guifont` settings prefer, resolved through fontconfig
when present and otherwise by scanning the platform font directories.
`canvas.font.find(spec)` accepts a file path or a family name (including
a `guifont`-style entry such as `JetBrains Mono:h14:b`). Strings are
decoded as UTF-8, so a font with wide coverage draws accented letters and
symbols.

```lua
local font = canvas.font.find('JetBrains Mono')
img:text('Héllo ✓', 4, 4, color.WHITE, { font = font, size = 28 })
```

### Compose images

Draw one image onto another at a position, optionally scaled. Use a view to
work inside a region: a view shares the parent's pixels, and drawing into it is
clipped to its rectangle and offset to its corner.

```lua
local icon = canvas.png.decode(icon_bytes)
local cell = img:view(160, 8, 32, 32)
cell:fill(color.TRANSPARENT)
cell:draw(icon, 0, 0, { w = 32, h = 32 })
```

Scaling filters bilinearly by default; pass `filter = 'nearest'` for pixel art.
At a fractional position or under a rotation, the image's edge pixels are
partly covered, so they blend smoothly into what is beneath. Pass `opacity`, in
0..1, to draw an image partly transparent; every drawing call takes it.

### Clip to a shape

Build a mask the size of the image, fill shapes into it, and pass it as `clip`
to any drawing call. Drawing then lands only where the mask is covered, with
antialiased edges. A fresh mask covers nothing, and each shape filled into it
adds to what is covered.

```lua
local round = canvas.mask(img.w, img.h):fill_path(canvas.path():circle(24, 24, 20))
img:draw(avatar, 4, 4, { w = 40, h = 40, clip = round })
```

### Cache text that is redrawn every frame

Text is drawn by filling a path built from its glyphs, which costs about 0.05ms
for a short label and a few milliseconds for a screenful. When the same text is
redrawn every frame, draw it into an image once and draw that image instead.

```lua
local font = canvas.font.default()
local opts = { font = font, size = 32 }
local w, h = font:measure(label, opts)
local cached = canvas.image(w, h)
cached:text(label, 0, 0, color.WHITE, opts)
-- every frame:
img:draw(cached, x, y, { transform = t })
```

A cached image that is rotated or scaled is filtered, so it looks softer than
text drawn through the same transform.

### Render light over the terminal background

Start transparent, which is what `canvas.image(w, h)` does, and draw with
`mode = 'add'`. Added light accumulates where shapes overlap, while the
background shows through wherever nothing was drawn.

```lua
img:stroke_path(edge, color.rgb(110, 240, 150, 70), { width = 6, cap = 'round', mode = 'add' })
img:stroke_path(edge, color.rgb(110, 240, 150), { width = 1.4, cap = 'round', mode = 'add' })
```

### Draw sharp images in a terminal

A terminal stretches an image over the block of cells it is placed in, so the
image looks sharp only when its pixel size is exactly the block's. Ask
[img.nvim](https://github.com/jrop/img.nvim) for the size of one cell with
`Img.cell_size()`, and size the image as that many cells:

```lua
local Img = require 'img'
local cols, rows = 40, 10
local cw, ch = Img.cell_size()
local c = canvas.image(cols * cw, rows * ch)
c:fill_path(canvas.path():circle(c.w / 2, c.h / 2, c.h / 3), color.rgb(255, 140, 40))

local image = Img.buffer { bufnr = bufnr }
image:update { src = Img.rgba(c:bytes(), c.w, c.h), row = 0, col = 0, width = cols, height = rows }
```

An image of any other size is resampled to fit, which blurs its edges and its
text. The cell size changes when the font size does, so read it again before
each full redraw, e.g. on `VimResized`, rather than once at startup; the call
answers immediately. When the terminal does not report its pixels,
`Img.cell_size()` returns 8×16, the most common cell size.

### Draw in cell units

Scale every drawing call by the cell size, and coordinates become cells: `(2,
1)` is the top-left corner of column 2, row 1, so shapes line up with the text
Neovim draws around the image.

```lua
local cw, ch = Img.cell_size()
local panel = canvas.image(30 * cw, 6 * ch, '#1e1e2e')
local cells = { transform = canvas.transform():scale(cw, ch) }
-- A bar from column 2 to 22 on row 1, one cell tall.
panel:fill_path(canvas.path():rect(2, 1, 20, 1), '#89b4fa', cells)
```

Cells are taller than they are wide, so the cell transform stretches what it
draws: a circle becomes an ellipse, a round corner becomes elliptical, and a
stroke is thicker vertically than horizontally. Fills of rectangles and other
straight-edged shapes come out exact, so draw those in cells, and draw round
shapes and strokes in pixels, at `col * cw, row * ch`.

Text follows the same rule. Glyphs are true contours, so place text in
pixels at a `size` you choose, and it stays sharp at cell height: an em
size of `ch` makes one line of text exactly one cell tall.

```lua
local font = canvas.font.default()
panel:text('ready', 2 * cw, 3 * ch, '#cdd6f4', { font = font, size = ch })
```

### Run the animated example

`examples/canvas.lua` draws a glowing 3D wireframe of the Neovim mark and places
each frame in its window with img.nvim. It runs on Neovim 0.10 or newer, in a
terminal with Kitty graphics support, such as kitty, Ghostty, or WezTerm. Open
the file and run `:luafile %`. The examples live in `lua/canvas/examples`, which
`examples/` links to, so they load canvas with a plain `require`; canvas.nvim
only has to be on the runtimepath, e.g., after `:packadd canvas.nvim`. It sizes each frame from `Img.cell_size()`, so the
frame stays sharp, and it uses the copy of img.nvim vendored as a development
dependency in `lua/canvas/vendor/img.lua`, so it needs nothing else installed.

### Run the minimap example

`examples/minimap.lua` draws a minimap of the current window's buffer along the
window's right edge. It lays the buffer out with the found default font, colors
each run by its treesitter capture, and shades the lines in view with a
gradient. It runs under the same conditions and with the same vendored img.nvim
as the animated example.

### Run the startup screen example

`examples/startup.lua` turns the current window into a startup screen: "Neovim"
in the logo's blue and green, and up to six recent files as a grid of cards,
each a treesitter-colored thumbnail of the file's first lines above its name.
The grid takes as many cards to a row as the window's width allows. The keys
`1`-`6` open a card, `e` starts a new file, and `q` quits. To see it at every
start without arguments, add this to your config:

```lua
vim.api.nvim_create_autocmd('VimEnter', {
  callback = function()
    if vim.fn.argc() == 0 then require 'canvas.examples.startup' end
  end,
})
```

The labels and keys are buffer text, so on a terminal without Kitty graphics
the screen still lists the files. The pictures are cached as PNGs under
`stdpath('cache')/canvas-startup`, so a later start loads no font and draws
nothing until a file, the colorscheme, or the window's cell size changes.

### Run the smear cursor example

`examples/smear.lua` replaces the terminal's cursor with a drawn one that
smears between jumps. Run `:luafile examples/smear.lua`, and move around: a
jump stretches the cursor's box toward its new cell, because the corners that
lead the motion arrive before the trailing ones, and the smear sheds
particles as it moves. A jump of eight cells or more trails fire instead, i.e. embers
that glow white, cool through orange to red, and rise as they fade. A step to
a neighboring cell moves without a smear.

The cursor is a picture below the text, so the character under a block
cursor stays readable: once the block lands, that character takes the
editor's background color. Insert mode draws a bar, replace mode an
underline, and the cursor smears onto the command line and back. Call
`_G.__canvas_smear_stop()` to bring the terminal's cursor back. The example
needs Neovim 0.11 or newer, whose terminal UI hides its cursor for a highlight
with `blend=100`.

On macOS, WezTerm draws the smear with heavy flicker, and a floating window
opened afterward, such as a picker, can show only parts of its border until you
type in it. kitty and Ghostty draw it cleanly on macOS, and so does WezTerm on
Linux. The cause is likely WezTerm's handling of images that are replaced every
frame (see [wezterm#7953](https://github.com/wezterm/wezterm/issues/7953) and
[wezterm#2422](https://github.com/wezterm/wezterm/issues/2422)).

### Work on the library

All tasks go through `mise`.

```sh
mise run fmt          # format with stylua
mise run fmt:check    # check formatting
mise run lint         # type-check with emmylua_check
mise run test         # run the specs on Neovim 0.13.0
mise run test:all     # run them on 0.10.4, 0.11.7, 0.12.7, 0.13.0, and nightly
mise run test:coverage
mise run ci           # fmt:check, lint, test:all
```

`mise install` fetches the pinned tools, so every task above runs the same
locally and in CI.

The specs run on the vendored test.nvim runner, so nothing beyond `mise`
installs. To run one spec file, or narrow by case name, invoke the runner:

```sh
nvim --clean -l lua/canvas/vendor/test.lua spec/png_spec.lua
nvim --clean -l lua/canvas/vendor/test.lua --filter 'stroke_path'
```

To measure a change, compare it against a git ref. The benchmark times each
workload in several fresh Neovim processes, because LuaJIT can compile the same
code faster in one process than in the next, and it checks that the pixels did
not change. The profiler shows where one workload spends its time, and what the
JIT compiler did meanwhile.

```sh
scripts/benchmark.lua --list                # the workloads
scripts/benchmark.lua --ref HEAD            # working tree against HEAD
scripts/profile.lua mixed                   # profile one workload
```

## Reference

_This section is information-oriented: signatures, defaults, and conventions,
without instruction._

### Module exports

`require 'canvas'` returns a table with these fields.

| Export                            | Description                                         |
| --------------------------------- | --------------------------------------------------- |
| `canvas.image(w, h, paint?)`      | Create an image, transparent unless `paint` is set. |
| `canvas.image.from_bytes(w, h, s)` | Create an image from straight RGBA bytes, the layout `img:bytes()` returns. |
| `canvas.image.decode(bytes)`    | Decode an image from encoded bytes, sniffing the format. PNG today. |
| `canvas.path()`                   | Create an empty path.                               |
| `canvas.cells(img)`               | An image as half-block terminal cells: one row of runs `{ text, fg, bg }` per two pixel rows, each color a `0xRRGGBB` integer or `nil` where the pixel is transparent. |
| `canvas.transform(a?, b?, c?, d?, e?, f?)` | Create a transform from its six entries, or the identity. |
| `canvas.mask(w, h)`               | Create an empty clip mask.                          |
| `canvas.gradient`                 | `linear` and `radial` gradient constructors.        |
| `canvas.pattern(src, opts?)`      | An image as a paint, sampled in the shape's own coordinates. |
| `canvas.color`                    | Color constructors and constants.                   |
| `canvas.font`                     | Font finding/loading (`find`, `default`, `truetype`); fonts measure text. |
| `canvas.png`                      | `encode` and `decode`.                              |

### Files

| File                       | Contents                                                       |
| -------------------------- | -------------------------------------------------------------- |
| `lua/canvas/init.lua`      | The public module table.                                       |
| `lua/canvas/image.lua`     | The image API: argument checks, paints, views, and the drawing calls, each handed to the renderer as a command. |
| `lua/canvas/command.lua`   | Drawing commands, and the shared way to turn one into polylines. |
| `lua/canvas/render.lua` | The renderer: pixel storage, blending, and compositing in Lua. |
| `lua/canvas/raster.lua` | The scanline rasterizer: how much of each pixel a shape covers. |
| `lua/canvas/gradient.lua`  | Linear and radial gradients.                                   |
| `lua/canvas/mask.lua`      | Clip masks.                                                    |
| `lua/canvas/options.lua`   | Checking options and arguments against what each call accepts. |
| `lua/canvas/drawing.lua`   | The options every drawing call takes.                          |
| `lua/canvas/path.lua`      | Paths, curve flattening, and stroking.                         |
| `lua/canvas/transform.lua` | 2D affine transforms.                                          |
| `lua/canvas/font.lua`      | Fonts: TrueType loading and finding, UTF-8 decoding, and layout. |
| `lua/canvas/ttf.lua`       | OpenType parsing in Lua: cmap, metrics, GPOS/legacy kerning, and `glyf` outlines. |
| `lua/canvas/cff.lua`       | CFF outlines (`.otf`): the `CFF ` table and its Type 2 charstrings. |
| `lua/canvas/png.lua`       | PNG encoding and decoding.                                     |
| `lua/canvas/zlib.lua`      | DEFLATE and CRC32, via the system zlib or a pure-Lua fallback. |
| `lua/canvas/color.lua`     | Color constructors and constants.                              |
| `lua/canvas/cells.lua`     | An image as half-block terminal cells: rows of colored text runs. |
| `lua/canvas/quantize.lua`  | Snapping pixels to a fixed palette, with optional Bayer dithering. |
| `lua/canvas/examples/canvas.lua` | Animated Neovim demo that displays frames through img.nvim.    |
| `lua/canvas/examples/canvas_cells.lua` | The same demo drawn as half-block text, snapped to a fixed palette (`cube16` by default), with no graphics protocol. |
| `lua/canvas/examples/minimap.lua` | A code minimap drawn with the built-in font and placed in its window. |
| `lua/canvas/examples/startup.lua` | A startup screen of recent files as code thumbnails, with cached pictures. |
| `lua/canvas/examples/smear.lua` | A cursor that smears between jumps, and trails particles or fire. |
| `scripts/workloads.lua`    | Fixed frame sequences that the benchmark and profiler run.     |
| `scripts/benchmark.lua`    | Times workloads in fresh processes, and compares against a git ref. |
| `scripts/profile.lua`      | Profiles one workload with LuaJIT's profiler and trace events. |

### Image

| Call                                 | Returns      | Notes                                                                                     |
| ------------------------------------ | ------------ | ----------------------------------------------------------------------------------------- |
| `img.w`, `img.h`                     | integer      | Size in pixels. Read-only.                                                                |
| `img:edit(fn)`                       | `img`        | Calls `fn(data, w, h, stride)` with a `uint8_t` pointer to the top-left pixel's red byte; it may read and change the pixels in place. Four straight-alpha bytes per pixel, `stride` bytes per row. The pointer is valid only during `fn`. |
| `img:fill(paint)`                    | `img`        | Overwrites every pixel. A gradient is laid out in the image's pixel coordinates.          |
| `img:view(x, y, w, h)`               | `Image`      | Shares pixels. Clipped at `img`'s right and bottom edges; wholly beyond them gives an empty view. A corner left of or above `img` raises, since clipping there would shift the view's coordinates. |
| `img:clone()`                        | `Image`      | An independent copy of an image or view.                                                  |
| `img:quantize(preset, opts?)`        | `img`        | Snaps every pixel to a palette in place, leaving alpha: `'cube16'` (16 levels per channel, 4096 colors) or `'xterm256'` (xterm colors 16..255). `opts.dither` is `'bayer'` (default) or `'none'`. |
| `img:draw(src, x, y, opts?)`         | `img`        | Composites `src` over the rectangle at `x, y`, optionally transformed. See draw options.  |
| `img:fill_path(path, paint, opts?)`  | `img`        | Antialiased fill; every subpath counts as closed. See fill options.                       |
| `img:stroke_path(path, paint, opts?)`| `img`        | Fills `path:stroke(opts)`: a stroke centered on the path. See stroke options.             |
| `img:text(str, x, y, paint, opts?)`  | `img`        | Fills `font:path(str, x, y, opts)`. Without alignment, `x, y` is the first line's top-left. |
| `img:bytes()`                        | string       | Straight RGBA, row-major, no row padding. `canvas.image.from_bytes(w, h, s)` is its inverse; the length must be exactly `w * h * 4`. |

Every drawing call (`draw`, `fill_path`, `stroke_path`, `text`) takes these
options, plus its own below. An unknown option, a value of the wrong kind, or a
number out of range raises an error that names the call and lists what is
accepted.

| Drawing option | Default  | Notes                                                              |
| -------------- | -------- | ------------------------------------------------------------------ |
| `transform`    | none     | Maps the shape's own coordinates onto the image. Must be invertible. |
| `mode`         | `'over'` | Blend mode.                                                        |
| `opacity`      | `1`      | Scales coverage, in 0..1.                                          |
| `clip`         | none     | A mask from `canvas.mask` (the image's size), a path, or a rect `{ x, y, w, h }`, in target coordinates; drawing lands only where it is covered. |

| Draw option | Default         | Notes                                     |
| ----------- | --------------- | ----------------------------------------- |
| `w`, `h`    | the source size | Destination size, > 0; scales when it differs. |
| `filter`    | `'bilinear'`    | `'bilinear'`, `'nearest'`, or `'area'` (averages the covered source box when minifying). |

| Fill option | Default     | Notes                       |
| ----------- | ----------- | --------------------------- |
| `rule`      | `'nonzero'` | `'nonzero'` or `'evenodd'`. |

| Stroke option | Default   | Notes                                                                |
| ------------- | --------- | -------------------------------------------------------------------- |
| `width`       | `1`       | Line width, >= 0. `0` draws nothing.                                 |
| `cap`         | `'butt'`  | `'butt'`, `'round'`, or `'square'`, at the ends of open subpaths. A zero-length subpath draws a round or square dot. |
| `join`        | `'miter'` | `'miter'`, `'round'`, or `'bevel'`.                                  |
| `miter_limit` | `4`       | Longest miter, as a multiple of the width, before falling to bevel; >= 1. |
| `tolerance`   | 1/32      | How far curves and round joins may stray, in path units. `stroke_path` divides the default by its transform's largest stretch, so a scaled-up stroke stays smooth. |
| `dash`        | none      | Dash pattern: on/off lengths in path units, repeated; an odd-length list is doubled. An empty list strokes solid. |
| `dash_offset` | `0`       | Distance into the dash pattern at the path's start, in path units. |

`stroke_path` strokes in the path's own coordinates and then applies
`transform`, so the transform scales the width too.

### Paint and blend modes

A paint is one of:

- **A color:** a `{ r, g, b[, a] }` table or a hex string.
- **A gradient** from `canvas.gradient`, evaluated in the shape's own
  coordinates.
- **A pattern** from `canvas.pattern(src, opts?)`: an image sampled in the
  shape's own coordinates (one unit per source pixel), clamped at its
  edges. Its `filter` option is `'bilinear'` (default), `'nearest'`, or
  `'area'`.

An image drawn as a rectangle goes through `img:draw`, and per-pixel
effects are done with `img:edit`. Anything else, such as an array
`{ 255, 0, 0 }` or a function, raises an error naming these forms.

| Mode        | Effect                                                                                  |
| ----------- | --------------------------------------------------------------------------------------- |
| `'over'`    | Source-over: the source covers the destination in proportion to its alpha.             |
| `'add'`     | Adds light and coverage, saturating at full: overlapping glows brighten.               |
| `'replace'` | Takes the source, alpha included; antialiased edges still blend toward it by coverage. |

### Path

All builders return the path, so calls chain.

| Call                                  | Notes                                                                       |
| ------------------------------------- | --------------------------------------------------------------------------- |
| `p:move_to(x, y)`                     | Starts a subpath.                                                           |
| `p:line_to(x, y)`                     | After `close`, continues from the closed subpath's start; on an empty path, starts there. |
| `p:quad_to(cx, cy, x, y)`             | Quadratic Bézier.                                                           |
| `p:cubic_to(c1x, c1y, c2x, c2y, x, y)`| Cubic Bézier.                                                               |
| `p:arc(cx, cy, r, a0, a1)`            | Circular arc in radians: clockwise on screen when `a1 > a0`, counter-clockwise when `a1 < a0`. Sweeps beyond one turn are clamped to one. A sixth, direction-flag argument raises. |
| `p:close()`                           | Closes the subpath; matters for strokes, whose open ends get caps.          |
| `p:rect(x, y, w, h)`                  | Closed rectangle.                                                           |
| `p:rounded_rect(x, y, w, h, r)`       | Closed rectangle with circular corners; `r` is clamped to half the sides.   |
| `p:circle(cx, cy, r)`                 | Closed circle.                                                              |
| `p:ellipse(cx, cy, rx, ry, rotation?)`| Closed ellipse, its axes turned by `rotation` radians.                      |
| `p:polygon(points)`                   | Closed polygon through `{ x, y }` points.                                   |
| `p:transformed(t)`                    | A new path with every point mapped through `t`; `p` is unchanged.           |
| `p:flatten(tolerance?)`               | The subpaths as polylines; curves are within `tolerance` (1/32 px) of their true shape. |
| `p:stroke(opts?)`                     | A new path of closed pieces whose fill is the stroke. Fill it nonzero.      |

Builders check their arguments: a missing or non-finite coordinate, or a
negative radius, raises an error naming the builder.

### Transform

| Call                  | Returns     | Notes                                                       |
| --------------------- | ----------- | ----------------------------------------------------------- |
| `t:translate(x, y)`   | `t`         | Post-multiplies a translation.                              |
| `t:rotate(angle)`     | `t`         | Radians; positive turns clockwise on screen.                |
| `t:scale(sx, sy?)`    | `t`         | `sy` defaults to `sx`.                                      |
| `t:skew(ax, ay?)`     | `t`         | Radians; a point moves `tan(ax) * y` across and `tan(ay) * x` down. |
| `t:multiply(other)`   | `t`         | Post-multiplies `other`, so it applies to points first.     |
| `t:clone()`           | `Transform` | An independent copy.                                        |
| `t:inverse()`         | `Transform` | A new transform that undoes `t`. Raises if `t` collapses the plane. |
| `t:apply(x, y)`       | `x, y`      | Maps a point.                                               |

Chained steps post-multiply and change `t`, so they apply to points in reverse
order of writing: `translate(…):rotate(…)` rotates first. `clone` and
`inverse` return new transforms. A transform's entries are `a, b, c, d, e, f`,
mapping `(x, y)` to `(a x + c y + e, b x + d y + f)`, as in the HTML canvas.

### Text

| Option        | Default               | Notes                                                    |
| ------------- | --------------------- | -------------------------------------------------------- |
| `font`        | required              | A font from `canvas.font.find`, `canvas.font.default`, or `canvas.font.truetype`. `img:text` raises without it. |
| `scale`       | `1`                   | Multiple of the font's default em size. |
| `size`        | none                  | Em size in pixels. Giving both `size` and `scale` raises. |
| `spacing`     | `0`                   | Extra pixels between glyphs on a line.                   |
| `line_height` | the scaled font height| Pixels from one line's top to the next.                  |
| `align`       | `'left'`              | Each line's position relative to `x`.                    |
| `valign`      | `'top'`               | The block's position relative to `y`: `'top'`, `'middle'`, `'bottom'`, or `'baseline'` of the first line. |

`img:text` also takes the drawing options.

A code point without a glyph draws the font's U+FFFD glyph, or its `?` when it
has none, and is skipped when it has neither. A byte that does not start valid
UTF-8 counts as one U+FFFD.

### Font

`canvas.font.truetype(bytes, opts?)` loads a TrueType font from its bytes,
parsed in Lua. `canvas.font.find(spec?, opts?)` loads one by file path or
family name, and `canvas.font.default(opts?)` is `find(nil)`: it follows
`vim.g.canvas_font`, `vim.g.font`, and `guifont` in that order, then the
generic families, then any font installed on the system. Glyphs are
unhinted contours at any size, kerning comes from the font's GPOS `kern`
feature when it has one and from its legacy `kern` table otherwise, and
there is no shaping. Outlines come from TrueType `glyf` or CFF tables, so
`.otf` fonts such as STIX Two Math load too; CFF2 (variable) fonts do not.

| Member                       | Notes                                                                       |
| ---------------------------- | --------------------------------------------------------------------------- |
| `font:measure(str, opts?)`   | The `w, h` that `img:text` draws `str` in. Takes the same options as `img:text`, so one table serves both; only the layout ones change the result. |
| `font:layout(str, opts?)`    | Where each glyph sits: `placed` runs (`code`, `glyph` actually drawn, `advance`, `x`, `y`, `line`), per-line `widths`, block `w`/`h`, `scale`, `line_height`, `ascent`. Positions are relative to the block's top-left corner and match what `img:text` draws. |
| `font:wrap(str, width, opts?)` | Lines of at most `width` pixels: greedy by word, explicit newlines kept, overlong words hard-broken between glyphs. Returns a list of strings. |
| `font:metrics(opts?)`        | Scaled `height`, `ascent`, `descent`, `line_height`, and `scale` at `opts`' scale or size. |
| `font:has(cp)`               | Whether the font has a glyph for code point `cp` itself, without the replacement fallback. |
| `font:advance(cp, opts?)`    | The pen movement after the glyph `layout` would draw for `cp`, scaled; `nil` when the font has no glyph to draw. |
| `canvas.font.truetype(bytes, opts?)` | Load a TrueType or CFF-flavored OpenType font from its bytes, parsed in Lua: glyphs become vector contours at any size, drawn through the same fill pipeline. `opts.size` is the default em size in pixels; `opts.index` selects a face within a TrueType collection (`.ttc`). |
| `canvas.font.find(spec?, opts?)` | Find and load a font by file path or family name (a `guifont`-style entry works too); with no spec, follow `vim.g.canvas_font`, `vim.g.font`, and `guifont`, then the generic families, then any installed font. Raises naming the spec when nothing matches. |
| `canvas.font.default(opts?)` | The found default font: `find(nil)`. |
| `font:path(str, x, y, opts?)`| The glyphs as a path: their flattened contours. Also takes `align`, `valign`. |
| `font.height`                | Line height in font units: ascent plus descent.                                |
| `font.ascent`                | Font units from the top of the line to the baseline. |

### Gradient

| Call                                         | Notes                                              |
| -------------------------------------------- | -------------------------------------------------- |
| `canvas.gradient.linear(x0, y0, x1, y1, stops)` | Colors in bands across the line between the points. |
| `canvas.gradient.radial(cx, cy, r, stops)`   | Colors in rings from the center out to `r`.        |

`stops` is a list of `{ offset, color }`, offsets in 0..1 and in order; colors
are tables or hex strings. Beyond the ends, the end colors hold. Neighboring
stops mix by coverage, as `color.mix` does, so a fade to a transparent stop
keeps its color. A gradient is precomputed into 256 steps.

### Pattern

| Call                             | Notes                                                                 |
| -------------------------------- | --------------------------------------------------------------------- |
| `canvas.pattern(src, opts?)`     | `src` as a paint, sampled in the shape's own coordinates: one unit per source pixel, clamped at the edges. `filter` is `'bilinear'` (default), `'nearest'`, or `'area'`. |

A pattern fills, strokes, and texts exactly where a color or gradient would,
including through a `transform` (the image turns with the shape). Drawing a
whole image into a rectangle still goes through `img:draw`.

### Mask

| Call                          | Returns | Notes                                                       |
| ----------------------------- | ------- | ----------------------------------------------------------- |
| `canvas.mask(w, h)`           | `Mask`  | Covers nothing.                                             |
| `m:fill_path(path, opts?)`    | `m`     | Adds the path's antialiased coverage. Takes `transform` and `rule`. |

Pass a mask as `clip` to any drawing call on an image of the same size — or
pass a path or a rect `{ x, y, w, h }` in target coordinates, which is
resolved to a mask when the call is made.

### PNG

| Call                 | Returns  | Notes                                                                       |
| -------------------- | -------- | --------------------------------------------------------------------------- |
| `png.encode(img)`    | string   | Lossless. Palette (with `tRNS`) for ≤256 colors, else RGB or RGBA.          |
| `png.decode(bytes)`  | `Image`  | Every color type and bit depth; 16-bit keeps the high byte. Not interlaced. |

Decoding raises on a bad signature, a chunk checksum mismatch, a corrupt zlib
stream, or an interlaced image. `canvas.image.decode(bytes)` sniffs the
format instead: only PNG is supported, and other formats raise by name.

### Color

| Call                     | Notes                                                    |
| ------------------------ | -------------------------------------------------------- |
| `color.rgb(r, g, b, a?)` | Channels 0..255; `a` defaults to 255.                    |
| `color.hex(s)`           | `#rgb`, `#rrggbb`, or `#rrggbbaa`; the `#` is optional.   |
| `color.int(n, a?)`       | A `0xRRGGBB` integer, as `nvim_get_hl` returns.           |
| `color.ansi(n, side)`    | The truecolor ANSI escape setting a `0xRRGGBB` integer as `'fg'` or `'bg'`; `nil` gives the terminal's default color. |
| `color.xterm(n)`         | The index, 16..255, of the xterm color nearest a `0xRRGGBB` integer; exact after `img:quantize 'xterm256'`. |
| `color.hsv(h, s, v, a?)` | `h`, `s`, `v` in 0..1; `h` wraps.                         |
| `color.mix(c1, c2, t)`   | Weighted by each color's alpha, so fading toward `TRANSPARENT` keeps the color. `t` is clamped to 0..1. |
| `color.unpack(c)`        | The channels `r, g, b, a` of any color form, each clamped to 0..255. |
| `color.try_unpack(c)`    | The same, or `nil` when `c` is not a color, for checking input yourself. |
| `color.BLACK`, `color.WHITE`, `color.TRANSPARENT` | Constants.                     |

A color is a plain `{ r, g, b, a }` table, every channel in 0..255, alpha
included. Channels may be fractional; they are rounded when they land in an
image, and out-of-range ones saturate. Wherever a color is accepted, a hex
string is too: in paints, gradient stops, and `color.mix`.

### Conventions

- **Coordinates.** The origin is the top-left corner. `x` grows right and `y`
  grows down. Pixel `(x, y)` covers the unit square from `(x, y)` to
  `(x + 1, y + 1)`, so its center is `(x + 0.5, y + 0.5)`.
- **Alpha.** Stored straight, not premultiplied: `bytes` returns exactly what
  `from_bytes` or `edit` wrote. Alpha 0 is transparent and 255 is opaque.
- **Chaining.** Methods that change their receiver return it (`translate`,
  `line_to`, `fill_path`). Methods that return something new are named for the
  result (`clone`, `inverse`, `transformed`, `stroke`).
- **Errors.** Misuse raises an error that starts with the call's name, such as
  `image:fill_path:` or `path:arc:`, and points at the line that made the call.

## Explanation

_This section is understanding-oriented: the reasoning behind the design,
without recipes._

### Why pixels live in FFI byte arrays

The pixel store decides both memory and encoding cost. An example is a
1280×720 image: as a Lua table of channel numbers it takes 32 MB, because each
channel is an 8-byte double, while as a `uint8_t` array it takes 3.7 MB.
Encoding is where the difference compounds. A table forces the encoder to
convert every channel into a string; bytes go to the filters and DEFLATE as
they are, which measured about 100 times faster for preparing PNG rows.
Per-pixel drawing costs the same either way with the JIT on, which is
Neovim's default.

Pixels are stored with straight alpha rather than premultiplied. Compositing is
simpler on premultiplied values, so the blend modes convert to premultiplied
form, combine, and convert back. Storing straight values is what keeps `edit`
exact and lets `bytes` and the encoder copy rows without converting them.

### Why drawing goes through commands

The image module checks every argument and describes each call as a
command, e.g. "this text, at this place, in this paint", and stops there.
The renderer turns each command into closed polylines and scans them, one
at a time; its output is exact. That shape is also why canvas offers no
per-pixel callbacks and no `get` or `set`: one call per pixel would
dominate the drawing, so pixels go in and out in bulk, through `edit`,
`bytes`, and `from_bytes`.

### How antialiasing works

The rasterizer computes how much of each pixel lies inside the shape, rather
than testing pixel centers. Every edge deposits, in the cells of the rows it
crosses, the signed area it sweeps toward the right, and a running sum along
each row turns those deposits into coverage. An example of what that buys is a
rectangle edge at `x = 0.5`, which leaves exactly half coverage in its column,
and a circle whose alphas add up to its area. Fill rules come from the same
sums: nonzero caps the winding at full coverage, and even-odd folds it.

A fill only scans, in each row, the cells its edges touched, and it hands
coverage back as runs of pixels that share one value. Coverage only changes in
a cell an edge passed through, so a shape's interior arrives as one run per
row, and a thin diagonal stroke costs its own pixels rather than its bounding
box, which is otherwise mostly empty. The rasterizer never sees a color: the
image turns each run into paint and blends it.

### How strokes stay even

A stroke is a path of small closed pieces: a rectangle per segment, a wedge on
the outer side of each join, and a cap at each open end. `path:stroke` returns
that path, and `stroke_path` fills it, so a stroked outline can also be
transformed, filled with a gradient, or stroked again. All pieces wind the same
way and are filled with the nonzero rule, so overlaps saturate instead of
stacking, and a translucent stroke stays evenly translucent; an even-odd fill
would cut holes where they overlap. Wedges
are built on the outer edges of the rectangles they meet, so a shared edge is
walked once in each direction and cancels, and no seam shows. At the gentle
vertices of a flattened curve, neighboring segments share one mitered edge
instead, which keeps a stroked circle exactly as wide as asked.

### Why encoding is lossless

An encoder that changes pixels on its own surprises every caller who drew an
exact color. So `png.encode` always reproduces the image, and it picks the
smallest exact format: an image with few colors, which is most UI graphics,
becomes a small indexed palette, and other images become RGB or RGBA with row
filters. Row filtering predicts smooth content well, so a smooth gradient
encodes to about a kilobyte at 180×104; grainy, many-colored content is what
stays large.

### Why the decoder exists

Decoding lets a caller composite icons and other PNG assets. It also gives the
tests an independent check: the decoder is verified against images compressed
by the system zlib at test time, including dynamic-Huffman blocks that canvas's
own encoder never writes, and the encoder is then verified by decoding what it
wrote.

### Why options are checked

A drawing call that ignored an option it did not recognize would draw
something plausible and wrong: `mode = 'multiply'` would quietly blend as
another mode, and `line_width = 6` would quietly draw a 1-pixel line. So every
call checks its options and its arguments once, at its entry, and raises with
the accepted names, kinds, or ranges, which turns a guess carried over from
another library into an immediate, specific error at the caller's line. The
checks cost a fraction of a microsecond per call, and the code behind each
call trusts what was checked, so nothing is checked twice.

### Current limits

- Text shaping is out of scope: no ligatures, combining-mark reordering, or
  bidirectional reordering. Kerning (GPOS PairPos and the legacy `kern`
  table) is applied in layout; see `font:layout` and `font:wrap`.
- There is no `arc_to` or per-corner radius.
- Variable fonts with CFF2 outlines raise by name, and so do CFF glyphs
  built from `seac` accents.
- Pattern paints clamp at the image's edges; there is no repeat or mirror
  tiling yet.
- Only PNG decoding is supported; JPEG/WebP/GIF/BMP raise by name from
  `image.decode`. (Fonts are parsed in Lua and need nothing.)
- Text costs more than copying glyph pixels would, because it is filled as a
  path: about 0.05ms for a label and 1–3ms for a 600-character paragraph.
- Decoding rejects interlaced PNGs and drops the low byte of 16-bit channels.
- Without a system zlib (on Windows, for example), PNG runs on the pure-Lua
  fallback: decoding is about 25x slower, and the encoder writes
  fixed-Huffman DEFLATE only, which is valid but about 20% larger.
