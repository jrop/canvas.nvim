# canvas.nvim - Agent Development Guide

## Project

A pure-LuaJIT image library: antialiased paths and bitmap text drawn into an
RGBA buffer, plus PNG encoding and decoding. The library needs LuaJIT, because
pixels live in FFI `uint8_t` arrays and the bit operations come from `bit`;
Neovim's embedded LuaJIT is enough.

The repository is a standalone library, not a plugin; it is meant to be
vendored. The example uses img.nvim, vendored as a development dependency, for
display.

## Commands

All tasks use `mise`:

- `mise run fmt` — format with stylua
- `mise run fmt:check` — check formatting
- `mise run lint` — type-check with `emmylua_check` (warnings are errors)
- `mise run test` — run the specs on Neovim 0.12.6's LuaJIT; no image backend
  or terminal is needed
- `mise run test:version [--coverage] <version>` — run the specs against one
  Neovim version, which mise installs first (`nightly` is refreshed when its
  tag moves)
- `mise run test:all` — run the specs against 0.10.4, 0.11.7, 0.12.6, and
  nightly, stopping at the first version that fails
- `mise run test:coverage` — run the specs with line coverage
- `mise run ci` — `fmt:check` → `lint` → `test:all`; GitHub CI runs the same
  steps

The specs run on test.nvim's own runner, so the suite needs no Lua, luarocks,
or busted install. Run one spec file, or narrow by case name, by invoking the
vendored file directly:

```sh
nvim --clean -l lua/canvas/vendor/test.lua spec/png_spec.lua
nvim --clean -l lua/canvas/vendor/test.lua --filter 'stroke_path'
```

## Architecture

The README's "Files" table lists every module; this section says what each
one owns. Requires point one way, toward `options`, `color`, `transform`,
`raster`, and `zlib`, which require nothing else in the package.

- **`lua/canvas/init.lua`** — the public table: `image`, `path`, `transform`,
  `mask`, `gradient`, `color`, `font`, `png`.
- **`lua/canvas/image.lua`** — the image buffer and the only code that writes
  pixels, in three chapters:
  - *Paint and blending*: `channels`, `composite` for the three blend modes,
    `bilinear` sampling, and `painter`/`color_at` for the four paint kinds
    (color, gradient, function, and the source image `draw` samples).
  - *Image*: the buffer (a base pointer, a stride, and the owning allocation,
    which is what makes views share memory), `get`, `set`, `fill`, `view`,
    `clone`, and `bytes`.
  - *Drawing*: `fill_path`, `stroke_path`, `text`, and `draw`, which all reach
    pixels through `cover`. It hands `raster.scan` a stable callback and a
    context table, never a fresh closure, because LuaJIT cannot compile
    closure creation and traces through it kept aborting.
- **`lua/canvas/options.lua`** — validators (`number`, `enum`, `instance`) and
  `check`, which validates an options table against a spec and returns it with
  defaults filled in; `numbers` checks positional coordinates. Each module owns
  the spec for its own options, right above the `@class` that documents it.
- **`lua/canvas/drawing.lua`** — the options every drawing call takes
  (`transform`, `mode`, `opacity`, `clip`), shared by `image` and `font`.
- **`lua/canvas/gradient.lua`** — linear and radial gradients, baked into a
  256-entry table and evaluated in the shape's own coordinates.
- **`lua/canvas/mask.lua`** — clip masks: per-pixel coverage built by filling
  paths, passed to drawing calls as `clip`.
- **`lua/canvas/raster.lua`** — geometry only: the exact-area coverage of
  closed polylines, handed back as `visit(ctx, y, x_first, x_last, coverage)`
  runs. It never sees an image or a color. A scan takes the reusable scratch
  buffers and puts them back clean, so a nested or failed scan allocates its
  own rather than trampling another's.
- **`lua/canvas/path.lua`** — path building, with checked public builders over
  unchecked `_move`/`_line`/`_quad`/`_cubic`/`_close`/`_elliptic_arc` that the
  library's own code uses; SVG path data; curve flattening (Wang's formula,
  1/32 px `tolerance`); and `stroke`, which turns a path into the path of
  closed pieces whose nonzero fill is its stroke.
- **`lua/canvas/transform.lua`** — 2D affine transforms, the validator for a
  drawing call's `transform`, and `_max_scale`, which stroking uses.
