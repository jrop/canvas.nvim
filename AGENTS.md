# canvas.nvim - Agent Development Guide

## Project

A pure-LuaJIT image library: antialiased paths and outline text drawn into an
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
- `mise run test` — run the specs on Neovim 0.13.0's LuaJIT; no terminal is
  needed
- `mise run test:version [--coverage] <version>` — run the specs against one
  Neovim version, which mise installs first (`nightly` is refreshed when its
  tag moves)
- `mise run test:all` — run the specs against 0.10.4, 0.11.7, 0.12.7,
  0.13.0, and nightly, stopping at the first version that fails
- `mise run test:coverage` — run the specs with line coverage on 0.12.7
- `mise run ci` — `fmt:check` → `lint` → `test:all`; GitHub CI runs
  the same steps through the `mise run ci` step in
  `.github/workflows/ci.yaml`

The specs run on test.nvim's own runner, so the suite needs no Lua, luarocks,
or busted install. Run one spec file, or narrow by case name, by invoking the
vendored file directly:

```sh
nvim --clean -l lua/canvas/vendor/test.lua spec/png_spec.lua
nvim --clean -l lua/canvas/vendor/test.lua --filter 'stroke_path'
```

Two scripts measure performance. Both run the workloads defined in
`scripts/workloads.lua`, i.e., fixed frame sequences that each isolate one
kind of drawing, plus `mixed`, which combines them as an animated overlay
does:

```sh
scripts/benchmark.lua --ref HEAD            # every workload, tree vs HEAD
scripts/benchmark.lua --runs 12 mixed       # one workload, more processes
scripts/profile.lua mixed                   # VM states, hot functions, traces
scripts/profile.lua --mode l stroke-add     # hot lines
```

Judge a performance change with `benchmark.lua`, never with one timed run.
LuaJIT settles how it compiles the hot loops once per process, so the same
code can run at 9 ms a frame in one process and 15 ms in the next; the script
times each sample in a fresh process and reports the median and spread. It
also hashes each workload's output, so a refactor that should not change
pixels shows `pixels identical`. When the spread is wide, run `profile.lua`:
its report names each flush's cause, and on arm64 the usual one is "failed
to allocate mcode memory", which `--jit sizemcode=256` avoids (see
`scripts/profile.lua`).

## Architecture

The README's "Files" table lists every module; this section says what each
one owns. Requires point one way, toward `options`, `color`, `transform`,
`zlib`, and `raster`, which require nothing else in the package. The one
exception is `command.outline`, which loads `font` when it first lays out
text: `font`'s options include the clip mask's, and masks load `command`
through the renderer.

Drawing is split in three. The image API checks arguments and describes each
call as a command; it never decides which pixels a command covers. The
renderer decides that. The geometry modules (`path`, `font`, `transform`)
are a shared toolbox the renderer calls as it needs.

- **`lua/canvas/init.lua`** — the public table: `image`, `path`, `cells`, `transform`,
  `mask`, `gradient`, `color`, `font`, and `png`.
- **`lua/canvas/image.lua`** — the image API, in three chapters:
  - *Paints*: `channels`, `check_paint`, and `painter`, which resolves a paint
    into what the renderer draws with: a `ColorPaint`, a `GradientPaint`, or a
    `pattern` (`canvas.Pattern`, carrying an `ImagePaint`-shaped sampling
    record at step 1). `draw` builds the `image` kind of that same sampling
    record, so every paint is made here and none is changed after.
  - *Image*: an image is a handle onto a surface, i.e. `_surface` plus
    the rectangle `_x`, `_y`, `w`, `h`, which is what makes a view share its
    parent's pixels. `new`, `from_bytes`, `decode` (PNG sniffing today),
    `edit`, `fill`, `view`, `clone`, `quantize`, and `bytes`.
  - *Drawing*: `fill_path`, `stroke_path`, `text`, `draw`, and `fill` check
    their arguments, resolve a `clip` path or rect into a mask, and hand the
    renderer a command (see `command.lua`), with the paint resolved but
    nothing flattened or rasterized.
- **`lua/canvas/command.lua`** — the commands, one class per kind (`fill`,
  `stroke`, `text`, `image`, `paint`, `mask`), and `outline`, the shared way
  to turn one into closed polylines and a fill rule. The type checker does
  not narrow a command by its `kind`, so code that branches on it casts once
  per branch. A fill's curves are flattened after the transform; strokes,
  text, and images are straight lines from the start, built as polylines
  (`Path.stroke_polylines`, `font.outlines`), so a transform only moves
  their points. The renderer draws every command through it.
