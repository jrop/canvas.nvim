# canvas.nvim - Agent Development Guide

## Project

A pure-Lua RGBA pixel buffer and PNG encoder for LuaJIT:

- **`lua/canvas.lua`** is the RGBA buffer, drawing primitives, palette/dither
  quantization for opaque frames, bitmap text, and PNG encoding (CRC32, Adler32,
  fixed-Huffman DEFLATE).
- **`lua/canvas/color.lua`** supplies `Color.rgb`, `Color.hsv`, and color mixing.
- **`lua/canvas/font.lua`** is the default 8x8 ASCII bitmap font data.
- **`lua/canvas/math.lua`** supplies `Vec3`, `Matrix3`, and `Camera`.

The library modules do not call the Neovim API. They target the LuaJIT runtime
that Neovim embeds and use its `bit` library; no Neovim version is required by
the modules themselves.

The repository is a standalone library, not a plugin; it is meant to be
vendored. The library does not depend on an image backend or on the Neovim API;
the example uses Neovim's built-in `vim.ui.img` for display.

## Commands

All tasks use `mise`:

- `mise run fmt` — format with stylua
- `mise run fmt:check` — check formatting
- `mise run lint` — type-check with `emmylua_check` (warnings are errors)
- `mise run test` — run busted on Neovim's LuaJIT (0.12.5); no image backend or
  terminal is needed
- `mise run test:coverage` — test with luacov
- `mise run ci` — `fmt:check` → `lint` → `test`

Run one spec directly after preparing the test dependencies:

```sh
mise run test:prepare
mise exec -- busted spec/canvas_spec.lua
```

## Architecture

- **`lua/canvas.lua`** — RGBA buffer, drawing, text, palette/dither quantization,
  and PNG encoding.
- **`lua/canvas/color.lua`** — `Color.rgb`, `Color.hsv`, and mixing.
- **`lua/canvas/font.lua`** — the default 8x8 ASCII bitmap font data.
- **`lua/canvas/math.lua`** — `Vec3`, `Matrix3`, `Camera`.
- **`spec/canvas_spec.lua`** — canvas drawing, PNG structure, palette and
  truecolor encoding, and file output.
- **`spec/canvas_font_spec.lua`** — `text`, `measure_text`, glyph orientation,
  scaling, spacing, newlines, alpha blending, fallback, and font coverage.
- **`spec/canvas_math_spec.lua`** — vectors, matrices, and the camera.
- **`examples/canvas.lua`** — a Neovim demo that renders an animated 3D mark and
  displays frames through `vim.ui.img`. It is excluded from the linter because
  it uses Neovim APIs and the linter has no Neovim type stubs; stylua still
  formats it.
- **`library/busted`** — a git submodule of LuaCATS/busted, providing busted type
  stubs for the Lua language server (stylua-ignored). Initialize it after cloning
  with `git submodule update --init --recursive`.

## Test environment

The whole suite is host-side. Nothing spawns a child Neovim, waits on autocmds,
or needs a graphics terminal. The PNG tests decode the bytes the encoder
produced, so a malformed stream fails here rather than silently painting
nothing. The text and math tests build their own fixtures and do not load any
downstream consumer.

`spec/canvas_spec.lua` writes one PNG through `save` using `os.tmpname()`, then
reads it back and removes it.

## Conventions

- LuaJIT; do **not** use goto.
- Stylua: single quotes, no call parentheses for simple statements, 2-space
  indent, 100-column width, sorted requires.
- Keep the package boundary: library modules must not reference `vim` or load
  anything from `examples/`. The example may use Neovim APIs (`vim.ui.img`) but
  must consume only the public canvas API and must not reach into library
  internals.
- Channels are 0..255 and alpha is straight coverage. `fade` scales alpha and
  `dim` scales color. `png()` emits RGBA whenever a pixel is translucent and
  keeps the palette path only for fully opaque frames.
- Canvas text uses the 8x8 `Canvas.Font` default; `text` and `measure_text` take
  the same `TextOpts`, and glyphs are addressed by byte code.
- Scenes receive a canvas instance and draw into it; they do not load modules
  themselves.
