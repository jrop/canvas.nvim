--- The GPU backend: surfaces in GPU storage buffers, covered and blended by
--- the compute shader in `canvas.backend.gpu_wgsl`, through wgpu-native.
---
--- It provides the CPU backend's operations with the same meaning (see
--- `canvas.backend.cpu`), and its output matches the CPU's to within one level
--- per channel: coverage is summed in fixed point and blended in 32-bit floats,
--- where the CPU uses doubles.
---
--- Every failure raises a value that `is_failure` recognizes, and after the
--- first one the backend refuses all work. `canvas.backend` catches those and
--- switches the process to the CPU, so a GPU problem costs a frame, not the
--- caller's program. Three rules keep that true:
---
--- 1. Each operation's calls run between `begin`, which pushes error scopes,
---    and `settle`, which pops them, and nothing is submitted when a scope
---    caught an error. wgpu-native treats submitting work that uses an invalid
---    object as fatal: it panics, which would end Neovim, and no fallback can
---    catch that.
--- 2. Callbacks are created with `CallbackMode_AllowProcessEvents`, so they
---    fire only inside calls made from this thread. A LuaJIT callback called
---    from another thread crashes.
--- 3. Only the functions that make a call which can call back run with the
---    JIT off: `settle`, `wait`, `mapped`, and `init` with its `pump`. LuaJIT ends the
---    process ("bad callback") when C calls back into Lua from a call that
---    compiled code made, and wgpu-native has no way around callbacks: a
---    readback or an error without one panics. Error scopes are what confine
---    the callbacks to those functions. An error inside a scope is held for
---    `settle` instead of being reported, through the uncaptured-error
---    callback, by whichever call caused it, so every other call may be
---    compiled.

local C = require 'canvas.wgpu_cdef'
local WGSL = require 'canvas.backend.gpu_wgsl'
local command = require 'canvas.command'
local ffi = require 'ffi'
local font = require 'canvas.font'
local wgpu = require 'canvas.wgpu'

local M = { name = 'gpu' }

-- These mirror the shader's `Cmd`, `Run`, and `Batch` structs field for field;
-- see `canvas.backend.gpu_wgsl` for what each field means.
ffi.cdef [[
typedef struct canvas_gpu_cmd {
  uint32_t bx0, by0, bx1, by1;
  uint32_t acc, cw, row, rows;
  uint32_t full;
  uint32_t rule, mode, paint;
  float opacity, cr, cg, cb, ca;
  uint32_t inv; float ma, mb, mc, md, me, mf;
  uint32_t gkind, lut; float gx, gy, gdx, gdy, gr;
  uint32_t sx, sy, sw, sh, sstride, nearest;
  float x0, y0, stepx, stepy;
  uint32_t clip;
  float gscale;
} canvas_gpu_cmd;
typedef struct canvas_gpu_run {
  uint32_t tx, ty, tw, th, stride;
  uint32_t ox, oy, tiles_x, tiles_y, tiles;
  uint32_t cstride;
  uint32_t pad[5];
} canvas_gpu_run;
typedef struct canvas_gpu_batch {
  uint32_t cmds, rows, edges, narrow, ordered;
  uint32_t pad[3];
} canvas_gpu_batch;
]]

--- A new C struct or array, typed `any` for the type checker, which cannot see
--- the fields of a type declared through `ffi.cdef`.
--- @param ct string
--- @param ... any `ffi.new`'s other arguments: a count, initial values.
--- @return any
local function new(ct, ...)
  -- An explicit nil is an initializer ffi.new cannot convert.
  if ... == nil then return ffi.new(ct) end
  return ffi.new(ct, ...)
end

local MODES = { over = 0, add = 1, replace = 2 }
local STORAGE = C.BufferUsage_Storage + C.BufferUsage_CopySrc + C.BufferUsage_CopyDst
local GROUP = 64
-- The widest command whose rows `scan_narrow_main` scans, one thread a row.
-- Wider ones take a workgroup a row, which costs barriers a narrow row does
-- not repay: rows of a typical 100-pixel circle ran a third slower that way,
-- and 2000-pixel rows a sixth faster.
local NARROW = 256
-- The most workgroups a dispatch may have along one dimension (WebGPU's
-- default `maxComputeWorkgroupsPerDimension`).
local WRAP = 65535

--------------------------------------------------------------------------------
-- Failures
--------------------------------------------------------------------------------

--- What the backend raises when the GPU fails, so `canvas.backend` can tell it
--- from an error in the caller's own code, e.g. inside an `edit` function.
--- @class canvas.gpu.Failure
--- @field message string
local Failure = {}
Failure.__tostring = function(f) return f.message end

--- @param v any
--- @return boolean
function M.is_failure(v) return getmetatable(v) == Failure end

--- Why the backend stopped, or nil while it works.
--- @type string?
M.failed = nil

--- Stop the backend for good and raise.
--- @param message string
local function fail(message)
  M.failed = M.failed or ('canvas.gpu: ' .. message)
  error(setmetatable({ message = M.failed }, Failure), 0)
end

--------------------------------------------------------------------------------
-- Device
--------------------------------------------------------------------------------

-- The library, and the objects that live as long as the process. Typed `any`,
-- because the type checker cannot see into an FFI namespace or handle.
local lib = nil --- @type any
local instance = nil --- @type any
local device = nil --- @type any
local queue = nil --- @type any
-- Each pass's pipeline and the layout of its bindings, by entry point. Typed
-- `any` for the same reason.
local pipelines = {} --- @type table<string, any>
local layouts = {} --- @type table<string, any>

-- What the callbacks report.
local got = {}

--- A Lua function as the C callback type `real`, through the message-splitting
--- type `split` of `canvas.wgpu_cdef`.
--- @param split string
--- @param real string
--- @param fn function
--- @return any
local function callback(split, real, fn) return ffi.cast(real, ffi.cast(split, fn)) end

local on_adapter, on_device, on_error, on_map, on_done, on_pop

--- Create the callbacks once. LuaJIT has a fixed number of callback slots and
--- never frees one by itself.
local function callbacks()
  if on_adapter then return end
  on_adapter = callback(
    'canvas_wgpu_RequestAdapterCallback',
    'WGPURequestAdapterCallback',
    function(status, adapter, a, b)
      got.adapter, got.adapter_status, got.adapter_message = adapter, status, C.message(a, b)
    end
  )
  on_device = callback(
    'canvas_wgpu_RequestDeviceCallback',
    'WGPURequestDeviceCallback',
    function(status, dev, a, b)
      got.device, got.device_status, got.device_message = dev, status, C.message(a, b)
    end
  )
  on_error = callback(
    'canvas_wgpu_UncapturedErrorCallback',
    'WGPUUncapturedErrorCallback',
    function(_, kind, a, b) got.error = got.error or ('%d: %s'):format(kind, C.message(a, b)) end
  )
  on_map = callback('canvas_wgpu_BufferMapCallback', 'WGPUBufferMapCallback', function(status, a, b)
    got.map_status, got.map_message = status, C.message(a, b)
  end)
  on_done = callback(
    'canvas_wgpu_QueueWorkDoneCallback',
    'WGPUQueueWorkDoneCallback',
    function(status, a, b)
      got.done_status, got.done_message = status, C.message(a, b)
    end
  )
  on_pop = callback(
    'canvas_wgpu_PopErrorScopeCallback',
    'WGPUPopErrorScopeCallback',
    function(status, kind, a, b)
      got.popped = got.popped + 1
      if status ~= C.PopErrorScopeStatus_Success or kind ~= C.ErrorType_NoError then
        got.caught = got.caught or C.message(a, b)
      end
    end
  )
