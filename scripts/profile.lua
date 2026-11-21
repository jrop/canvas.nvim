#!/usr/bin/env -S nvim --clean -l
--- Profile one drawing workload with LuaJIT's sampling profiler, and report
--- what the JIT compiler did while it ran.
---
---   scripts/profile.lua [options] <workload>
---
---   --mode MODE   jit.p's mode (default vF3), e.g. `l` for hot lines, `F` for
---                 functions, `v` for VM states; see LuaJIT's jit/p.lua
---   --frames N    profiled frames (default 300)
---   --ref REF     profile REF's library instead of the working tree's
---   --jit OPT     pass OPT to jit.opt.start before anything compiles, e.g.
---                 `sizemcode=256`; repeatable
---
--- Read the VM states first. Time in "JIT Compiler" or "Interpreted" means
--- the hot loops are not staying compiled, and no per-pixel change will help
--- until they do. The trace report below the samples says why:
---
--- 1. An abort is a loop LuaJIT tried and failed to compile, with the reason.
--- 2. A flush throws away every compiled trace, so everything compiles again.
---    The report names what happened just before each flush. "failed to
---    allocate mcode memory" means LuaJIT could not reserve another chunk of
---    machine code within branch range of the VM, which on arm64 depends on
---    where address-space randomization put things, so it strikes some
---    processes and not others. A larger first chunk (`--jit sizemcode=256`,
---    in KB) avoids needing a second one.
--- 3. Machine code by where its traces start shows what fills that space.
---
--- Everything reported covers only the profiled frames, after a warm-up, so it
--- describes the steady state rather than the first compile. One process is
--- one draw of how LuaJIT compiles the code (see benchmark.lua); profile again
--- when a result looks out of line.

local source = assert(debug.getinfo(1, 'S')).source
local tree = vim.fn.fnamemodify(source:gsub('^@', ''), ':p:h:h')
local Workloads = dofile(tree .. '/scripts/workloads.lua')

local args = dofile(tree .. '/lua/canvas/vendor/args.lua')

local USAGE =
  'usage: scripts/profile.lua [--mode MODE] [--frames N] [--ref REF] [--jit OPT] <workload>'

--- Exit with `message` and the usage.
--- @param message string
local function usage(message)
  io.stderr:write(message, '\n', USAGE, '\n')
  os.exit(1)
end

local ok, opts = pcall(args.parse, {
  ['--mode'] = 'string',
  ['--frames'] = 'number',
  ['--ref'] = 'string',
  ['--jit'] = { 'string' },
}, arg)
if not ok then usage(tostring(opts)) end
if #opts._ ~= 1 then usage 'name one workload' end
local name = opts._[1] --[[@as string]]
local mode = opts['--mode'] or 'vF3'
local frames = opts['--frames'] or 300
local ref = opts['--ref'] --[[@as string?]]
local jit_opts = opts['--jit'] or {}
if #jit_opts > 0 then jit.opt.start(unpack(jit_opts)) end

local root = ref and Workloads.export(tree, ref) or tree
local run = Workloads.find(Workloads.load(root), name).setup()
for f = 1, 30 do
  run.frame(frames + f)
end

local util = require 'jit.util'
-- jit.p writes its report to io.stdout, and `print` goes through Neovim's
-- messages, which buffer apart; one stream keeps the report in order.
--- @param line string
local function say(line) io.stdout:write(line, '\n') end

local vmdef = require 'jit.vmdef'

--- Why a trace aborted, worded as jit.v words it. The detail is an index into
--- the bytecode names for an unimplemented bytecode, a builtin function for an
--- unimplemented builtin, and a number or nothing otherwise.
--- @param code integer
--- @param info any
--- @return string
local function reason(code, info)
  local text = tostring(vmdef.traceerr[code] or ('error ' .. tostring(code)))
  if text == 'NYI: bytecode %s' and type(info) == 'number' then
    local at = 6 * info --[[@as integer]]
    info = vmdef.bcnames:sub(at + 1, at + 6):gsub(' +$', '')
  elseif type(info) == 'function' then
    local fi = util.funcinfo(info)
    info = fi.ffid and vmdef.ffnames[fi.ffid] or fi.loc or '?'
  end
  local ok, formatted = pcall(string.format, text, info)
  return ok and tostring(formatted) or text