- **`lua/canvas/render.lua`** — the renderer: surfaces (FFI byte arrays, `rgba8` for images and `a8` for
  masks), `read`, `write`, `edit`, and `draw`, which turns
  each command into polylines with `command.outline` and covers them with
  `raster`. Its *Blending* chapter holds `over`, `add`, and `replace`,
  one function per blend mode, taking the source already scaled by coverage,
  and `composite`, which dispatches to them for a color that changes per
  pixel. `fill` takes the runs `raster.scan` returns and blends them in a
  function picked once per call: `cover_over`, `cover_add`, or
  `cover_replace` for a solid color, `cover_paint` for a gradient or an
  image, and `cover_clipped` through a mask. Each case keeps its own loop,
  because LuaJIT compiles a loop specialized for the first case it meets, and
  a shared loop made every other case branch off it. For the same reason,
  never fold these into one loop built from a closure: closures from one
  function share its compiled code.
- **`lua/canvas/options.lua`** — validators (`number`, `enum`, `instance`) and
  `check`, which validates an options table against a spec and returns it with
  defaults filled in; `numbers` checks positional coordinates, and `size` an
  image's or mask's. Each module owns
  the spec for its own options, right above the `@class` that documents it.
- **`lua/canvas/drawing.lua`** — the options every drawing call takes
  (`transform`, `mode`, `opacity`, `clip`), shared by `image` and `font`.
- **`lua/canvas/gradient.lua`** — linear and radial gradients, baked into a
  256-entry table and evaluated in the shape's own coordinates.
- **`lua/canvas/mask.lua`** — clip masks: an `a8` surface,
  built by filling paths, passed to drawing calls as `clip`.
- **`lua/canvas/raster.lua`** — the scanline
  rasterizer, geometry only: the exact-area coverage of
  closed polylines, returned as runs, i.e., parallel FFI arrays of row, first
  and last pixel, and coverage. It never sees an image or a color, and it
  never calls out, so its loop compiles apart from the blending. A scan takes
  the reusable scratch and runs, and a caller hands the runs back with
  `release` once read, so a nested or failed scan allocates its own rather
  than trampling another's.
- **`lua/canvas/path.lua`** — path building over flat numeric `_ops` storage
  (opcode plus coordinates per command, one list per path), with checked
  public builders over unchecked `_move`/`_line`/`_quad`/`_cubic`/`_close`/
  `_elliptic_arc` that the library's own code uses; curve flattening
  (Wang's formula, 1/32 px `tolerance`, fresh tables per call); the fill rule
  and its option; and stroking, which turns a path into closed pieces whose
  nonzero fill is its stroke, as polylines (`stroke_polylines`, which first
  splits lines into dash runs when `dash` is set) or, through
  `from_polylines`, as a path (`Path:stroke`).
- **`lua/canvas/transform.lua`** — 2D affine transforms, the validator for a
  drawing call's `transform`, and `_max_scale`, which stroking uses.
- **`lua/canvas/font.lua`** — the `Font` class: UTF-8 decoding, the text
  options (`size` is an em size in pixels; `scale` multiplies the font's
  default em size), and the single layout pass behind `font:measure`, the
  public `font:layout` (placed runs with codepoint, drawn glyph, advance,
  and position), `font:wrap`, `font:metrics`, `font:has`, and
  `font:advance`. Glyph records (advance plus parser glyph index) live in
  the internal `_glyphs` table, filled lazily per codepoint. `place` turns
  that layout into each glyph's pen position and baseline in target
  pixels; `outlines` (and through it `font:path`) maps the glyphs'
  flattened contours (cached per glyph and scale) through `place`, so
  the renderer puts a glyph in the same spot. Loading: `font.truetype`
  (bytes), `font.find` (path or family, resolved via verified `fc-match`
  or a name-table scan of the platform font directories), and
  `font.default()` (`find(nil)`: `vim.g.canvas_font`, `vim.g.font`, then
  `guifont`, then generic families, then any installed font). `img:text`
  requires a font; there is no built-in one.
- **`lua/canvas/ttf.lua`** — the pure-Lua TrueType parser behind
  `font.truetype`: table directory (including `.ttc` face offsets), cmap
  formats 4 and 12, `hmtx` advances, `kern` format 0 plus GPOS PairPos
  formats 1 and 2 kerning (extension lookups included; each lookup applies
  its first subtable that covers a pair), face names read straight from
  the file for the installed-font scan, and `glyf` outlines (simple flag-run decoding,
  composite glyphs with XY offsets, scale matrices, and anchor-point
  matching). Glyphs decode lazily per codepoint. `glyph_path` returns any
  glyph, `glyf` or CFF, as a `canvas.Path` in font units. Hinting is not
  supported.
- **`lua/canvas/cff.lua`** — CFF outlines for `.otf` fonts: the `CFF `
  table's INDEXes and DICTs (CID-keyed fonts included, through FDArray and
  FDSelect formats 0 and 3), and a Type 2 charstring interpreter (every
  path operator, flex included, hint masks skipped by stem count, local
  and global subroutines) that draws a glyph as a path. CFF2, `seac`
  accents, and the deprecated arithmetic operators raise by name.