end

--- Raise if the device has reported an error since the last check. See rule 1
--- in the module comment.
--- @param what string
local function check(what)
  if got.error then fail(('%s: %s'):format(what, got.error)) end
end

--- Raise, before any work, if the backend has stopped or the device has
--- reported an error.
local function guard()
  if M.failed then fail 'stopped' end
  check 'starting work'
end

--- Make the next operation really fail: it issues an upload past the end of
--- a buffer inside its error scope, which the device rejects. A test hook: it
--- is how the specs check that a failing GPU hands over to the CPU, through
--- the same scope and `settle` a real error takes.
--- @private
function M._break() got.sabotage = true end

-- How long any wait on the GPU, for the device or for its work, may take
-- before it gives up: far longer than any frame takes.
local DEADLINE_NS = 5e9

--- Process events until `ready()` holds, or fail after five seconds: the wait
--- for the adapter and the device, which `init` requests once. Callbacks fire
--- inside the polls, so the JIT stays off here; see rule 3. Waits for the
--- GPU's work do not come here; see `wait`.
--- @param ready fun(): boolean
--- @param what string
local function pump(ready, what)
  local start = vim.uv.hrtime()
  while not ready() do
    lib.wgpuInstanceProcessEvents(instance)
    check(what)
    if vim.uv.hrtime() - start > DEADLINE_NS then fail('timed out waiting for ' .. what) end
    vim.uv.sleep(1)
  end
end
jit.off(pump)

--- The latest submission, which a blocking poll waits for, on Windows.
local last = new 'WGPUSubmissionIndex[1]'
local submitted = false

--- Submit one command buffer.
--- @param commands any `WGPUCommandBuffer[1]`
local function submit(commands)
  last[0], submitted = lib.wgpuQueueSubmitForIndex(queue, 1, commands), true
end

-- A sleep shorter than a millisecond, for `wait`: the C library's `usleep`,
-- under a private name, as `canvas.zlib` declares its functions, so that
-- another module's declaration of it cannot clash. Windows has none.
local nap = nil --- @type fun(us: integer)?
if jit.os ~= 'Windows' then
  ffi.cdef 'int canvas_gpu_usleep(unsigned int usec) __asm__("usleep");'
  nap = ffi.C.canvas_gpu_usleep
end
-- How long a wait naps between polls.
local NAP_US = 50

--- Poll the device and run the callbacks it completed until `ready()` holds:
--- the callback that reports the caller's work done has fired.
---
--- It polls without blocking, napping between polls. wgpu-native's blocking
--- poll oversleeps on macOS: a frame of one tiny fill took 1.6 ms with it,
--- 1.3 ms of that waiting for a GPU that was done in about 0.35 ms, and
--- 0.41 ms with 50 µs naps, at half the CPU time. The poll's own answer, that
--- the queue is empty, is no sign the work is done: Mesa's Vulkan driver on
--- Linux gives it before the GPU finishes, and the readback then held
--- pixels not yet drawn. So the wait ends on a callback instead. Napping
--- also lets the wait give up, so a GPU that stops answering fails over to
--- the CPU after five seconds instead of hanging Neovim. Windows has no
--- shorter sleep than a millisecond, so there each poll blocks until the
--- latest submission is done, with no deadline. The callbacks fire inside
--- these calls, so the JIT stays off here; see rule 3.
--- @param ready fun(): boolean
--- @param what string
local function wait(ready, what)
  local deadline = vim.uv.hrtime() + DEADLINE_NS
  while true do
    if nap then
      lib.wgpuDevicePoll(device, 0, nil)
    else
      lib.wgpuDevicePoll(device, 1, last)
    end
    lib.wgpuInstanceProcessEvents(instance)
    check(what)
    if ready() then return end
    if vim.uv.hrtime() > deadline then fail('timed out waiting for ' .. what) end
    if nap then nap(NAP_US) end
  end
end
jit.off(wait)

-- Bound in place of a gradient table, a source image, or a mask that a fill
-- does not use, because the shader's layout always has all of them. Made by
-- `init`.
local dummy = nil --- @type any

-- The scopes `begin` pushes, innermost last: each catches one kind of error.
-- wgpu-native 29 panics on the third filter, `Internal`, which its header
-- declares, so an internal error, e.g. a driver failing to translate the
-- shader, still reaches the uncaptured-error callback from the call that
-- caused it.
local SCOPES = { C.ErrorFilter_OutOfMemory, C.ErrorFilter_Validation }

--- Start an operation: from here until `settle`, an error is held by a scope
--- rather than reported through a callback. See rule 3.
local function begin()
  for _, filter in ipairs(SCOPES) do
    lib.wgpuDevicePushErrorScope(device, filter)
  end
  if got.sabotage then
    got.sabotage = nil
    -- See `_break`: the dummy buffer holds 256 bytes, so this write is out of
    -- bounds.
    lib.wgpuQueueWriteBuffer(queue, dummy, 1024, new 'uint32_t[1]', 4)
  end
end

--- End an operation: pop the scopes `begin` pushed, and fail if any caught an
--- error, so nothing invalid is ever submitted. The scopes report through
--- callbacks, so the JIT stays off here.
--- @param what string
local function settle(what)
  got.popped, got.caught = 0, nil
  for _ = 1, #SCOPES do
    lib.wgpuDevicePopErrorScope(device, {
      mode = C.CallbackMode_AllowProcessEvents,
      callback = on_pop,
    })
  end
  -- wgpu-native reports a scope from inside the pop; one pass of events
  -- covers an implementation that waits for it.
  if got.popped < #SCOPES then lib.wgpuInstanceProcessEvents(instance) end
  if got.popped < #SCOPES then fail(what .. ': the error scopes did not report') end
  if got.caught then fail(('%s: %s'):format(what, got.caught)) end
end
jit.off(settle)

--- The pinned release's version as `wgpuGetVersion` reports it.
--- @return integer
local function pinned_version()
  local v = 0
  for part in wgpu.VERSION:gmatch '%d+' do
    v = v * 256 + (tonumber(part) or 0)
  end
  return v
