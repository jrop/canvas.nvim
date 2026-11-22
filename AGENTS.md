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
`zlib`, and the CPU backend's `raster`, which require nothing else in the
package. The one exception is `command.outline`, which loads `font` when it
first lays out text: `font`'s options include the clip mask's, and masks live
on the backend, which loads `command`.

Drawing is split in three. The image API checks arguments and describes each
call as a command; it never decides which pixels a command covers. Each
backend decides that its own way. The geometry modules (`path`, `font`,
`transform`) are a shared toolbox that backends call as they need.

- **`lua/canvas/init.lua`** — the public table: `image`, `path`, `transform`,
  `mask`, `gradient`, `color`, `font`, `png`, `flush`, and `backend`
  (`canvas.backend()` names the backend in use; `_use` and `_break` are
  private hooks for the specs).
- **`lua/canvas/image.lua`** — the image API, in three chapters:
  - *Paints*: `channels`, `check_paint`, and `painter`, which resolves a paint
    into what a backend draws with: a `ColorPaint` or a `GradientPaint`.
    `draw` builds the third kind, the `ImagePaint` that samples its source,
    so every paint is made here and none is changed after.
  - *Image*: an image is a handle onto a backend surface, i.e. `_surface` plus
    the rectangle `_x`, `_y`, `w`, `h`, which is what makes a view share its
    parent's pixels. `new`, `from_bytes`, `edit`, `fill`, `view`, `clone`, and
    `bytes`.
  - *Drawing*: `fill_path`, `stroke_path`, `text`, `draw`, and `fill` check
    their arguments and hand the backend a command (see `command.lua`), with
    the paint resolved but nothing flattened or rasterized.
- **`lua/canvas/command.lua`** — the commands, one class per kind (`fill`,
  `stroke`, `text`, `image`, `paint`, `mask`), and `outline`, the shared way
  to turn one into closed polylines and a fill rule. The type checker does
  not narrow a command by its `kind`, so code that branches on it casts once
  per branch. A fill's curves are flattened after the transform; strokes,
  text, and images are straight lines from the start, built as polylines
  (`Path.stroke_polylines`, `font.rectangles`), so a transform only moves
  their points. The CPU backend draws every command through it; the GPU
  backend only the ones it has no faster way to draw.
- **`lua/canvas/backend/init.lua`** — the contract every backend implements
  (`canvas.Backend`, `canvas.Surface`, `canvas.Target`, and the FFI pointer
  types), and the dispatcher every operation (`surface`, `draw`, `read`,
  `write`, `edit`, `flush`) goes through. It picks the backend on first use (the GPU when its library is
  installed and works, else the CPU; `CANVAS_BACKEND=cpu|gpu` overrides) and
  runs each operation through `run`, which switches the process to the CPU
  for good when the GPU raises a failure (`gpu.is_failure`), and runs the
  operation again there. A surface made by a backend that is no longer
  active is made again, blank, in place, so views sharing it follow.