- **`lua/canvas/color.lua`** — colors, and `try_unpack`, the one place that
  decides what a color is. It also owns `_levels` and `_snap`, the per-byte
  tables that snap a channel to a list of levels; the xterm palette built
  from them (`_XTERM_CUBE`, `_XTERM_GRAYS`, `xterm`, and `_xterm_rgb`, which
  `quantize` shares); and `ansi`. `xterm` and `ansi` take `0xRRGGBB`
  integers, the form `canvas.cells` returns.
- **`lua/canvas/cells.lua`** — `canvas.cells`: an image as half-block
  terminal cells, one cell per column and pair of rows, returned as rows of
  runs that share one `fg` and `bg`. Like `png`, it reads pixels through
  `edit`.
- **`lua/canvas/quantize.lua`** — what `img:quantize` does once its
  arguments are checked: each preset (`PRESETS`) as the `color` levels its
  channels snap to, plus a gray ramp for `'xterm256'`, and an 8x8 Bayer
  threshold per pixel, or 0.5 without dithering. It owns the `'cube16'`
  levels and the dither option, and reads the xterm levels and the
  cube-or-gray choice from `color`, so a quantized
  color and `color.xterm` agree. Like `png`, it reads pixels through `edit`.
- **`lua/canvas/png.lua`** — lossless encoding (exact palette with `tRNS`, else
  filtered RGB/RGBA) and decoding.
- **`lua/canvas/zlib.lua`** — CRC32, inflate, and deflate, through one of two
  implementations chosen at load: the system zlib through the FFI when the host has
  one, and otherwise the Lua fallback (fixed-Huffman deflate, full inflate,
  Adler32). The system binding uses private `canvas_zlib_*` names, because
  LuaJIT silently ignores a second declaration of a name, so another module's
  `crc32` would otherwise define the types canvas calls zlib through.
  `_implementations` and `_use` exist for the specs.
- **`lua/canvas/vendor/test.lua`** — test.nvim, vendored by `nvim-bundle` from
  `nvim-bundle.json`. The file is generated and stylua-ignored, so change the
  pin and run `nvim-bundle install` rather than editing it. Specs import the
  spec API from it, i.e., `describe`, `it`, and `assert` are locals, not
  globals. Its `assert.deep_equal` takes `(got, want)`.
- **`lua/canvas/vendor/img.lua`** — img.nvim, vendored the same way as a
  development dependency (its own vendored test.nvim excluded). Only the
  example uses it, for display and `Img.cell_size()`; no library module
  requires it.
- **`scripts/`** — `benchmark.lua` and `profile.lua`, executable `nvim -l`
  scripts over the workloads in `workloads.lua`; see Commands. Like the
  example, they use only the public canvas API, and they do not depend on the
  example.
- **`lua/canvas/examples/canvas.lua`** — the animated Neovim demo. It draws each frame at
  the terminal's cell size and places it in its window with the vendored
  img.nvim, so it runs on every supported Neovim version.
- **`lua/canvas/examples/canvas_cells.lua`** — the same demo with no
  graphics protocol: each frame is drawn at 4 times the cell canvas's size,
  shrunk into it with `img:draw`'s `'area'` filter (drawn straight at cell
  size, the pixel-sized strokes covered whole half-cells), quantized to
  `PALETTE` (`'cube16'`) without dithering, and goes through `canvas.cells` into the
  demo buffer's text. Pixels left at the snapped backdrop are made
  transparent first, so empty cells are plain spaces with no highlight. Each
  run gets two extmarks, a text-color group and a background group, one
  group per palette color and side, because Neovim never frees a highlight
  group and a group per color pair ran out (E849) within seconds.