end

--- A GPU buffer of `size` bytes, released when the returned handle is
--- collected.
--- @param size integer
--- @param usage integer
--- @return any
local function buffer(size, usage)
  local desc = new 'WGPUBufferDescriptor'
  desc.usage = usage
  desc.size = size
  local b = lib.wgpuDeviceCreateBuffer(device, desc)
  if b == nil then fail 'creating a buffer returned NULL' end
  return ffi.gc(b, lib.wgpuBufferRelease)
end

--- A reusable buffer that grows to fit, for what each batch or readback
--- uploads or copies.
--- @class canvas.gpu.Scratch
--- @field buf any
--- @field size integer
--- @field used integer The bytes the last `fit` asked for, which bindings span.
--- @field usage integer

--- @param usage integer
--- @return canvas.gpu.Scratch
local function scratch(usage) return { buf = nil, size = 0, used = 0, usage = usage } end

--- `s`, grown to hold at least `size` bytes, of which `size` are in use.
--- Growing drops the old contents.
--- @param s canvas.gpu.Scratch
--- @param size integer
--- @return any
local function fit(s, size)
  s.used = size
  if s.size < size then
    s.size = math.max(size, s.size * 2, 256)
    s.buf = buffer(s.size, s.usage)
  end
  return s.buf
end

local staging = scratch(C.BufferUsage_MapRead + C.BufferUsage_CopyDst)