- **`lua/canvas/backend/gpu.lua`** / **`gpu_wgsl.lua`** — the GPU backend.
  `draw` makes no GPU call: it turns the command into a `canvas_gpu_cmd` whose
  coverage comes from its whole box (`paint`), its glyphs (`glyphs`), or its
  edges (`shape`), and `record` adds it to the batch. `drain` (on any read,
  write, `edit`, or `flush`, or when the batch is full) draws the whole batch
  in a few passes, however many commands it holds, so the GPU always has
  many threads to run:
  - each command gets a region of the accumulation buffer, the size of its
    bounding box, and the buffer is cleared once;
  - `deposit_main`: one thread per edge of every command at once, adding
    fixed-point area with integer atomics, as `raster.lua` deposits;
  - `scan_narrow_main` / `scan_main`: every command's rows at once, turned
    from cells into coverage, in place. A command up to 256 pixels wide gets
    one thread per row. A wider one gets a workgroup of 64 threads per row:
    the row goes through shared memory in blocks of 512 cells, loaded and
    stored with threads on adjacent cells, because the GPU fetches adjacent
    cells together; in the block, each thread sums its own 8 cells, those
    totals become running totals, and each thread walks its cells again from
    its total. `drain` numbers the narrow commands' rows first and uploads
    the commands in row order, which is what each row searches for its
    command. Dispatches wrap into a second dimension past 65,535 workgroups;
  - `glyphs_main`: for text that is not transformed (and whose glyphs fit 32
    bits), one pass per font covers every text command in it: a workgroup per
    16x16 tile of a command's box that glyphs reach, and one thread per pixel
    summing the area of the set glyph cells over it, from each font's
    bitmaps, uploaded once. `glyphs` lists each tile with the range of the
    command's glyphs that reach it, so a pixel loops over a few glyphs rather
    than the whole string. Other text goes through `command.outline`;
  - `composite_main` / `mask_main`: per run of commands into one target, one
    thread per pixel (per word of a mask) applying every command listed for
    its 16x16 tile, in order, with the CPU backend's blend formulas.
  Its output matches the CPU's within one level per channel. Keep the
  shader's `Cmd`, `Run`, and `Batch` structs and the `canvas_gpu_*` ones in
  the same order. Each drain runs between `begin` (push error scopes)
  and `settle` (pop them; fail on a caught error), and nothing is submitted
  after a caught error, because wgpu-native panics, ending Neovim, when
  submitted work uses an invalid object. Only the functions whose calls can
  call back (`settle`, `wait`, `finish`, `mapped`, and `init` with its `pump`) run with
  the JIT off: LuaJIT ends the process ("bad callback") when C calls back into
  Lua from a call compiled code made, and wgpu-native requires callbacks (a
  readback or an error without one panics). The scopes are what keep errors
  from calling back from any other call. A wait (`wait`, for a readback or
  `flush`) polls without blocking and naps 50 µs between polls, because
  wgpu-native's blocking poll oversleeps by about a millisecond on macOS. It
  ends on the callback that reports the work done (the readback's map, or
  `wgpuQueueOnSubmittedWorkDone` for `flush`), never on the poll saying the
  queue is empty, which Mesa's Vulkan driver says before the GPU finishes.
  It fails after five seconds, so a GPU that stops answering hands over to
  the CPU instead of hanging Neovim. Windows has no sleep that short, so
  there each poll blocks, without the deadline.
- **`lua/canvas/backend/cpu/init.lua`** — the CPU backend and the reference
  for every other: surfaces (FFI byte arrays, `rgba8` for images and `a8` for
  masks), `read`, `write`, `edit`, a no-op `flush`, and `draw`, which turns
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
- **`lua/canvas/mask.lua`** — clip masks: an `a8` surface on the backend,
  built by filling paths, passed to drawing calls as `clip`.
- **`lua/canvas/backend/cpu/raster.lua`** — the CPU backend's scanline
  rasterizer, geometry only: the exact-area coverage of
  closed polylines, returned as runs, i.e., parallel FFI arrays of row, first
  and last pixel, and coverage. It never sees an image or a color, and it
  never calls out, so its loop compiles apart from the blending. A scan takes
  the reusable scratch and runs, and a caller hands the runs back with
  `release` once read, so a nested or failed scan allocates its own rather
  than trampling another's.
- **`lua/canvas/path.lua`** — path building, with checked public builders over
  unchecked `_move`/`_line`/`_quad`/`_cubic`/`_close`/`_elliptic_arc` that the
  library's own code uses; curve flattening (Wang's formula, 1/32 px
  `tolerance`); the fill rule and its option; and stroking, which turns a
  path into closed pieces whose nonzero fill is its stroke, as polylines
  (`stroke_polylines`) or, through `from_polylines`, as a path
  (`Path:stroke`).
- **`lua/canvas/transform.lua`** — 2D affine transforms, the validator for a
  drawing call's `transform`, and `_max_scale`, which stroking uses.