end

--- @param func function
--- @param pc integer
--- @return string
local function location(func, pc)
  local fi = util.funcinfo(func, pc)
  return ('%s:%s'):format((fi.source or '?'):gsub('^@.*/', ''), fi.currentline or '?')
end

--- What the compiler did during the profiled frames.
local events = { start = 0, stop = 0, abort = 0, flush = 0 }
--- How often each abort reason struck at each place.
--- @type table<string, integer>
local aborts = {}
--- What happened just before each flush, and the last such thing so far.
--- @type table<string, integer>
local flush_causes = {}
local last = 'nothing recorded'
--- Where the trace being recorded started, by trace number.
--- @type table<integer, string>
local started = {}
--- Machine code compiled for traces, by where they started.
--- @type table<string, { bytes: integer, traces: integer }>
local mcode = {}

--- @param what string
--- @param tr integer
--- @param func function?
--- @param pc integer?
--- @param code integer?
--- @param info any
local function on_trace(what, tr, func, pc, code, info)
  events[what] = (events[what] or 0) + 1
  if what == 'flush' then
    flush_causes[last] = (flush_causes[last] or 0) + 1
    return
  end
  last = what
  if what == 'start' and func then
    started[tr] = location(func, pc --[[@as integer]])
  elseif what == 'stop' and started[tr] then
    local code_bytes = util.tracemc(tr --[[@as Trace]])
    local entry = mcode[started[tr]] or { bytes = 0, traces = 0 }
    entry.bytes, entry.traces = entry.bytes + #(code_bytes or ''), entry.traces + 1
    mcode[started[tr]] = entry
  elseif what == 'abort' and func then
    local why = reason(code --[[@as integer]], info)
    last = 'abort: ' .. why
    local key = ('%s  (%s)'):format(location(func, pc --[[@as integer]]), why)
    aborts[key] = (aborts[key] or 0) + 1
  end
end

--- Print the `limit` largest entries of `counts`, as `format(key, value)`.
--- @generic V
--- @param counts table<string, V>
--- @param size fun(v: V): number
--- @param limit integer
--- @param format fun(key: string, v: V): string
local function top(counts, size, limit, format)
  local keys = vim.tbl_keys(counts)
  table.sort(keys, function(a, b) return size(counts[a]) > size(counts[b]) end)
  for k = 1, math.min(limit, #keys) do
    say(format(keys[k], counts[keys[k]]))
  end
end

-- jit.attach is LuaJIT's, and Neovim's type stubs leave it out.
local attach = (jit --[[@as table]]).attach
local profile = require 'jit.p'
attach(on_trace, 'trace')
profile.start(mode)
local t0 = vim.uv.hrtime()
-- Each frame waits for its GPU work, as the benchmark's do; on the CPU this
-- is a no-op, and a ref's library from before `flush` existed skips it.
local flush = require('canvas').flush or function() end
for f = 1, frames do
  run.frame(f)
  flush()
end
local ms = (vim.uv.hrtime() - t0) / 1e6 / frames
say(('%s from %s, %d frames, %.2f ms/frame\n'):format(name, ref or 'the working tree', frames, ms))
-- jit.p prints its samples on stop.
profile.stop()
attach(on_trace)

say(
  ('\ntraces: %d started, %d compiled, %d aborted, %d flushes'):format(
    events.start,
    events.stop,
    events.abort,
    events.flush
  )
)
if events.flush > 0 then
  say 'what came just before each flush:'
  top(
    flush_causes,
    function(n) return n end,
    5,
    function(k, n) return ('  %5d  %s'):format(n, k) end
  )
end
say 'aborts by place and reason:'
top(aborts, function(n) return n end, 10, function(k, n) return ('  %5d  %s'):format(n, k) end)

local total = 0
for _, entry in pairs(mcode) do
  total = total + entry.bytes
end
say(
  ('machine code compiled: %.0f KB, %.1f KB/frame; by where its traces start:'):format(
    total / 1024,
    total / 1024 / frames
  )
)
top(
  mcode,
  function(e) return e.bytes end,
  10,
  function(k, e) return ('  %7.1f KB  %5d traces  %s'):format(e.bytes / 1024, e.traces, k) end
)