--- Open the device and build the pipelines. Returns nil and why when there is
--- no usable GPU, e.g. the pinned library is not installed. Never downloads.
--- @return true?
--- @return string? reason
function M.init()
  local path = wgpu.path()
  if not path or not vim.uv.fs_stat(path) then
    return nil, "wgpu-native is not installed; require('canvas.wgpu').download() installs it"
  end
  lib = ffi.load(path)
  if lib.wgpuGetVersion() ~= pinned_version() then
    return nil, ('%s is not wgpu-native %s'):format(path, wgpu.VERSION)
  end
  callbacks()

  instance = lib.wgpuCreateInstance(nil)
  if instance == nil then return nil, 'wgpuCreateInstance returned NULL' end
  lib.wgpuInstanceRequestAdapter(instance, nil, {
    mode = C.CallbackMode_AllowProcessEvents,
    callback = on_adapter,
  })
  pump(function() return got.adapter_status ~= nil end, 'an adapter')
  if got.adapter_status ~= C.RequestAdapterStatus_Success then
    return nil, 'no GPU adapter: ' .. got.adapter_message
  end

  local desc = new 'WGPUDeviceDescriptor'
  desc.uncapturedErrorCallbackInfo.callback = on_error
  lib.wgpuAdapterRequestDevice(got.adapter, desc, {
    mode = C.CallbackMode_AllowProcessEvents,
    callback = on_device,
  })
  pump(function() return got.device_status ~= nil end, 'a device')
  if got.device_status ~= C.RequestDeviceStatus_Success then
    return nil, 'no GPU device: ' .. got.device_message
  end
  device = got.device
  queue = lib.wgpuDeviceGetQueue(device)

  local source = new 'WGPUShaderSourceWGSL'
  source.chain.sType = C.SType_ShaderSourceWGSL
  source.code = new('WGPUStringView', { WGSL, #WGSL })
  local module_desc = new 'WGPUShaderModuleDescriptor'
  module_desc.nextInChain = ffi.cast('WGPUChainedStruct *', source)
  local module = lib.wgpuDeviceCreateShaderModule(device, module_desc)
  check 'compiling the shader'

  --- @param entry string
  --- @return any pipeline
  --- @return any layout
  local function pipeline(entry)
    local pdesc = new 'WGPUComputePipelineDescriptor'
    pdesc.compute.module = module
    pdesc.compute.entryPoint = new('WGPUStringView', { entry, #entry })
    local pipe = lib.wgpuDeviceCreateComputePipeline(device, pdesc)
    check('creating the ' .. entry .. ' pipeline')
    -- Each entry point's layout holds only the bindings it uses.
    return pipe, lib.wgpuComputePipelineGetBindGroupLayout(pipe, 0)
  end
  for _, entry in ipairs {
    'deposit_main',
    'scan_narrow_main',
    'scan_main',
    'glyphs_main',
    'composite_main',
    'mask_main',
  } do
    pipelines[entry], layouts[entry] = pipeline(entry)
  end
  lib.wgpuShaderModuleRelease(module)

  dummy = buffer(256, STORAGE)
  return true
end
-- It requests the adapter and the device, which report through callbacks.
jit.off(M.init)

--------------------------------------------------------------------------------
-- Surfaces
--------------------------------------------------------------------------------

--- A storage buffer of packed pixels: four bytes each for an image, one byte
--- each for a mask, its rows padded to whole words.
--- @class canvas.gpu.Surface: canvas.Surface
--- @field buffer any
--- @field stride integer Bytes from one row to the next.
--- @field size integer

--- @param w integer
--- @param h integer
--- @param format 'rgba8'|'a8'
--- @return canvas.gpu.Surface
function M.surface(w, h, format)
  guard()
  local stride = format == 'rgba8' and w * 4 or math.ceil(w / 4) * 4
  local size = math.max(4, stride * h)
  begin()
  -- WebGPU zero-fills new buffers, i.e. transparent black or no coverage.
  local b = buffer(size, STORAGE)
  settle 'creating a surface'
  return { w = w, h = h, format = format, buffer = b, stride = stride, size = size }
end

--- Wait until every submission so far has finished on the GPU. The queue
--- reports that through a callback, so the JIT stays off here.
local function finish()
  got.done_status = nil
  lib.wgpuQueueOnSubmittedWorkDone(queue, {
    mode = C.CallbackMode_AllowProcessEvents,
    callback = on_done,
  })
  wait(function() return got.done_status ~= nil end, 'submitted work')
  if got.done_status ~= C.QueueWorkDoneStatus_Success then
    fail('waiting for submitted work failed: ' .. tostring(got.done_message))
  end
end
jit.off(finish)

--- Map `stage` for reading once the latest submission, which fills it, has
--- finished, and copy its first `size` bytes out. The map reports through a
--- callback, so the JIT stays off here.
--- @param stage any
--- @param size integer
--- @return canvas.Ptr
local function mapped(stage, size)
  got.map_status = nil
  lib.wgpuBufferMapAsync(stage, C.MapMode_Read, 0, size, {
    mode = C.CallbackMode_AllowProcessEvents,
    callback = on_map,
  })
  wait(function() return got.map_status ~= nil end, 'a readback')
  if got.map_status ~= C.MapAsyncStatus_Success then
    fail('mapping a readback failed: ' .. tostring(got.map_message))
  end
  local out = ffi.new('uint8_t[?]', size) --[[@as canvas.Ptr]]
  ffi.copy(out, lib.wgpuBufferGetConstMappedRange(stage, 0, size), size)
  lib.wgpuBufferUnmap(stage)
  return out
end
jit.off(mapped)

--- Copy a surface's bytes back from the GPU, waiting for pending work.
--- @param s canvas.gpu.Surface
--- @return canvas.Ptr
local function download(s)
  begin()
  local stage = fit(staging, s.size)
  local encoder = lib.wgpuDeviceCreateCommandEncoder(device, nil)
  lib.wgpuCommandEncoderCopyBufferToBuffer(encoder, s.buffer, 0, stage, 0, s.size)
  local commands = new('WGPUCommandBuffer[1]', { lib.wgpuCommandEncoderFinish(encoder, nil) })
  settle 'recording a readback'
  submit(commands)
  lib.wgpuCommandBufferRelease(commands[0])
  lib.wgpuCommandEncoderRelease(encoder)
  return mapped(stage, s.size)
end

--- Upload `rows` rows of `row` bytes each from `p`, `stride` bytes apart, into
--- the surface starting at byte `offset`, its own rows `s.stride` apart.
--- @param s canvas.gpu.Surface
--- @param offset integer
--- @param p canvas.Ptr
--- @param stride integer
--- @param row integer
--- @param rows integer
local function upload(s, offset, p, stride, row, rows)
  if row == s.stride and stride == row then
    lib.wgpuQueueWriteBuffer(queue, s.buffer, offset, p, row * rows)
  else
    for y = 0, rows - 1 do
      lib.wgpuQueueWriteBuffer(queue, s.buffer, offset + y * s.stride, p + y * stride, row)
    end
  end
end

-- Submits the commands recorded so far; defined with them, below. Every read and
-- write drains first, so it sees every fill called before it.
--- @type fun()
local drain

--- @param t canvas.Target
--- @return string
function M.read(t)
  guard()
  drain()
  local s = t._surface --[[@as canvas.gpu.Surface]]
  local data = download(s)
  local row = t.w * 4
  local first = data + t._y * s.stride + t._x * 4
  if row == s.stride then return ffi.string(first, row * t.h) end
  local rows = {}
  for y = 0, t.h - 1 do
    rows[y + 1] = ffi.string(first + y * s.stride, row)
  end
  return table.concat(rows)
end

--- @param t canvas.Target
--- @param bytes string
function M.write(t, bytes)
  guard()
  local s = t._surface --[[@as canvas.gpu.Surface]]
  local row = t.w * 4
  local p = ffi.cast('const uint8_t *', bytes) --[[@as canvas.Ptr]]
  drain()
  begin()
  upload(s, t._y * s.stride + t._x * 4, p, row, row, t.h)
  settle 'uploading pixels'
end

--- Read the surface back, let `fn` change the target's pixels in place, and
--- upload the rows it could have changed.
--- @param t canvas.Target
--- @param fn fun(data: canvas.Ptr, w: integer, h: integer, stride: integer)
function M.edit(t, fn)
  guard()
  drain()
  local s = t._surface --[[@as canvas.gpu.Surface]]
  local data = download(s)
  local first = data + t._y * s.stride
  fn(first + t._x * 4, t.w, t.h, s.stride)
  begin()
  upload(s, t._y * s.stride, first, s.stride, s.stride, t.h)
  settle 'uploading pixels'
end

--- Submit the commands recorded so far, and wait for them. Reads do both by
--- themselves; this is for a caller who wants the GPU idle, e.g. at the end
--- of a frame, before timing something else.
function M.flush()
  guard()
  drain()
  if submitted then finish() end
end

--------------------------------------------------------------------------------
-- Drawing
--------------------------------------------------------------------------------

-- A command makes no GPU call. It is recorded into the batch below, and
-- `drain` draws the whole batch in a few passes, whatever the number of
-- commands: one deposit pass over every command's edges, one scan pass over
-- every command's rows, one glyphs pass per font over every text command's
-- tiles, and one composite pass per run of commands drawing into the same
-- target. Each wgpu call costs far more than
-- the Lua that records a command, and every pass gives the GPU work for many
-- threads at once: a pass per command left it mostly idle, e.g. ten threads
-- walking a 600-pixel row each for a line of text.

-- `or 0` only for the type checker: the structs are declared above.
local CMD = ffi.sizeof 'canvas_gpu_cmd' or 0
local RUN = ffi.sizeof 'canvas_gpu_run' or 0
local BATCH = ffi.sizeof 'canvas_gpu_batch' or 0
-- Uniform bindings must start at a multiple of 256 bytes (WebGPU's default
-- `minUniformBufferOffsetAlignment`), so each run's parameters take a slot.
local SLOT = 256
local TILE = 16
-- A batch drains by itself at any of these sizes, so a caller that never
-- reads still has its work done, in bounded memory. Glyphs need no limit of
-- their own: a command's glyphs come from a string the caller already holds.
local MAX_CMDS = 256
local MAX_EDGES = 1048576
local MAX_CELLS = 16777216

-- The buffers each batch fills. Each binding spans the bytes the batch put
-- in its buffer, not the whole buffer: growth by doubling can take a buffer
-- past the largest binding WebGPU allows (128 MiB by default).
local UNIFORM = C.BufferUsage_Uniform + C.BufferUsage_CopyDst
local cmds = scratch(STORAGE)
local segments = scratch(STORAGE)
local owners = scratch(STORAGE)
local row_order = scratch(STORAGE)
local luts = scratch(STORAGE)
local glyph_positions = scratch(STORAGE)
local glyph_tiles = scratch(STORAGE)
local ranges = scratch(STORAGE)
local tile_lists = scratch(STORAGE)
-- The accumulation cells: every command's region of a batch, cleared at the
-- start of each.
local accumulator = scratch(STORAGE)
local batch_uniform = scratch(UNIFORM)
local run_uniforms = scratch(UNIFORM)

--- An FFI array that grows by doubling, and how many of its elements are used.
--- @class canvas.gpu.Array
--- @field ct string The element type.
--- @field size integer Bytes per element.
--- @field data any
--- @field capacity integer
--- @field n integer

--- @param ct string
--- @return canvas.gpu.Array
local function array(ct)
  return { ct = ct, size = ffi.sizeof(ct) or 0, data = nil, capacity = 0, n = 0 }
end

--- `a`'s data, with room for `count` more elements.
--- @param a canvas.gpu.Array
--- @param count integer
--- @return any
local function grow(a, count)
  local need = a.n + count
  if need > a.capacity then
    local capacity = math.max(need, a.capacity * 2, 4096)
    local data = new(a.ct .. '[?]', capacity)
    if a.n > 0 then ffi.copy(data, a.data, a.n * a.size) end
    a.data, a.capacity = data, capacity
  end
  return a.data
end

--- One recorded command: its parameters for the shader, and the surfaces and
--- gradient table it reads or writes, kept alive until drained.
--- @class canvas.gpu.Entry
--- @field cmd any canvas_gpu_cmd
--- @field target canvas.Target
--- @field dst canvas.gpu.Surface
--- @field src? canvas.gpu.Surface
--- @field clip? canvas.gpu.Surface

--- One font's tiles in a batch.
--- @class canvas.gpu.FontTiles
--- @field font canvas.gpu.Font
--- @field tiles integer[]

--- The commands recorded since the last drain.
local batch = {
  entries = {}, --- @type canvas.gpu.Entry[]
  -- Every command's edges as `x0, y0, x1, y1`, and the index of the command
  -- each belongs to.
  edges = array 'float',
  owners = array 'uint32_t',
  -- Every text command's glyphs as `x, y, index, 0`.
  glyphs = array 'float',
  -- Each font the text commands use, in the order first used, with its
  -- tiles, see `glyphs`: one glyphs pass per font draws them.
  font_tiles = {}, --- @type canvas.gpu.FontTiles[]
  -- The gradient tables the commands read, once each, and their places.
  luts = {}, --- @type any[]
  lut_of = {}, --- @type table<canvas.Gradient, integer>
  -- The accumulation cells and scan rows the regions take so far.
  cells = 0,
  rows = 0,
}

--- Empty the batch, keeping the arrays' memory.
local function reset()
  batch.entries, batch.luts, batch.lut_of = {}, {}, {}
  batch.font_tiles = {}
  batch.edges.n, batch.owners.n, batch.glyphs.n = 0, 0, 0
  batch.cells, batch.rows = 0, 0
end

--- A font as the shader reads it: its glyphs' bitmaps as words, see
--- `glyphs_main`, and each glyph's place among them. Built once per font, and
--- uploaded by the first drain that draws with it.
--- @class canvas.gpu.Font
--- @field index table<canvas.Glyph, integer> From 0.
--- @field words integer[]
--- @field size integer Bytes.
--- @field buffer? any

--- The fonts seen so far, or false for one the shader cannot draw. Weak, so a
--- font no longer used can be collected with its buffer.
--- @type table<canvas.Font, canvas.gpu.Font|false>
local fonts = setmetatable({}, { __mode = 'k' })

--- `f` as the shader reads it, or nil when a glyph is wider than the 32 bits a
--- row word holds; such text is drawn as shapes.
--- @param f canvas.Font
--- @return canvas.gpu.Font?
local function font_of(f)
  local known = fonts[f]
  if known ~= nil then return known or nil end
  local list = {} --- @type canvas.Glyph[]
  for _, g in pairs(f.glyphs) do
    if g.w > 32 then
      fonts[f] = false
      return nil
    end
    list[#list + 1] = g
  end
  local words, index = {}, {} --- @type integer[], table<canvas.Glyph, integer>
  local rows = #list * 4
  for i, g in ipairs(list) do
    index[g] = i - 1
    local at = (i - 1) * 4
    words[at + 1], words[at + 2], words[at + 3], words[at + 4] = rows, g.w, g.h, 0
    for r = 1, g.h do
      words[rows + r] = g.rows[r] or 0
    end
    rows = rows + g.h
  end
  known = { index = index, words = words, size = math.max(16, rows * 4) }
  fonts[f] = known
  return known
end

--- Set the paint's fields of command `c` and of its entry `e`.
--- @param c any canvas_gpu_cmd
--- @param e canvas.gpu.Entry
--- @param painter canvas.Painter
local function set_paint(c, e, painter)
  if painter.kind == 'color' then
    local color = painter --[[@as canvas.ColorPaint]]
    c.paint = 0
    c.cr, c.cg, c.cb, c.ca = color.r, color.g, color.b, color.a
    return
  end
  local inverse = (painter --[[@as canvas.GradientPaint|canvas.ImagePaint]]).inverse
  if inverse then
    c.inv = 1
    c.ma, c.mb, c.mc, c.md, c.me, c.mf =
      inverse.a, inverse.b, inverse.c, inverse.d, inverse.e, inverse.f
  end
  if painter.kind == 'gradient' then
    local g = (painter --[[@as canvas.GradientPaint]]).gradient
    c.paint = 1
    c.gkind = g._kind == 'linear' and 0 or 1
    c.gx, c.gy, c.gdx, c.gdy, c.gr = g._x0, g._y0, g._dx, g._dy, g._r
    local at = batch.lut_of[g]
    if not at then
      batch.luts[#batch.luts + 1] = g._lut
      at = #batch.luts
      batch.lut_of[g] = at
    end
    -- In words: each table holds 256 packed colors.
    c.lut = (at - 1) * 256
    return
  end
  local image = painter --[[@as canvas.ImagePaint]]
  local src = image.src
  local s = src._surface --[[@as canvas.gpu.Surface]]
  c.paint = 2
  c.sx, c.sy, c.sw, c.sh, c.sstride = src._x, src._y, src.w, src.h, s.stride / 4
  c.nearest = image.nearest and 1 or 0
  c.x0, c.y0, c.stepx, c.stepy = image.x0, image.y0, image.step_x, image.step_y
  e.src = s
end

--- A new command over the pixels of target `t` that the span `x0..x1, y0..y1`
--- reaches, or nil when it reaches none.
--- @param t canvas.Target
--- @return any? cmd canvas_gpu_cmd, its box set.
local function boxed(t, x0, y0, x1, y1)
  local bx0, by0 = math.max(0, math.floor(x0)), math.max(0, math.floor(y0))
  local bx1, by1 = math.min(t.w, math.ceil(x1)), math.min(t.h, math.ceil(y1))
  if bx1 <= bx0 or by1 <= by0 then return nil end
  local c = new 'canvas_gpu_cmd'
  c.bx0, c.by0, c.bx1, c.by1 = bx0, by0, bx1, by1
  return c
end

--- Give command `c` a region of the accumulation buffer the size of its box,
--- whose rows the scans turn into coverage when `scanned`; a text command's
--- region is filled by `glyphs_main` instead.
--- @param c any canvas_gpu_cmd
--- @param scanned boolean
local function region(c, scanned)
  local w, h = c.bx1 - c.bx0, c.by1 - c.by0
  --- @cast w integer
  --- @cast h integer
  c.acc, c.cw = batch.cells, w + 2
  batch.cells = batch.cells + (w + 2) * h
  if scanned then
    c.rows = h
    batch.rows = batch.rows + h
  end
end

--- Add command `c`, its box and coverage set, to the batch, painted by
--- `painter` (none for a mask), and drain the batch once it is full.
--- @param t canvas.Target
--- @param c any canvas_gpu_cmd
--- @param painter? canvas.Painter
--- @param mode canvas.BlendMode
--- @param opacity number
--- @param clip? canvas.Target
local function record(t, c, painter, mode, opacity, clip)
  c.mode, c.opacity = MODES[mode], opacity
  --- @type canvas.gpu.Entry
  local e = {
    cmd = c,
    target = t,
    dst = t._surface --[[@as canvas.gpu.Surface]],
  }
  if painter then set_paint(c, e, painter) end
  if clip then
    c.clip = 1
    e.clip = clip._surface --[[@as canvas.gpu.Surface]]
  end
  local entries = batch.entries
  entries[#entries + 1] = e
  if #entries >= MAX_CMDS or batch.owners.n >= MAX_EDGES or batch.cells >= MAX_CELLS then
    drain()
  end
end

--- A command over target `t` covered by `polylines` under `rule`: its box,
--- its region, and its edges in the batch, owned by the next entry. Nil when
--- the polylines reach no pixel.
--- @param t canvas.Target
--- @param polylines canvas.Polyline[]
--- @param rule canvas.FillRule
--- @return any? cmd canvas_gpu_cmd
local function shape(t, polylines, rule)
  local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
  local count = 0
  for _, line in ipairs(polylines) do
    for i = 1, #line, 2 do
      local x, y = line[i], line[i + 1]
      minx, maxx = math.min(minx, x), math.max(maxx, x)
      miny, maxy = math.min(miny, y), math.max(maxy, y)
    end
    if #line >= 4 then count = count + math.floor(#line / 2) end
  end
  local c = boxed(t, minx, miny, maxx, maxy)
  if not c then return nil end
  region(c, true)
  c.rule = rule == 'evenodd' and 1 or 0

  -- Every polyline's edges, closing it.
  local edges, owner = grow(batch.edges, count * 4), grow(batch.owners, count)
  local k, index = batch.owners.n, #batch.entries
  for _, line in ipairs(polylines) do
    local n = #line
    if n >= 4 then
      for i = 1, n, 2 do
        local j = i + 2 > n and 1 or i + 2
        local o = k * 4
        edges[o], edges[o + 1], edges[o + 2], edges[o + 3] =
          line[i], line[i + 1], line[j], line[j + 1]
        owner[k] = index
        k = k + 1
      end
    end
  end
  batch.edges.n, batch.owners.n = k * 4, k
  return c
end

--- The first and last of `count` tiles, from pixel `origin`, that something
--- starting at `start` and `size` pixels long reaches: every pixel it covers
--- any part of.
--- @param start number
--- @param size number
--- @param origin integer
--- @param count integer
--- @return integer first
--- @return integer last
local function span(start, size, origin, count)
  local first = math.floor((math.floor(start) - origin) / TILE)
  local last = math.floor((math.ceil(start + size) - 1 - origin) / TILE)
  return math.max(0, first), math.min(count - 1, last)
end

--- A command covering untransformed text by its glyphs, in font `gf`: no
--- edges, just each glyph's place in the batch, a region `glyphs_main` fills
--- with the coverage, and the tiles of its box it does that in. Nil when the
--- text reaches no pixel.
---
--- Each tile is listed as `command, tile, first glyph, glyph count`, where
--- `tile` numbers the box's tiles row by row and the glyphs are the range of
--- the command's glyphs that reach it, which is all the shader loops over. A
--- line's glyphs run left to right, so the range holds few more glyphs than
--- reach the tile, where looping over every glyph of the command would cost a
--- 110-character line 110 per pixel. Tiles no glyph reaches are left out,
--- because the accumulator starts at no coverage.
--- @param cmd canvas.TextCommand
--- @param gf canvas.gpu.Font
--- @return any? cmd canvas_gpu_cmd
local function glyphs(cmd, gf)
  local placed, scale = font.place(cmd.font, cmd.str, cmd.x, cmd.y, cmd.layout)
  local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
  for _, at in ipairs(placed) do
    local g = at.glyph
    minx, miny = math.min(minx, at.x), math.min(miny, at.y)
    maxx, maxy = math.max(maxx, at.x + g.w * scale), math.max(maxy, at.y + g.h * scale)
  end
  local c = boxed(cmd.target, minx, miny, maxx, maxy)
  if not c then return nil end
  region(c, false)
  c.gscale = scale

  -- Each tile's first and last glyph, by the pixels each glyph reaches.
  local cols = math.ceil((c.bx1 - c.bx0) / TILE)
  local rows = math.ceil((c.by1 - c.by0) / TILE)
  local first, last = {}, {} --- @type table<integer, integer>, table<integer, integer>
  local list = batch.glyphs
  local data, k = grow(list, #placed * 4), list.n
  for _, at in ipairs(placed) do
    local g = at.glyph
    local glyph = k / 4
    --- @cast glyph integer
    data[k], data[k + 1], data[k + 2], data[k + 3] = at.x, at.y, gf.index[g], 0
    k = k + 4
    local c0, c1 = span(at.x, g.w * scale, c.bx0, cols)
    local r0, r1 = span(at.y, g.h * scale, c.by0, rows)
    for r = r0, r1 do
      for col = c0, c1 do
        local t = r * cols + col
        first[t] = first[t] or glyph
        last[t] = glyph
      end
    end
  end
  list.n = k

  local group --- @type canvas.gpu.FontTiles?
  for _, g in ipairs(batch.font_tiles) do
    if g.font == gf then group = g end
  end
  if not group then
    group = { font = gf, tiles = {} }
    batch.font_tiles[#batch.font_tiles + 1] = group
  end
  -- The command is the next entry, as `shape`'s edges are.
  local tiles, index = group.tiles, #batch.entries
  for t = 0, cols * rows - 1 do
    local f = first[t]
    if f then
      local n = #tiles
      tiles[n + 1], tiles[n + 2], tiles[n + 3], tiles[n + 4] = index, t, f, last[t] - f + 1
    end
  end
  return c
end

--- Record a command for the frame. A `paint` command covers its whole target;
--- untransformed text in a font the shader can read is covered by its glyphs;
--- every other command is covered as polylines.
--- @param cmd canvas.Command
function M.draw(cmd)
  guard()
  local t, kind = cmd.target, cmd.kind
  if kind == 'paint' then
    local c = boxed(t, 0, 0, t.w, t.h)
    c.full = 1
    return record(t, c, (cmd --[[@as canvas.PaintCommand]]).paint, 'replace', 1)
  end
  if kind == 'mask' then
    local c = shape(t, command.outline(cmd))
    if c then record(t, c, nil, 'over', 1) end
    return
  end

  local d = cmd --[[@as canvas.DrawCommand]]
  local gf = kind == 'text' and not d.transform and font_of((d --[[@as canvas.TextCommand]]).font)
  local c
  if gf then
    c = glyphs(d --[[@as canvas.TextCommand]], gf)
  else
    c = shape(t, command.outline(cmd))
  end
  if c then record(t, c, d.paint, d.mode, d.opacity, d.clip) end
end

--- One run: consecutive commands drawing into the same target rectangle, with
--- at most one source image and one clip mask between them, which is what a
--- single composite pass can bind.
--- @class canvas.gpu.Run
--- @field target canvas.Target
--- @field dst canvas.gpu.Surface
--- @field src? canvas.gpu.Surface
--- @field clip? canvas.gpu.Surface
--- @field first integer Its first entry.
--- @field last integer Its last entry.
--- @field ox integer Its tile grid's corner, at a multiple of `TILE`.
--- @field oy integer
--- @field tiles_x integer
--- @field tiles_y integer

--- Split the batch's entries into runs, in order.
--- @param entries canvas.gpu.Entry[]
--- @return canvas.gpu.Run[]
local function runs_of(entries)
  local runs = {} --- @type canvas.gpu.Run[]
  local r --- @type canvas.gpu.Run?
  for i, e in ipairs(entries) do
    local t, rt = e.target, r and r.target
    local same = r
      and rt
      and r.dst == e.dst
      and rt._x == t._x
      and rt._y == t._y
      and rt.w == t.w
      and rt.h == t.h
      and not (e.src and r.src and r.src ~= e.src)
      and not (e.clip and r.clip and r.clip ~= e.clip)
    if same and r then
      r.last = i
      r.src, r.clip = r.src or e.src, r.clip or e.clip
    else
      --- @type canvas.gpu.Run
      r = {
        target = t,
        dst = e.dst,
        src = e.src,
        clip = e.clip,
        first = i,
        last = i,
        ox = 0,
        oy = 0,
        tiles_x = 0,
        tiles_y = 0,
      }
      runs[#runs + 1] = r
    end
  end

  -- Each run's tile grid covers the union of its commands' boxes.
  for _, run in ipairs(runs) do
    local x0, y0, x1, y1 = math.huge, math.huge, 0, 0
    for i = run.first, run.last do
      local c = entries[i].cmd
      x0, y0 = math.min(x0, c.bx0), math.min(y0, c.by0)
      x1, y1 = math.max(x1, c.bx1), math.max(y1, c.by1)
    end
    run.ox, run.oy = math.floor(x0 / TILE) * TILE, math.floor(y0 / TILE) * TILE
    run.tiles_x, run.tiles_y = math.ceil((x1 - run.ox) / TILE), math.ceil((y1 - run.oy) / TILE)
  end
  return runs
end

--- Number every command's rows for the scans, narrow commands' first, so
--- each scan pass takes one stretch of them. Returns the commands with rows,
--- in that order, which is what `scan_main` searches for a row's command, and
--- how many rows are narrow.
--- @param entries canvas.gpu.Entry[]
--- @return integer[] order Indices into `entries`, from 0.
--- @return integer narrow
local function number_rows(entries)
  local order, row, narrow = {}, 0, 0 --- @type integer[], integer, integer
  for pass = 1, 2 do
    for i, e in ipairs(entries) do
      local c = e.cmd
      if c.rows > 0 and (c.bx1 - c.bx0 <= NARROW) == (pass == 1) then
        c.row = row
        row = row + c.rows
        order[#order + 1] = i - 1
      end
    end
    if pass == 1 then narrow = row end
  end
  return order, narrow
end

--- Each run's parameters for the shader, one slot each, and every tile's
--- commands in order, as `first, count` pairs into one list.
--- @param entries canvas.gpu.Entry[]
--- @param runs canvas.gpu.Run[]
--- @return any slots `uint8_t[?]`
--- @return integer[] ranges
--- @return integer[] tile_cmds
local function tile(entries, runs)
  local slots = new('uint8_t[?]', #runs * SLOT)
  local range_list, tile_cmds = {}, {} --- @type integer[], integer[]
  for ri, r in ipairs(runs) do
    local ox, oy = r.ox, r.oy
    local lists = {} --- @type integer[][]
    for k = 1, r.tiles_x * r.tiles_y do
      lists[k] = {}
    end
    for i = r.first, r.last do
      local c = entries[i].cmd
      for ty = math.floor((c.by0 - oy) / TILE), math.ceil((c.by1 - oy) / TILE) - 1 do
        for tx = math.floor((c.bx0 - ox) / TILE), math.ceil((c.bx1 - ox) / TILE) - 1 do
          local list = lists[ty * r.tiles_x + tx + 1]
          list[#list + 1] = i - 1
        end
      end
    end

    local t, dst = r.target, r.dst
    local run = new 'canvas_gpu_run'
    run.tx, run.ty, run.tw, run.th = t._x, t._y, t.w, t.h
    run.stride = dst.format == 'rgba8' and dst.stride / 4 or dst.stride
    run.ox, run.oy, run.tiles_x, run.tiles_y = ox, oy, r.tiles_x, r.tiles_y
    run.tiles = #range_list / 2
    run.cstride = r.clip and r.clip.stride or 0
    ffi.copy(slots + (ri - 1) * SLOT, run, RUN)
    for _, list in ipairs(lists) do
      range_list[#range_list + 1] = #tile_cmds
      range_list[#range_list + 1] = #list
      for _, index in ipairs(list) do
        tile_cmds[#tile_cmds + 1] = index
      end
    end
  end
  return slots, range_list, tile_cmds
end

--- Upload `size` bytes from `data` into `s`, grown to fit.
--- @param s canvas.gpu.Scratch
--- @param data any
--- @param size integer
local function put(s, data, size)
  local buf = fit(s, math.max(size, 4))
  if size > 0 then lib.wgpuQueueWriteBuffer(queue, buf, 0, data, size) end
end

--- `list` as a `uint32_t` array, to upload.
--- @param list integer[]
--- @return any
local function words(list) return new('uint32_t[?]', #list, list) end

--- Binding `binding` to the bytes of `s` in use.
--- @param binding integer
--- @param s canvas.gpu.Scratch
--- @return [integer, any, integer, integer]
local function in_use(binding, s) return { binding, s.buf, 0, s.used } end

--- Every font's tiles in one list, to upload once, and where each font's
--- tiles start in it. A storage binding's offset must be a multiple of 256
--- bytes, i.e. 16 tiles, so each font's tiles start on one.
--- @return integer[] words
--- @return integer[] starts The first tile of each of `batch.font_tiles`.
local function glyph_tiles_list()
  local out, starts = {}, {} --- @type integer[], integer[]
  for i, group in ipairs(batch.font_tiles) do
    while #out % (SLOT / 4) ~= 0 do
      out[#out + 1] = 0
    end
    local start = #out / 4
    --- @cast start integer
    starts[i] = start
    for _, w in ipairs(group.tiles) do
      out[#out + 1] = w
    end
  end
  return out, starts
end

--- The passes recorded into one command buffer, and the objects to release
--- once it is submitted.
--- @class canvas.gpu.Frame
--- @field encoder any
--- @field passes any[]
--- @field groups any[]

--- Record one pass of entry point `entry` over `x` by `y` workgroups.
--- @param frame canvas.gpu.Frame
--- @param entry string
--- @param bindings [integer, any, integer, integer][] binding, buffer, offset, size
--- @param x integer
--- @param y integer
local function dispatch(frame, entry, bindings, x, y)
  local list = new('WGPUBindGroupEntry[?]', #bindings)
  for i, b in ipairs(bindings) do
    local item = list[i - 1]
    item.binding, item.buffer, item.offset, item.size = b[1], b[2], b[3], b[4]
  end
  local desc = new 'WGPUBindGroupDescriptor'
  desc.layout, desc.entryCount, desc.entries = layouts[entry], #bindings, list
  local group = lib.wgpuDeviceCreateBindGroup(device, desc)
  local pass = lib.wgpuCommandEncoderBeginComputePass(frame.encoder, nil)
  lib.wgpuComputePassEncoderSetPipeline(pass, pipelines[entry])
  lib.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, nil)
  lib.wgpuComputePassEncoderDispatchWorkgroups(pass, x, y, 1)
  lib.wgpuComputePassEncoderEnd(pass)
  frame.passes[#frame.passes + 1], frame.groups[#frame.groups + 1] = pass, group
end

--- Upload the batch, run its passes, and submit them as one command buffer.
function drain()
  local entries = batch.entries
  if #entries == 0 then return end
  begin()
  local order, narrow = number_rows(entries)
  local runs = runs_of(entries)
  local run_slots, range_list, tile_cmds = tile(entries, runs)
  local glyph_words, glyph_starts = glyph_tiles_list()

  -- One upload per buffer, and each font's bitmaps once ever.
  local packed = new('uint8_t[?]', #entries * CMD)
  for i, e in ipairs(entries) do
    ffi.copy(packed + (i - 1) * CMD, e.cmd, CMD)
  end
  put(cmds, packed, #entries * CMD)
  put(row_order, words(order), #order * 4)
  put(segments, batch.edges.data, batch.edges.n * 4)
  put(owners, batch.owners.data, batch.owners.n * 4)
  local tables = new('uint8_t[?]', #batch.luts * 1024)
  for i, table_ptr in ipairs(batch.luts) do
    ffi.copy(tables + (i - 1) * 1024, table_ptr, 1024)
  end
  put(luts, tables, #batch.luts * 1024)
  put(glyph_positions, batch.glyphs.data, batch.glyphs.n * 4)
  put(glyph_tiles, words(glyph_words), #glyph_words * 4)
  put(ranges, words(range_list), #range_list * 4)
  put(tile_lists, words(tile_cmds), #tile_cmds * 4)
  local counts = new 'canvas_gpu_batch'
  counts.cmds, counts.rows, counts.edges = #entries, batch.rows, batch.owners.n
  counts.narrow, counts.ordered = narrow, #order
  put(batch_uniform, counts, BATCH)
  put(run_uniforms, run_slots, #runs * SLOT)
  for _, group in ipairs(batch.font_tiles) do
    local gf = group.font
    if not gf.buffer then
      gf.buffer = buffer(gf.size, STORAGE)
      lib.wgpuQueueWriteBuffer(queue, gf.buffer, 0, words(gf.words), #gf.words * 4)
    end
  end
  local cells = batch.cells * 4
  fit(accumulator, math.max(cells, 4))

  --- @type canvas.gpu.Frame
  local frame =
    { encoder = lib.wgpuDeviceCreateCommandEncoder(device, nil), passes = {}, groups = {} }
  local counts_slot = { 4, batch_uniform.buf, 0, BATCH }
  if cells > 0 then lib.wgpuCommandEncoderClearBuffer(frame.encoder, accumulator.buf, 0, cells) end
  local edges = batch.owners.n
  if edges > 0 then
    dispatch(frame, 'deposit_main', {
      in_use(0, cmds),
      in_use(1, segments),
      in_use(2, owners),
      in_use(3, accumulator),
      counts_slot,
    }, math.ceil(edges / GROUP), 1)
  end
  -- Both scans wrap into a second dimension past the limit on one, as the
  -- shader numbers their rows. Under MAX_CELLS neither reaches it today, as
  -- a wide row takes over 256 cells, but the limits can change apart.
  local scan = { in_use(0, cmds), in_use(3, accumulator), counts_slot, in_use(15, row_order) }
  if narrow > 0 then
    local groups = math.ceil(narrow / GROUP)
    dispatch(frame, 'scan_narrow_main', scan, math.min(groups, WRAP), math.ceil(groups / WRAP))
  end
  local wide = batch.rows - narrow
  if wide > 0 then
    dispatch(frame, 'scan_main', scan, math.min(wide, WRAP), math.ceil(wide / WRAP))
  end
  -- One glyphs pass per font covers every text command in that font, a
  -- workgroup per tile, wrapping as the scans do.
  for i, group in ipairs(batch.font_tiles) do
    local gf, count = group.font, #group.tiles / 4
    --- @cast count integer
    if count > 0 then
      dispatch(frame, 'glyphs_main', {
        in_use(0, cmds),
        in_use(3, accumulator),
        in_use(12, glyph_positions),
        { 13, gf.buffer, 0, gf.size },
        { 14, glyph_tiles.buf, glyph_starts[i] * 16, count * 16 },
      }, math.min(count, WRAP), math.ceil(count / WRAP))
    end
  end
  for ri, r in ipairs(runs) do
    local bindings = {
      in_use(0, cmds),
      in_use(3, accumulator),
      { 5, r.dst.buffer, 0, r.dst.size },
      { 9, run_uniforms.buf, (ri - 1) * SLOT, RUN },
      in_use(10, ranges),
      in_use(11, tile_lists),
    }
    if r.dst.format == 'a8' then
      dispatch(frame, 'mask_main', bindings, r.tiles_x, r.tiles_y)
    else
      local src, clip =
        r.src or { buffer = dummy, size = 256 }, r.clip or { buffer = dummy, size = 256 }
      bindings[#bindings + 1] = in_use(6, luts)
      bindings[#bindings + 1] = { 7, src.buffer, 0, src.size }
      bindings[#bindings + 1] = { 8, clip.buffer, 0, clip.size }
      dispatch(frame, 'composite_main', bindings, r.tiles_x, r.tiles_y)
    end
  end
  local commands = new('WGPUCommandBuffer[1]', { lib.wgpuCommandEncoderFinish(frame.encoder, nil) })

  -- The batch is spent whether or not it was valid: a failure stops the
  -- backend, and a success has been recorded.
  reset()
  settle 'drawing'
  submit(commands)

  lib.wgpuCommandBufferRelease(commands[0])
  lib.wgpuCommandEncoderRelease(frame.encoder)
  for _, pass in ipairs(frame.passes) do
    lib.wgpuComputePassEncoderRelease(pass)
  end
  for _, group in ipairs(frame.groups) do
    lib.wgpuBindGroupRelease(group)
  end
end

return M