- **`lua/canvas/examples/minimap.lua`** — a code minimap of the current window's buffer. It
  lays the buffer out with the built-in font, colors runs by treesitter capture,
  and shades the lines in view with a gradient, caching the text layer so only
  the band and cursor line change on a scroll.
- **`lua/canvas/examples/startup.lua`** — a startup screen: "Neovim" in the logo's
  colors and recent files as a grid of treesitter-colored code thumbnails
  that fits the window. Keys and labels are buffer text; the pictures are PNGs cached
  under `stdpath('cache')` by a key of everything that decides their pixels
  and shown through `Img.file`, so a cached start loads no font.
  `spec/startup_spec.lua` checks it with img.nvim stubbed.
- **`lua/canvas/examples/smear.lua`** — a smear cursor. It hides the terminal's cursor
  through a `blend=100` highlight in `'guicursor'`, and draws its own below
  the text as one editor placement covering only the cells in use. Each
  corner of the cursor's box is a critically damped spring, stiff when it
  leads the motion and loose when it trails, so a jump stretches the box;
  the smear sheds particles as it moves, or rising fire-colored embers on a jump
  of eight cells or more. A timer runs only while something moves. It aims
  again after every redraw, from a decoration provider's `on_end`, because
  the text can move under a still cursor (a sign column appearing) and a
  jump off screen has no screen position until the view scrolls.
  `spec/smear_spec.lua` checks it with img.nvim stubbed, from Neovim 0.11,
  because 0.10's `nvim -l` keeps no screen view.

## Test environment

The whole suite is host-side. Nothing spawns a child Neovim, waits on autocmds,
or needs a graphics terminal. There is one renderer, so exact-pixel specs
hold however the spec runs, `--isolate case` included.

- `spec/png_spec.lua` builds its decoder fixtures at test time: the spec
  filters rows from pixel formulas, and the system zlib, loaded through the FFI
  as `z` or `libz.so.1`, compresses them and checksums the chunks. That keeps
  the decoder honest against an encoder canvas did not write, including
  dynamic-Huffman blocks, and the encoder is then checked by decoding its own
  output. The suite therefore needs a system zlib, which macOS and Linux
  distributions ship. The PNG cases run once per zlib implementation, because on a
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
  `canvas.examples`, and the examples must consume only the public canvas API
  (plus `canvas.vendor.img`). The examples live in `lua/canvas/examples`, so
  they load canvas with a plain `require`; `examples/` is a symlink to it.
- Pixels are straight-alpha bytes. Compositing converts to premultiplied form
  internally and rounds once on the way back, so `bytes` returns what
  `from_bytes` or `edit` wrote.
- FFI pointers are typed as `canvas.Ptr` (byte or integer arrays) or
  `canvas.Cells` (double arrays); cast allocations with `--[[@as ...]]`.
- `png.encode` never changes pixels.
- A paint is a color (table or hex string), a gradient, or a pattern;
  `image.lua` resolves it into a `canvas.Painter`, and only the renderer evaluates it. Only the renderer
  writes pixels. Everything else, `png` included, goes through the public
  bulk calls: `edit`, `bytes`, and `from_bytes`. There are no per-pixel
  callbacks or `get`/`set`, because one call per pixel would dominate.
- Specs read and write single pixels through `spec/support/pixel.lua`
  (`get`, `set`, `fill`), which works through `edit`.
- Every public call checks its arguments and options once, at its entry, and
  raises with its own name (`image:fill_path: ...`) at the caller's line, i.e.
  level 2 from the call itself or level 3 from a helper it calls. The code
  behind the entry trusts what was checked: internal callers use the unchecked
  variants (`Path.stroke_polylines`, `font.outlines`, the `_`-prefixed
  builders) rather than re-checking.
- Option defaults live only in specs; code reads checked options directly
  rather than writing `opts.x or default`.
- Methods that build on their receiver mutate it and return it (`translate`,
  `line_to`); methods that return something new are named for the result
  (`inverse`, `transformed`, `clone`, `stroke`).