- **`lua/canvas/font.lua`** / **`font8x8.lua`** — the `Font` class: the
  default font, the BDF parser, UTF-8 decoding, the text options, and the
  single layout pass that both `font:measure` and `font:path` use; `img:text`
  fills `font:path`. The glyph data.
- **`lua/canvas/color.lua`** — colors, and `try_unpack`, the one place that
  decides what a color is.
- **`lua/canvas/png.lua`** — lossless encoding (exact palette with `tRNS`, else
  filtered RGB/RGBA) and decoding.
- **`lua/canvas/zlib.lua`** — CRC32, inflate, and deflate, through one of two
  backends chosen at load: the system zlib through the FFI when the host has
  one, and otherwise the Lua fallback (fixed-Huffman deflate, full inflate,
  Adler32). The system binding uses private `canvas_zlib_*` names, because
  LuaJIT silently ignores a second declaration of a name, so another module's
  `crc32` would otherwise define the types canvas calls zlib through.
  `_backends` and `_use` exist for the specs.
- **`lua/canvas/vendor/test.lua`** — test.nvim, vendored by `nvim-bundle` from
  `nvim-bundle.json`. The file is generated and stylua-ignored, so change the
  pin and run `nvim-bundle install` rather than editing it. Specs import the
  spec API from it, i.e., `describe`, `it`, and `assert` are locals, not
  globals. Its `assert.deep_equal` takes `(got, want)`.
- **`lua/canvas/vendor/img.lua`** — img.nvim, vendored the same way as a
  development dependency (its own vendored test.nvim excluded). Only the
  example uses it, for display and `Img.cell_size()`; no library module
  requires it.
- **`examples/canvas.lua`** — the animated Neovim demo. It draws each frame at
  the terminal's cell size and places it in its window with the vendored
  img.nvim, so it runs on every supported Neovim version.

## Test environment

The whole suite is host-side. Nothing spawns a child Neovim, waits on autocmds,
or needs a graphics terminal.

- `spec/png_spec.lua` builds its decoder fixtures at test time: the spec
  filters rows from pixel formulas, and the system zlib, loaded through the FFI
  as `z` or `libz.so.1`, compresses them and checksums the chunks. That keeps
  the decoder honest against an encoder canvas did not write, including
  dynamic-Huffman blocks, and the encoder is then checked by decoding its own
  output. The suite therefore needs a system zlib, which macOS and Linux
  distributions ship. The PNG cases run once per zlib backend, because on a
  host with zlib the Lua fallback would otherwise go untested.
- Shape specs assert exact coverage, i.e., the sum of alphas equals the shape's
  area. Curves are flattened into chords inside the true curve, so curved
  areas carry a tolerance derived from the 1/32 px flattening bound, stated
  beside each assertion.

## Conventions

- LuaJIT; do **not** use goto.
- Stylua: single quotes, no call parentheses for simple statements, 2-space
  indent, 100-column width, sorted requires.
- Keep the package boundary: library modules must not load anything from
  `examples/`, and the example must consume only the public canvas API.
- Pixels are straight-alpha bytes. Compositing converts to premultiplied form
  internally and rounds once on the way back, so `get` returns what `set`
  wrote.
- FFI pointers are typed as `canvas.Ptr` (byte or integer arrays) or
  `canvas.Cells` (double arrays); cast allocations with `--[[@as ...]]`.
- `png.encode` never changes pixels.
- A paint is a color (table or hex string), a gradient, or a function
  `(x, y, u, v)`; evaluate it only through `painter` and `color_at` in
  `image.lua`, and write pixels only from `image.lua`'s `cover`, `set`,
  `fill`, and `from_bytes`. `png.decode` is the one exception: it fills a new
  image's buffer.
- Every public call checks its arguments and options once, at its entry, and
  raises with its own name (`image:fill_path: ...`) at the caller's line, i.e.
  level 2 from the call itself or level 3 from a helper it calls. The code
  behind the entry trusts what was checked: internal callers use the unchecked
  variants (`Path.stroke`, `font.path`, the `_`-prefixed builders) rather than
  re-checking.
- Option defaults live only in specs; code reads checked options directly
  rather than writing `opts.x or default`.
- Methods that build on their receiver mutate it and return it (`translate`,
  `line_to`); methods that return something new are named for the result
  (`inverse`, `transformed`, `clone`, `stroke`).
