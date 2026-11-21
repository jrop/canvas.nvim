--- The backend that draws for this process, chosen on first use: the GPU when
--- it can be set up, and otherwise the CPU. `CANVAS_BACKEND=cpu` forces the
--- CPU, and `CANVAS_BACKEND=gpu` requires the GPU, raising when it cannot be
--- set up. See `canvas.backend.cpu` for what a backend provides.
---
--- Every operation goes through here, so the choice can change while images
--- exist: when the GPU fails, the process switches to the CPU for good. A
--- surface made by a backend that is no longer active is made again, blank,
--- on the active one, in place, so every image and view sharing it follows.
--- Its pixels are lost, which costs the frame being drawn; the next frame
--- draws on the CPU.

local cpu = require 'canvas.backend.cpu'

local M = {}

--- A pointer into an FFI array of integers (bytes, or the raster's spans), as
--- the type checker should see it: indexable like a C array and movable by
--- pointer arithmetic. Neovim's `ffi` stubs model `cdata` as opaque, which
--- would flag every pixel access.
--- @class canvas.Ptr
--- @field [integer] integer
--- @operator add(integer): canvas.Ptr

--- The same for an FFI array of doubles.
--- @class canvas.Cells
--- @field [integer] number
--- @operator add(integer): canvas.Cells

--- What a backend stores pixels in, as each backend extends it.
--- @class canvas.Surface
--- @field w integer
--- @field h integer
--- @field format 'rgba8'|'a8' Four straight-alpha bytes per pixel, or one coverage byte.
--- @field backend? canvas.Backend The backend that made it, set here.

--- A rectangle of a surface that an operation works on. Images and views are
--- targets, and so are masks.
--- @class canvas.Target
--- @field _surface canvas.Surface
--- @field _x integer
--- @field _y integer
--- @field w integer
--- @field h integer

--- The operations every backend provides, with the meaning the CPU backend's
--- give them.
--- @class canvas.Backend
--- @field name 'cpu'|'gpu'
--- @field init? fun(): true?, string? Sets the GPU up; nil and why when it cannot be.
--- @field ready? boolean Whether `init` succeeded.
--- @field failed? string Why the GPU stopped, once it has.
--- @field is_failure? fun(v: any): boolean Whether an error is the GPU failing.
--- @field surface fun(w: integer, h: integer, format: 'rgba8'|'a8'): canvas.Surface
--- @field read fun(t: canvas.Target): string
--- @field write fun(t: canvas.Target, bytes: string)
--- @field edit fun(t: canvas.Target, fn: fun(data: canvas.Ptr, w: integer, h: integer, stride: integer))
--- @field draw fun(cmd: canvas.Command)
--- @field flush fun()

--- The backend in use, once chosen.
--- @type canvas.Backend?
local active

--- Why the GPU is not in use, when it is not.
--- @type string?
local reason

--- The GPU backend, set up, or nil and why it cannot be.
--- @return canvas.Backend?
--- @return string? why
local function gpu()
  local ok, loaded = pcall(require, 'canvas.backend.gpu')
  if not ok then return nil, tostring(loaded) end
  local mod = loaded --[[@as canvas.Backend]]
  if mod.failed then return nil, mod.failed end
  if mod.ready then return mod end
  local set, ready, why = pcall(mod.init --[[@as fun(): true?, string?]])
  if not set then return nil, tostring(ready) end
  if not ready then return nil, why end
  mod.ready = true
  return mod
end

--- @return canvas.Backend
local function current()
  if active then return active end
  local want = os.getenv 'CANVAS_BACKEND'
  if want == 'cpu' then
    active, reason = cpu, 'CANVAS_BACKEND=cpu'
    return active
  end
  local g, why = gpu()
  if g then
    active = g
  elseif want == 'gpu' then
    error('canvas: CANVAS_BACKEND=gpu, but ' .. tostring(why), 0)
  else
    active, reason = cpu, why
  end
  return active
end

--- Make `t`'s surface belong to the active backend, blank, if it does not.
--- @param t? canvas.Target
local function own(t)
  if not t then return end
  local s = t._surface
  local b = current()
  if s.backend == b then return end
  local fresh = b.surface(s.w, s.h, s.format)
  for k in pairs(s) do
    s[k] = nil
  end
  for k, v in pairs(fresh) do
    s[k] = v
  end
  s.backend = b
end

--- Run operation `op` of the active backend with `...`, once each target in
--- `targets` belongs to it. When the GPU fails, switch to the CPU for good and
--- run the operation there instead. Any other error, e.g. one an `edit`
--- function raises, passes through.
--- @param op string
--- @param targets canvas.Target[]
--- @return any
local function run(op, targets, ...)
  for _, t in ipairs(targets) do
    own(t)
  end
  local b = current()
  if b == cpu then
    return (cpu --[[@as table<string, function>]])[op](...)
  end
  local ok, result = pcall(b[op], ...)
  if ok then return result end
  if not (b.is_failure and b.is_failure(result)) then error(result, 0) end
  active, reason = cpu, tostring(result)
  return run(op, targets, ...)
end

--- @param w integer
--- @param h integer
--- @param format 'rgba8'|'a8'
--- @return canvas.Surface
function M.surface(w, h, format)
  local s = run('surface', {}, w, h, format)
  s.backend = current()
  return s
end

--- @param t canvas.Target
--- @return string
function M.read(t) return run('read', { t }, t) end

--- @param t canvas.Target
--- @param bytes string
function M.write(t, bytes) run('write', { t }, t, bytes) end

--- @param t canvas.Target
--- @param fn fun(data: canvas.Ptr, w: integer, h: integer, stride: integer)
function M.edit(t, fn) run('edit', { t }, t, fn) end

--- Draw a command, once its target, its clip, and the image it samples belong
--- to the active backend.
--- @param cmd canvas.Command
function M.draw(cmd)
  local targets = { cmd.target }
  -- Only drawing commands have these, and the others leave them nil.
  local d = cmd --[[@as canvas.DrawCommand]]
  if d.clip then targets[#targets + 1] = d.clip end
  if d.paint and d.paint.kind == 'image' then
    targets[#targets + 1] = (d.paint --[[@as canvas.ImagePaint]]).src
  end
  run('draw', targets, cmd)
end

function M.flush() run('flush', {}) end

--- The backend in use, `'cpu'` or `'gpu'`, and why the GPU is not, when it is
--- not.
--- @return 'cpu'|'gpu'
--- @return string?
function M.status()
  local b = current()
  return b.name, b == cpu and reason or nil
end

--- Make the GPU's next operation fail, as a reported error would. A test
--- hook for the fallback; it does nothing when the GPU was never set up.
--- @private
function M._break()
  local loaded = package.loaded['canvas.backend.gpu']
  if loaded then loaded._break() end
end

--- Switch this process to backend `name`. Images made before keep their size
--- but start over blank on it. Returns nil and why when the GPU cannot be set
--- up, leaving the backend as it was.
--- @private
--- @param name 'cpu'|'gpu'
--- @return true?
--- @return string? why
function M._use(name)
  if name == 'cpu' then
    active, reason = cpu, 'switched to the CPU'
    return true
  end
  local g, why = gpu()
  if not g then return nil, why end
  active, reason = g, nil
  return true
end

return M
