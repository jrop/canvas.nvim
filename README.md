# canvas.nvim

canvas.nvim is a pure-Lua RGBA pixel buffer that encodes itself as a PNG. An
example of this is a drawing function that fills a 200×120 buffer with a disc
and a caption, calls `png()`, and receives a complete PNG byte string; no
ImageMagick process, image library, or temporary file is involved. Because the
encoder is written in Lua, the same code runs on the LuaJIT that Neovim embeds,
and the library modules never call the Neovim API.

The repository is a library, not a plugin. It is meant to be vendored into
another Lua project with [nvim-bundle](#install-canvas), or placed on the Lua
module path. The only runtime
dependency is LuaJIT's `bit` library, which supplies the 32-bit operations used
by CRC32 and the DEFLATE stream.

This README follows the four Diátaxis modes. A tutorial teaches the library from
a blank buffer; how-to guides solve specific tasks; the reference lists
signatures, defaults, and conventions; the explanation discusses why the design
is the way it is. Each section keeps to one mode, so instructions do not hide
among reference entries and rationale does not interrupt a recipe.

| If you want to…                | Read                                         |
| ------------------------------ | -------------------------------------------- |
| Learn the library from scratch | [Tutorial](#tutorial-paint-and-save-a-frame) |
| Solve a specific task          | [How-to guides](#how-to-guides)              |
| Look up a signature or default | [Reference](#reference)                      |
| Understand a design decision   | [Explanation](#explanation)                  |

## Tutorial: paint and save a frame

_This section is learning-oriented: follow the steps from start to finish._

This tutorial builds a 200×120 PNG from a blank buffer. It runs the script on
Neovim's embedded LuaJIT, which supplies the `bit` library; the script itself
uses no Neovim API, so any LuaJIT installation with `bit` would run it too.

### 1. Create the script

From the repository root, create a file named `hello.lua` with the content
below. The script creates an opaque dark buffer, draws one orange disc, and
saves the encoded bytes to `hello.png`.

```lua
-- hello.lua
local Canvas = require 'canvas'
local Color = Canvas.Color

local c = Canvas.new(200, 120, Color.rgb(4, 4, 12))
c:disc(100, 60, 40, Color.rgb(255, 140, 40))

local path = c:save('hello.png')
print(('wrote %s (%d x %d)'):format(path, c.w, c.h))
```

### 2. Run the script

Run Neovim with a clean user configuration and add this checkout to the
runtimepath. Neovim's Lua loader searches the runtimepath for `lua/canvas.lua`,
so `require 'canvas'` resolves without installing anything.

```sh
nvim --clean --cmd "set runtimepath+=$PWD" -l hello.lua
```

The command prints `wrote hello.png (200 x 120)` and leaves `hello.png` in the
repository root. Open the file in any image viewer; the disc sits in the middle
of a dark rectangle.

`save` is the file-writing convenience. `c:png()` returns the same bytes as a
string, which is what you hand to an image backend instead of writing a file.

### 3. Add a caption

Text is drawn after the disc so it appears on top. Replace the `c:disc(...)`
line with the two drawing calls below; the rest of the script stays the same.

```lua
c:disc(100, 60, 40, Color.rgb(255, 140, 40))
c:text(24, 96, 'hello, canvas', Color.rgb(230, 240, 255))
```

`text` places the top-left corner of the first glyph at `(24, 96)`. The default
font is 8×8, so the thirteen-character caption is 104 pixels wide and fits
inside the 200-pixel buffer.

### 4. Run it again

Run the same command a second time.

```sh
nvim --clean --cmd "set runtimepath+=$PWD" -l hello.lua
```

The new `hello.png` shows the caption below the disc. You have now used the
three core operations: create a buffer, draw into it, and encode it.

From here, the how-to guides cover specific tasks, and the reference covers
every method and default.

## How-to guides

_This section is problem-oriented: each guide states a task and the steps that
complete it._

Unless a guide creates its own buffer, its code assumes
`local Canvas = require 'canvas'`, `local Color = Canvas.Color`, and an existing
canvas named `c`.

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

**Add the checkout to Neovim's runtimepath.** This is the approach the tutorial
uses, and it lets Neovim find both `lua/canvas.lua` and `lua/canvas/`.

```vim
set runtimepath+=/path/to/canvas.nvim
```

The library needs LuaJIT for `bit`. Neovim embeds LuaJIT, so a Neovim checkout
is enough; the module itself does not require a particular Neovim version and
does not call the Neovim API.

### Draw a procedural scene

Use `shade` when the picture is a function of position rather than a set of
shapes. The callback receives the pixel's integer coordinates and its center in
0..1, and it returns a color.

```lua
local Canvas = require 'canvas'
local Color = Canvas.Color

local c = Canvas.new(256, 144)
c:shade(function(_, _, u, v)
  local n = Canvas.fbm(u * 4, v * 4, 5, 7)
  local t = Canvas.smoothstep(0.45, 0.55, v + (n - 0.5) * 0.2)
  return Color.mix(Color.rgb(20, 30, 70), Color.rgb(240, 150, 90), t)
end)
```

`Canvas.fbm` layers value noise at halving amplitude, and `Canvas.smoothstep`
turns a hard threshold into a soft edge. Both are module functions, not methods
on the canvas. The seed makes the pattern reproducible, so replaying the same
time value replays the same frame.

For a single shape with a gradient inside it, use `disc_span` and shade by the
normalized offset from the center.

```lua
c:disc_span(128, 72, 48, function(_, _, nx, ny)
  return Color.rgb(255 * (0.5 + nx * 0.5), 80, 255 * (0.5 + ny * 0.5))
end)
```

### Draw and measure text

Measure with the same options you pass to `text`, then use the measured box to
position the caption. Sharing the options keeps the layout and the painted
glyphs in step.

```lua
local opts = { scale = 2, spacing = 1 }
local caption = 'canvas.nvim'
local w, h = c:measure_text(caption, opts)
c:text(math.floor((c.w - w) / 2), c.h - h - 4, caption, Color.WHITE, opts)
```

`measure_text` returns the width of the widest line and the full height of the
text block. `text` starts at the top-left corner of the first glyph, resets to
that x on every newline, and advances y by the line height.

To use a custom font, pass `opts.font` with `width`, `height`, `advance`, and a
`glyphs` table keyed by byte code. Each glyph is a list of row bitmasks, and bit
0 is the leftmost pixel.

```lua
local font = {
  width = 2,
  height = 2,
  advance = 2,
  glyphs = {
    [65] = { 0x1, 0x2 },
    [63] = { 0x3, 0x3 },
  },
}
c:text(0, 0, 'A', Color.WHITE, { font = font, scale = 4 })
```

Include a glyph for byte 63 (`?`) when the font should show a fallback; an
unknown byte with no fallback entry is skipped.

### Render transparency over the terminal background

Start from a transparent buffer when the terminal background should show
through, then draw colors whose alpha says how much they cover.

```lua
local c = Canvas.new(160, 90)
c:transparent()
c:splat(80, 45, 50, Color.rgb(80, 200, 255), 0.8)
```

`transparent` zeroes every alpha channel but leaves the color channels alone, so
call it before drawing. `splat` adds light and carries the falloff in alpha,
which keeps the halo translucent instead of turning it into an opaque dark dot.

The drawing method decides how the alpha is used: direct-write methods such as
`set`, `hline`, and `vline` overwrite the pixel, `blend` composites source-over,
and `add` accumulates coverage and emitted light. A PNG with any pixel whose alpha is not 255 is
encoded as truecolor RGBA, because a palette image cannot carry per-pixel alpha.

### Choose a PNG encoding

`png` has three output paths, and the buffer's contents select one of them.

| Situation             | Call                         | Result                                           |
| --------------------- | ---------------------------- | ------------------------------------------------ |
| Opaque, default       | `c:png()`                    | 8-bit indexed palette, ordered dithering         |
| Opaque, animation     | `c:png { dither = false }`   | Palette without dithering; smaller output        |
| Opaque, exact colors  | `c:png { truecolor = true }` | 8-bit RGB                                        |
| Any translucent pixel | `c:png()`                    | 8-bit RGBA; `dither` and `truecolor` are ignored |

Dithering trades spatial noise for apparent color depth. It is what makes a
256-color frame read as smooth in a terminal, so it is the default. Turning it
off more than halves the byte count for many frames, which matters when every
frame is re-encoded and transmitted; at animation speeds the banding is usually
not perceptible. Passing `truecolor = true` is the choice when exact channel
values matter more than size.

`save` accepts the same options and writes the bytes to a file.

```lua
c:save('frame.png')
c:save('frame.png', { truecolor = true })
```

### Animate frames

Create the canvas once and redraw into it on every frame. Reusing the buffer
avoids reallocating the pixel table, and comparing the encoded string lets you
skip a transmit when nothing changed.

```lua
local c = Canvas.new(160, 96)
local last
for frame = 1, 60 do
  c:clear(Color.rgb(4, 4, 12))
  c:disc(80 + 40 * math.cos(frame / 10), 48, 20, Color.rgb(255, 140, 40))
  local png = c:png { dither = false }
  if png ~= last then
    -- Hand `png` to a terminal image backend here, or write it with `save`.
    last = png
  end
end
```

`clear` resets every pixel, including alpha, so each frame starts from the same
state. For a transparent scene, use `clear(Color.rgb(0, 0, 0, 0))` or
`transparent` instead.

The canvas camera accumulates `translate` and `rotate` calls. Call
`c.camera:reset()` at the start of a frame if the scene builds a fresh pose each
time. When the viewport changes, call `c:resize(w, h)`; it discards the old
pixels and resizes the camera, so treat it as a setup step rather than a
per-frame one.

### Draw a 3D scene

Every canvas carries a camera sized to the buffer. Project world points through
it, and use the returned depth for size and brightness cues.

```lua
local Canvas = require 'canvas'
local Color = Canvas.Color

local c = Canvas.new(320, 180)
local Vec3 = c.Math.Vec3
local cam = c.camera:reset():rotate(0.4, Vec3.Y):translate(0, 0, 4)

local sx, sy, depth = cam:project(0, 0, 0)
if sx then
  c:disc(sx, sy, math.max(2, 8 / depth), Color.rgb(255, 140, 40))
end
```

`reset` returns the eye to the origin looking down `-z`, and `translate` moves
it to `z = 4`, so the world origin is four units in front. `project` returns the
screen coordinates and the positive camera-space depth; it returns `nil, nil, 0`
when the point is behind the eye or closer than `cam.near`, so test `sx` before
drawing.

World space is right-handed with `+y` up and `+z` toward the viewer. The canvas
counts rows downward, so `project` flips y once for every scene. Angles are in
radians, and `rotate` accepts any `Vec3` axis, defaulting to `Vec3.Z`.

For custom transforms, use `c.Math.Matrix3`. Its `transform` returns four
numbers rather than a `Vec3`, so a per-pixel loop does not allocate a table for
every point.

### Run the animated example

`examples/canvas.lua` paints a glowing 3D wireframe Neovim mark and its bitmap
caption, then hands each encoded frame to Neovim's built-in `vim.ui.img`. It
needs Neovim 0.13 nightly and a terminal with Kitty graphics support, such as
kitty, Ghostty, or WezTerm. It does not need img.nvim or a separate image
backend, because `vim.ui.img` is part of Neovim.

Open `examples/canvas.lua` and run `:luafile %`. The example opens a new tab,
places the image with `vim.ui.img.set`, and re-renders at 20 fps. The mark sways
on its own and leans toward the pointer; each frame is a new PNG byte string.
The example places the new frame before deleting the old one, so the tab keeps a
frame on screen during the swap.

Canvas itself does not depend on Neovim or on `vim.ui.img`; the example is the
only file that uses them.

### Work on the library

All tasks go through `mise`.

```sh
mise run fmt          # format with stylua
mise run fmt:check    # check formatting
mise run lint         # type-check with emmylua_check
mise run test         # run busted on Neovim's LuaJIT
mise run test:coverage
mise run ci           # fmt:check, lint, test
```

Initialize the `library/busted` submodule once after cloning, so the language
server has busted type stubs.

```sh
git submodule update --init --recursive
```

To run one spec, prepare the test dependencies first.

```sh
mise run test:prepare
mise exec -- busted spec/canvas_spec.lua
```

Keep changes inside the package boundary: library modules must not reference
`vim` or load anything from `examples/`. The example may use Neovim APIs such as
`vim.ui.img`, but it must consume only the public canvas API. It is excluded
from the linter because the linter has no Neovim type stubs; stylua still
formats it. Use LuaJIT-compatible Lua without `goto`, and follow the stylua
settings in `stylua.toml` (single quotes, no parentheses for simple calls,
two-space indent, 100 columns, sorted requires).

## Reference

_This section is information-oriented: signatures, defaults, and conventions,
without instruction._

In the method tables below, `c` is a canvas returned by `Canvas.new`.

### Module exports

`require 'canvas'` returns the `Canvas` table.

| Export                               | Description                                                  |
| ------------------------------------ | ------------------------------------------------------------ |
| `Canvas.new(w, h, color?)`           | Create a buffer.                                             |
| `Canvas.Color`                       | The color module, also available as `c.Color`.               |
| `Canvas.Font`                        | The default 8×8 bitmap font, also available as `c.Font`.     |
| `Canvas.Math`                        | `Vec3`, `Matrix3`, and `Camera`, also available as `c.Math`. |
| `Canvas.lerp(a, b, t)`               | Linear interpolation.                                        |
| `Canvas.clamp(v, lo, hi)`            | Clamp a number into a range.                                 |
| `Canvas.smoothstep(edge0, edge1, x)` | Smooth 0..1 transition between two edges.                    |
| `Canvas.hash2(x, y, seed?)`          | Hash a lattice point to 0..1.                                |
| `Canvas.noise(x, y, seed?)`          | Smooth value noise, roughly 0..1.                            |
| `Canvas.fbm(x, y, octaves?, seed?)`  | Fractal noise; `octaves` defaults to 4.                      |

### Files

| File                   | Contents                                                                  |
| ---------------------- | ------------------------------------------------------------------------- |
| `lua/canvas.lua`       | Buffer, drawing primitives, text, palette quantization, and PNG encoding. |
| `lua/canvas/color.lua` | `Color.rgb`, `Color.hsv`, `Color.mix`, and the color constants.           |
| `lua/canvas/font.lua`  | The default 8×8 bitmap font data.                                         |
| `lua/canvas/math.lua`  | `Vec3`, `Matrix3`, and `Camera`.                                          |
| `examples/canvas.lua`  | Animated Neovim demo that displays frames through `vim.ui.img`.           |

### Buffer lifecycle

| Call                       | Returns  | Notes                                                                                                                 |
| -------------------------- | -------- | --------------------------------------------------------------------------------------------------------------------- |
| `Canvas.new(w, h, color?)` | `Canvas` | Creates a `w`×`h` buffer. `color` defaults to opaque black. Asserts `w > 0` and `h > 0`.                              |
| `c:clear(color?)`          | `c`      | Fills every pixel. Defaults to opaque black.                                                                          |
| `c:transparent()`          | `c`      | Sets every alpha to 0; leaves the color channels.                                                                     |
| `c:resize(w, h)`           | `c`      | Replaces the pixels with transparent black and resizes `c.camera`. The camera pose is kept. The same size is a no-op. |
| `c:fade(factor)`           | `c`      | Multiplies every alpha by `factor`.                                                                                   |
| `c:dim(factor)`            | `c`      | Multiplies every color channel by `factor`; leaves alpha alone.                                                       |

Neither `fade` nor `dim` clamps its result; the PNG encoder clamps channel
values to 0..255 when it writes them.

### Pixel access

| Call                   | Returns | Notes                                                                                                                                |
| ---------------------- | ------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| `c:set(x, y, color)`   | `c`     | Overwrites one pixel. Clipped. `color.a` defaults to 255.                                                                            |
| `c:get(x, y)`          | `Color` | Reads one pixel. Out of bounds returns `Color.TRANSPARENT`.                                                                          |
| `c:blend(x, y, color)` | `c`     | Composites source-over with straight alpha. Ignores `color.a <= 0`. Clipped.                                                         |
| `c:add(x, y, color)`   | `c`     | Adds emitted light: the color becomes the intensity-weighted average and coverage saturates at 255. Ignores `color.a <= 0`. Clipped. |

### Drawing

All drawing methods return `c` so calls can chain. Coordinates are clipped to
the buffer; the shape methods below scan only the pixels inside their bounds.

Most of these methods write the color directly instead of compositing it.
`splat` adds light with `add`, and `text` blends, so reach for `blend` or `add`
when a single pixel needs to account for what is already there.

| Call                                        | Notes                                                                                                                                                                                                     |
| ------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `c:hline(x0, x1, y, color)`                 | Horizontal span. Reversed endpoints are swapped.                                                                                                                                                          |
| `c:vline(x, y0, y1, color)`                 | Vertical span. Reversed endpoints are swapped.                                                                                                                                                            |
| `c:line(x0, y0, x1, y1, color)`             | Bresenham line. Endpoints may be floats and are rounded to the nearest pixel; a sub-pixel line becomes one pixel.                                                                                         |
| `c:rect(x, y, w, h, color)`                 | One-pixel rectangle outline. `w` and `h` are full dimensions.                                                                                                                                             |
| `c:fill_rect(x, y, w, h, color)`            | Filled rectangle.                                                                                                                                                                                         |
| `c:fill_polygon(points, shade)`             | Convex polygon fill. `points` is a list of `{ x, y }` vertices. `shade(x, y, u, v)` returns the pixel color, with `u, v` in 0..1 across the polygon's bounding box. Fewer than three vertices is a no-op. |
| `c:disc(cx, cy, radius, color)`             | Filled disc.                                                                                                                                                                                              |
| `c:disc_span(cx, cy, radius, shade)`        | Filled disc whose color comes from `shade(x, y, nx, ny)`. `nx, ny` is the pixel offset from the center divided by the radius, so it runs roughly -1..1.                                                   |
| `c:splat(cx, cy, radius, color, strength?)` | Additive radial glow with quadratic falloff. The color stays at full intensity and alpha carries the falloff. `strength` defaults to 1.                                                                   |
| `c:shade(shader)`                           | Visits every pixel. `shader(x, y, u, v)` returns the color, and `u, v` is the pixel center in 0..1.                                                                                                       |

### Sampling and scaling

| Call                 | Returns | Notes                                                                                                                                                        |
| -------------------- | ------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `c:sample(u, v)`     | `Color` | Bilinear sample at 0..1 canvas coordinates. Clamps to the edge. Color channels are alpha-weighted, so transparent edges do not drag the result toward black. |
| `c:blit_scaled(src)` | `c`     | Draws `src` scaled to fill `c`, compositing source-over.                                                                                                     |

### Text

| Call                               | Returns         | Notes                                                                                                                                  |
| ---------------------------------- | --------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| `c:text(x, y, text, color, opts?)` | `c`             | Draws a string. `x, y` is the top-left corner of the first glyph. Newline is byte 10. Each set glyph pixel is composited with `blend`. |
| `c:measure_text(text, opts?)`      | `width, height` | Measures the widest line and the full block. An empty string is zero wide and one glyph high.                                          |

`opts` is shared by both methods.

| Field         | Type    | Default               | Notes                                           |
| ------------- | ------- | --------------------- | ----------------------------------------------- |
| `font`        | `Font`  | `Canvas.Font`         | Glyph source.                                   |
| `scale`       | integer | `1`                   | Integer upscale per glyph pixel.                |
| `spacing`     | integer | `0`                   | Extra pixels between glyph origins. Not scaled. |
| `line_height` | integer | `font.height * scale` | Pixels from one line origin to the next.        |

The default font covers bytes 32..126. Unsupported bytes use glyph 63 (`?`) when
the font has one; otherwise they are skipped. Bytes are addressed directly, so a
multibyte UTF-8 sequence becomes several fallback glyphs rather than one shaped
character.

### PNG encoding

| Call                  | Returns | Notes                                                                             |
| --------------------- | ------- | --------------------------------------------------------------------------------- |
| `c:png(opts?)`        | string  | Encodes the buffer as a complete PNG.                                             |
| `c:save(path, opts?)` | path    | Encodes and writes the bytes in binary mode. Raises if the file cannot be opened. |

| Option      | Type    | Default | Notes                                                                                |
| ----------- | ------- | ------- | ------------------------------------------------------------------------------------ |
| `truecolor` | boolean | `false` | Use 8-bit RGB instead of the indexed palette. Ignored when any pixel is translucent. |
| `dither`    | boolean | `true`  | Ordered-dither the palette output. Ignored by the RGB and RGBA paths.                |

The encoder chooses the path from the buffer contents. Fully opaque frames use
the palette unless `truecolor` is set. A single pixel with alpha not equal to
255 forces 8-bit RGBA output, because a palette image cannot carry per-pixel
alpha.

### Color

| Call                     | Returns | Notes                                                                |
| ------------------------ | ------- | -------------------------------------------------------------------- |
| `Color.rgb(r, g, b, a?)` | `Color` | Channels run 0..255. `a` defaults to 255.                            |
| `Color.hsv(h, s, v, a?)` | `Color` | `h`, `s`, and `v` run 0..1. `h` wraps modulo 1. `a` defaults to 255. |
| `Color.mix(c1, c2, t)`   | `Color` | Channel-wise mix, including alpha. `t` runs 0..1.                    |

| Constant            | Value                                    |
| ------------------- | ---------------------------------------- |
| `Color.BLACK`       | `{ r = 0, g = 0, b = 0, a = 255 }`       |
| `Color.WHITE`       | `{ r = 255, g = 255, b = 255, a = 255 }` |
| `Color.TRANSPARENT` | `{ r = 0, g = 0, b = 0, a = 0 }`         |

A color is a plain `{ r, g, b, a }` table, so it can be built once and reused in
a draw loop. Channels are numbers rather than integers: `Color.mix` and
`Color.hsv` can produce fractional values, and the encoder quantizes them when
it writes the PNG.

### Font

| Field     | Value                                                       |
| --------- | ----------------------------------------------------------- |
| `width`   | 8                                                           |
| `height`  | 8                                                           |
| `advance` | 8                                                           |
| `glyphs`  | Table keyed by byte code; each value is eight row bitmasks. |

`lua/canvas/font.lua` is the requireable default font. It records the
public-domain attribution for the `font8x8` data. Bit 0 of each row is the
leftmost pixel, and a set bit means that pixel is painted.

### Math

`Canvas.Math` exposes the vector, matrix, and camera types used by 3D scenes.
`c.camera` is a `Camera` created at the canvas dimensions. In the tables below,
`Vec3`, `Matrix3`, and `Camera` mean `Canvas.Math.Vec3`,
`Canvas.Math.Matrix3`, and `Canvas.Math.Camera`.

#### Vec3

| Call                         | Returns | Notes                                                                          |
| ---------------------------- | ------- | ------------------------------------------------------------------------------ |
| `Vec3.new(x?, y?, z?, w?)`   | `Vec3`  | Components default to 0. `w` defaults to 1, which makes the value a point.     |
| `v:add(other)`               | `Vec3`  | Component-wise. Preserves `v.w`.                                               |
| `v:sub(other)`               | `Vec3`  | Component-wise. Preserves `v.w`.                                               |
| `v:scale(s)`                 | `Vec3`  | Component-wise. Preserves `v.w`.                                               |
| `v:dot(other)`               | number  | Dot product.                                                                   |
| `v:cross(other)`             | `Vec3`  | Cross product. Returns a direction, so `w` is 0.                               |
| `v:length()`                 | number  | Euclidean length.                                                              |
| `v:normalize()`              | `Vec3`  | Unit vector. A zero vector comes back as zero with the same `w`, not as `nan`. |
| `Vec3.X`, `Vec3.Y`, `Vec3.Z` | `Vec3`  | Shared basis directions with `w = 0`. Do not mutate them.                      |

#### Matrix3

A matrix stores sixteen numbers in row-major order. Translation lives in the
fourth column, which is what lets one multiply handle both points and
directions: a direction carries `w = 0`, so the translation column multiplies
out.

| Call                       | Returns      | Notes                                                                                                                  |
| -------------------------- | ------------ | ---------------------------------------------------------------------------------------------------------------------- |
| `Matrix3.new()`            | `Matrix3`    | Identity matrix.                                                                                                       |
| `m:reset()`                | `m`          | Returns to the identity in place.                                                                                      |
| `m:multiply(other)`        | `m`          | Post-multiplies in place: `m = m * other`.                                                                             |
| `m:scale(sx, sy?, sz?)`    | `m`          | Per-axis scale. Omitted axes use `sx`.                                                                                 |
| `m:translate(x, y, z)`     | `m`          | Translation.                                                                                                           |
| `m:rotate(angle, axis?)`   | `m`          | Rotation in radians about `axis`, which must be a `Vec3` and defaults to `Vec3.Z`.                                     |
| `m:transform(x, y, z, w?)` | `x, y, z, w` | Transforms a point (`w = 1`, the default) or a direction (`w = 0`). Returns four numbers to avoid allocating a `Vec3`. |
| `m:invert_rigid()`         | `m`          | In-place inverse of a rotation-plus-translation transform. The upper-left 3×3 must be orthonormal; no scale or shear.  |

Chained calls post-multiply, so `m:scale(s):rotate(a)` builds `S * R`. A point
is therefore rotated first and scaled second.

#### Camera

| Field    | Meaning                                                              |
| -------- | -------------------------------------------------------------------- |
| `pose`   | Where the eye is and which way it faces, in world space.             |
| `view`   | World-to-camera transform; the inverse of `pose`.                    |
| `w`, `h` | Viewport size in pixels.                                             |
| `focal`  | Focal length in pixels. `Camera.new` sets it to `h * 1.25`.          |
| `near`   | Depths at or below this count as behind the eye. Defaults to `0.05`. |

| Call                       | Returns         | Notes                                                                   |
| -------------------------- | --------------- | ----------------------------------------------------------------------- |
| `Camera.new(w, h)`         | `Camera`        | Creates a camera at the origin looking down `-z`.                       |
| `cam:sync()`               | `cam`           | Recomputes `view` from `pose`.                                          |
| `cam:reset()`              | `cam`           | Resets the pose to the identity and syncs. Keeps the viewport and lens. |
| `cam:resize(w, h)`         | `cam`           | Updates the viewport and focal length. Keeps the pose.                  |
| `cam:translate(x, y, z)`   | `cam`           | Moves the eye and syncs. Calls accumulate.                              |
| `cam:rotate(angle, axis?)` | `cam`           | Turns the eye and syncs. Calls accumulate.                              |
| `cam:direction(x, y, z)`   | `x, y, z`       | Rotates a direction into camera space, ignoring translation.            |
| `cam:project(x, y, z)`     | `sx, sy, depth` | Projects a world point. Returns `nil, nil, 0` when `depth <= near`.     |

### Conventions

- **Canvas coordinates.** The origin is the top-left pixel. `x` grows right and
  `y` grows down. Pixel `(x, y)` covers the unit square whose top-left corner is
  `(x, y)`.
- **Buffer layout.** `c.data` is a flat, 1-based array of RGBA numbers. Pixel
  `(x, y)` starts at index `(y * c.w + x) * 4 + 1`. The channels are red, green,
  blue, alpha, each 0..255.
- **Alpha.** Alpha is straight coverage, so the color channels are not
  premultiplied by it. Alpha 0 is transparent and alpha 255 is opaque. Alpha is
  independent of brightness: a dim pixel can be opaque and a bright pixel can be
  translucent.
- **Math coordinates.** Right-handed with column vectors: `+x` right, `+y` up,
  `+z` toward the viewer. The eye looks down `-z`. Angles are radians and turn
  counter-clockwise looking down the axis toward the origin.
- **Chaining.** Mutating canvas and math methods return the receiver, so calls
  chain. `get`, `sample`, `measure_text`, `transform`, `direction`, and `project`
  return values.
- **Clipping.** Pixel and span methods clip to the buffer. `shade` visits exactly
  the buffer's pixels. Shape methods scan only their bounding boxes.

## Explanation

_This section is understanding-oriented: the reasoning behind the design,
without recipes._

### Why the encoder is pure Lua

Doing the encoding in-process removes external tools and filesystem round-trips.
An example of this is a 200×120 frame that becomes a string in the same Lua
call that draws it; no ImageMagick process, no temporary file, and no image
library take part. The encoder needs four pieces to make that work: CRC32 for
PNG chunks, Adler32 for the zlib wrapper, a DEFLATE stream for the pixel data,
and the PNG chunk framing itself. All four are implemented in
[lua/canvas.lua](lua/canvas.lua), and the only non-standard Lua facility they
borrow is LuaJIT's `bit` library for 32-bit arithmetic. Therefore the library
runs anywhere Neovim's LuaJIT runs.

The DEFLATE implementation is deliberately small: it uses fixed Huffman codes
and greedy LZ77 matching rather than an optimal entropy coder. Fixed codes need
no code-length tables, and palette indices repeat enough that most of the
compression comes from back-references anyway. The result is an encoder whose
code stays small.

### Why the palette is the default

For opaque terminal art, the indexed image is both cheaper to produce and closer
to the intended look. An example of the difference is a 180×104 frame: it costs
13.6 ms and 70 KB as truecolor, but 2.0 ms and 8.7 KB as a 256-color palette
with ordered dithering. Palette indices repeat, so LZ77 compresses them well;
truecolor bytes vary per pixel, so they compress poorly and the stream grows.
The palette is also the form that looks intentional on a terminal, which is why
it is the default rather than an option.

The tradeoff is that palette quantization is lossy. Use `truecolor = true` when
exact channel values matter, and `dither = false` when animation makes the
smaller stream more valuable than a smooth gradient. A translucent frame cannot
use the palette path at all, so it pays the truecolor cost automatically.

### How alpha behaves

Alpha records coverage, not brightness. An example of the distinction is a dim
white pixel with alpha 255, which is opaque, and a bright white pixel with alpha
32, which is mostly transparent. `fade` multiplies alpha, so the whole frame
loses coverage; `dim` multiplies the color channels, so the frame loses
brightness but keeps its footprint; `transparent` zeroes alpha and leaves the
stored color in place. Keeping those operations separate is what lets a scene
hold light in the color channels while changing how much of the background it
covers.

Because a palette PNG has no alpha channel, a single pixel whose alpha is not
255 forces the RGBA path. That is a property of the format, not a policy of the
library.

### Why blend and add are separate

Painting a surface and adding emitted light are different operations, and one
formula cannot serve both. An example of the difference is a 50% red painted
over blue with `blend`, which produces an opaque purple, while a 25% white added
over transparent with `add` produces bright white at 25% coverage, and a second
splat raises that coverage to 50% without dimming the center. `blend` uses
source-over with straight alpha, so the destination's coverage limits how much
of the source shows. `add` averages colors by intensity and saturates coverage at
1, so overlapping glows accumulate instead of replacing one another. `splat`
uses `add` for that reason, and `text` uses `blend` because glyphs paint over the
background rather than emit light.

### How the palette and dithering work

A 256-entry palette can approximate a much larger color space when near-neutral
colors get their own ramp and the quantization error is dispersed. An example of
the layout is 6×6×6 = 216 cube entries followed by a 40-step gray ramp, which
fills all 256 slots. A 6-level cube alone bands a dark gradient into visible
steps; the gray ramp gives near-neutral pixels 40 levels instead. An 8×8 Bayer
matrix supplies a per-pixel threshold, and its amplitude is one palette step so
the dither disappears into the quantization it is compensating for. The cube and
the ramp have different step sizes, so each branch dithers at its own scale;
using the cube's amplitude on the ramp would shred a smooth gradient into
static.

### How text is laid out

Text layout must use the same metrics for measurement and painting, or a
centered box drifts away from the glyphs. An example of the shared path is
`measure_text('AB', { scale = 2, spacing = 1 })` and the matching `text` call:
both resolve font, scale, spacing, and line height through the same helper.
Width is the maximum line length times `font.advance * scale`, plus one spacing
gap between each pair of glyphs. Height is one glyph height plus `line_height`
for every line after the first. A newline resets x to the origin and advances y
by the line height, so the measured box contains exactly the painted glyphs.

The default font is a monospace 8×8 bitmap addressed by byte code. Wrapping,
alignment, proportional advances, kerning, Unicode shaping, and grayscale
antialiasing are not implemented, so a caller that needs any of them has to
build the layout or the font outside this API.

### Why the math layer uses 4×4 matrices

One matrix type handles rotation, scale, and translation, so a composed
transform has one code path. An example of why that matters is a camera that
both turns and moves: it is a single matrix, and a point and a direction go
through the same multiply with `w = 1` or `w = 0`. Translation lives in the
fourth column, so the `w = 0` case multiplies it out; that is why directions
ignore translation without a second function. Chained calls post-multiply, so
`m:scale(s):rotate(a)` builds `S * R`, and a point is rotated before it is
scaled. Reading the chain in reverse order of writing is the cost of the fluent
API.

The camera keeps a pose and a view. The pose says where the eye is; the view
undoes that pose, so moving the eye moves the world in the opposite direction.
A rigid transform's inverse is cheap because the inverse of a rotation is its
transpose, which is why `invert_rigid` only needs the upper-left 3×3 to be
orthonormal. `project` divides by depth and flips y once for every scene, so
scenes do not each carry a minus sign.

### Why scenes receive the canvas

A scene should not load modules or know how it is hosted; it should draw into
the surface it is given. An example of this is the example's `draw(c, state)`,
which uses `c.Math.Vec3`, `c.camera`, `c:text`, and `c:splat` without calling
`require` at all. `Canvas` exposes `Color`, `Font`, and `Math` on the module and
on each instance, so one argument carries every type the scene needs. The host
decides the buffer size, the frame clock, and where the encoded bytes go; the
scene only draws.

The package boundary follows from the same idea. Library modules never reference
`vim` and never load the example; the example is a Neovim-specific consumer of
the public API. It is excluded from the Lua linter because it uses Neovim APIs,
but stylua still formats it.

### How the tests observe the encoder

A test should check the bytes a consumer would receive, not the encoder's
internal state. An example of this is the independent PNG decoder in
[spec/canvas_spec.lua](spec/canvas_spec.lua): it walks the chunks, inflates the
fixed-Huffman stream with its own bit reader, and reverses the PNG filters.
Sharing a decoder with the encoder would let a symmetric bug pass; an
independent decode fails when a chunk, checksum, stride, or filter is wrong.

The specs run in-process on Neovim's LuaJIT. They spawn no child Neovim, wait on
no autocmd, and need no graphics terminal. `spec/canvas_spec.lua` writes one file
through `save`, reads the signature back, and removes it. A Bresenham loop that
fails to terminate is caught by a VM-instruction budget, so a hang becomes a
named test failure instead of a stalled runner.

### Current limits

- **Text.** Wrapping, alignment, proportional advances, kerning, Unicode
  shaping, and a non-monospace fallback font are not implemented. The optional
  grayscale atlas for antialiased text is still a proposal.
- **Camera.** Every canvas creates a camera eagerly. Whether scenes should get a
  lazily created camera or an explicit option is still open.
- **PNG.** The encoder writes fixed-Huffman DEFLATE with filter type 0 and only
  the chunks a decoder needs: IHDR, PLTE when indexed, IDAT, and IEND. It does
  not implement interlacing, adaptive per-row filters, gamma or color-profile
  chunks, or per-image palette optimization.