- **`lua/canvas/font.lua`** / **`font8x8.lua`** — the `Font` class: the
  default font, the BDF parser, UTF-8 decoding, the text options, and the
  single layout pass that `font:measure` uses and `place` turns into each
  glyph's corner in target pixels. `rectangles` (and through it `font:path`)
  builds the glyphs' rectangles from `place`, and the GPU backend places its
  glyphs by it, so both put every glyph in the same spot. The glyph data.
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
- **`lua/canvas/wgpu.lua`** — downloads the
  pinned wgpu-native release's shared library for this host with `curl`,
  extracts it with `unzip` or `tar`, and caches it per version
  under `stdpath('data')`. `ASSETS` pins each zip's SHA-256, but nothing
  checks it yet (a TODO in `download`). It is the one module that needs
  Neovim, and it reports failures as `nil, reason`, because the caller falls
  back to the CPU. Bumping the pin means updating
  `VERSION` and every digest from the release's assets.
- **`lua/canvas/wgpu_cdef.lua`** — the ~30 wgpu-native functions and their
  structs that a compute backend uses, copied verbatim from the pinned
  release's `webgpu.h` and `wgpu.h`; re-copy them when the pin changes. LuaJIT
  cannot create a callback that takes a struct by value, so each callback is
  declared again as `canvas_wgpu_*` with its `WGPUStringView` message split
  the way the platform's calling convention passes it, and `message` turns
  those arguments back into a string. Code that calls wgpu must follow the
  rules in `lua/canvas/backend/gpu.lua`'s module comment (error scopes
  around every operation, callbacks only in `AllowProcessEvents` mode, and
  the JIT off only around calls that can call back). `spec/gpu_spec.lua`
  checks the whole binding on a real GPU.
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
- **`examples/canvas.lua`** — the animated Neovim demo. It draws each frame at
  the terminal's cell size and places it in its window with the vendored
  img.nvim, so it runs on every supported Neovim version.
- **`examples/minimap.lua`** — a code minimap of the current window's buffer. It
  lays the buffer out with the built-in font, colors runs by treesitter capture,
  and shades the lines in view with a gradient, caching the text layer so only
  the band and cursor line change on a scroll.

## Test environment

The whole suite is host-side. Nothing spawns a child Neovim, waits on autocmds,
or needs a graphics terminal. Every spec that checks exact pixels requires
`spec/support/cpu.lua`, which switches to the CPU backend, so it holds however
the spec runs, `--isolate case` included, whatever `CANVAS_BACKEND` says.

- `spec/gpu_spec.lua` draws each scene on both backends in one process,
  switching with `canvas.backend._use`, and requires the bytes to match
  within one level per channel. Its last case breaks the GPU with
  `canvas.backend._break` to check the fallback, which ends the GPU for the
  rest of the process. Without the wgpu-native library its cases are
  pending. CI has no GPU, so it installs the library and Mesa's lavapipe, a
  Vulkan driver that runs on the CPU, and fails before the suite runs when
  the GPU backend does not start.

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
  internally and rounds once on the way back, so `bytes` returns what
  `from_bytes` or `edit` wrote.
- FFI pointers are typed as `canvas.Ptr` (byte or integer arrays) or
  `canvas.Cells` (double arrays); cast allocations with `--[[@as ...]]`.
- `png.encode` never changes pixels.
- A paint is a color (table or hex string) or a gradient; `image.lua`
  resolves it into a `canvas.Painter`, and only a backend evaluates it. Only a backend
  writes pixels. Everything else, `png` included, goes through the public
  bulk calls: `edit`, `bytes`, and `from_bytes`. There are no per-pixel
  callbacks or `get`/`set`, because on a GPU each such call is a round trip.
- Specs read and write single pixels through `spec/support/pixel.lua`
  (`get`, `set`, `fill`), which works through `edit`.
- Every public call checks its arguments and options once, at its entry, and
  raises with its own name (`image:fill_path: ...`) at the caller's line, i.e.
  level 2 from the call itself or level 3 from a helper it calls. The code
  behind the entry trusts what was checked: internal callers use the unchecked
  variants (`Path.stroke_polylines`, `font.rectangles`, the `_`-prefixed
  builders) rather than re-checking.
- Option defaults live only in specs; code reads checked options directly
  rather than writing `opts.x or default`.
- Methods that build on their receiver mutate it and return it (`translate`,
  `line_to`); methods that return something new are named for the result
  (`inverse`, `transformed`, `clone`, `stroke`).
