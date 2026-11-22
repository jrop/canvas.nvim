#!/usr/bin/env -S nvim --clean -l
--- Time canvas's drawing workloads, and compare the working tree against a git
--- ref.
---
---   scripts/benchmark.lua [options] [workload ...]
---
---   --runs N      processes per workload and checkout (default 5)
---   --seconds S   how long each process times frames (default 0.25)
---   --ref REF     also run REF's library, e.g. HEAD or main, and compare
---   --jit OPT     pass OPT to jit.opt.start in every process, e.g.
---                 `maxmcode=4096`; repeatable
---   --list        list the workloads and exit
---
--- The sample processes inherit `CANVAS_BACKEND`, so `CANVAS_BACKEND=cpu` and
--- `CANVAS_BACKEND=gpu` compare the two backends on the same workloads. Each
--- timed frame ends with `canvas.flush()`, which waits for the GPU's work.
---
--- Each sample runs in a fresh Neovim process, because LuaJIT decides how to
--- compile the hot loops once per process, from whichever case it meets first.
--- One process is therefore one draw of the dice: the same code can settle at
--- 7 ms a frame in one process and 20 ms in the next, and stay there. Timing
--- several processes, and reporting their median and spread, is what makes two
--- versions comparable. With `--ref`, the two checkouts alternate process by
--- process, so a machine that slows down mid-run slows both alike.
---
--- So more processes sharpen a comparison, and longer ones do not: frames in
--- one process vary far less than processes do. Each process therefore times
--- frames for a fixed time, at least 10 of them, rather than a fixed number,
--- which kept a slow workload such as `png-encode` running 3.5 s a process.
---
--- The workloads always come from the working tree's `scripts/workloads.lua`;
--- only the library under test changes. Each process
--- also hashes the output of a fixed set of frames, so a refactor that should
--- not change pixels can be checked to not change them.

local here = assert(debug.getinfo(1, 'S')).source:gsub('^@', '')
local tree = vim.fn.fnamemodify(here, ':p:h:h')
local Workloads = dofile(tree .. '/scripts/workloads.lua')
local args = dofile(tree .. '/lua/canvas/vendor/args.lua')

local USAGE = 'usage: scripts/benchmark.lua [--runs N] [--seconds S] [--ref REF] '
  .. '[--jit OPT] [--list] [workload ...]'

--- What the command line says. `--child` is not for people: it is how the
--- parent tells a fresh process which checkout to time.
--- @class canvas.scripts.BenchmarkOpts
--- @field _ string[] Workload names.
--- @field ['--runs']? integer
--- @field ['--seconds']? number
--- @field ['--ref']? string
--- @field ['--jit']? string[]
--- @field ['--list']? boolean
--- @field ['--child']? string The checkout root a child times.

local ok, parsed = pcall(args.parse, {
  ['--runs'] = 'number',
  ['--seconds'] = 'number',
  ['--ref'] = 'string',
  ['--jit'] = { 'string' },
  ['--list'] = 'boolean',
  ['--child'] = 'string',
}, arg)
if not ok then
  io.stderr:write(tostring(parsed), '\n', USAGE, '\n')
  os.exit(1)
end
local opts = parsed --[[@as canvas.scripts.BenchmarkOpts]]
local seconds = opts['--seconds'] or 0.25
local jit_opts = opts['--jit'] or {}

--------------------------------------------------------------------------------
-- Child: time one workload in this process
--------------------------------------------------------------------------------

--- Hash the frames 1..`count` of a fresh run of `workload`.
--- @param workload canvas.scripts.Workload
--- @param count integer
--- @return string
local function digest(workload, count)
  local ffi = require 'ffi'
  local run = workload.setup()
  -- FNV-1a. Its prime is 2^24 + 403, and multiplying by the two parts apart
  -- keeps every product exact in a double before `tobit` wraps it to 32 bits.
  local h = bit.tobit(2166136261)
  --- @param p canvas.Ptr
  --- @param words integer
  local function mix(p, words)
    for i = 0, words - 1 do
      local x = bit.bxor(h, p[i])
      h = bit.tobit(bit.lshift(x, 24) + x * 403)
    end
  end
  for i = 1, count do
    local out = run.frame(i)
    if type(out) == 'string' then
      mix(ffi.cast('const uint8_t *', out) --[[@as canvas.Ptr]], #out)
    else
      -- `bytes` rather than `edit`, so the hash also works on a ref's library
      -- from before `edit` existed. It runs outside the timed frames.
      local bytes = run.image:bytes()
      mix(ffi.cast('const uint8_t *', bytes) --[[@as canvas.Ptr]], #bytes)
    end
  end
  return bit.tohex(h)
end

--- @param root string
--- @param name string
local function child(root, name)
  if #jit_opts > 0 then jit.opt.start(unpack(jit_opts)) end
  local workload = Workloads.find(Workloads.load(root), name)

  local run = workload.setup()
  local budget = seconds * 1e9
  -- A GPU only starts drawing when a call submits it, so each frame waits for
  -- its work, as a caller reading the frame would. On the CPU it is a no-op,
  -- and a ref's library from before `flush` existed skips it.
  local flush = require('canvas').flush or function() end
  -- Warm up, so the timed frames measure compiled code rather than the
  -- compiler: 30 frames, or the budget, whichever ends first. Frames numbered
  -- past 1000 keep the warm-up's frames out of the timed set's pattern.
  local t0 = vim.uv.hrtime()
  for i = 1, 30 do
    run.frame(1000 + i)
    flush()
    if vim.uv.hrtime() - t0 > budget then break end
  end
  local frames = 0
  t0 = vim.uv.hrtime()
  repeat
    frames = frames + 1
    run.frame(frames)
    flush()
  until frames >= 10 and vim.uv.hrtime() - t0 > budget
  local ms = (vim.uv.hrtime() - t0) / 1e6 / frames
  io.stdout:write(vim.json.encode { ms = ms, digest = digest(workload, 5) }, '\n')
end

--------------------------------------------------------------------------------
-- Parent: run processes and report
--------------------------------------------------------------------------------

--- @param list number[]
--- @return number
local function median(list)
  local sorted = vim.deepcopy(list)
  table.sort(sorted)
  local n = #sorted
  if n % 2 == 1 then return sorted[(n + 1) / 2] end
  return (sorted[n / 2] + sorted[n / 2 + 1]) / 2
end

--- Run one sample in a fresh process.
--- @param root string
--- @param name string
--- @return { ms: number, digest: string }
local function sample(root, name)
  local cmd =
    { vim.v.progpath, '--clean', '-l', here, '--child', root, '--seconds', tostring(seconds) }
  for _, o in ipairs(jit_opts) do
    vim.list_extend(cmd, { '--jit', o })
  end
  table.insert(cmd, name)
  local out = vim.system(cmd, { text = true }):wait()
  if out.code ~= 0 then
    error(('benchmark: %s in %s failed:\n%s'):format(name, root, out.stderr or ''), 0)
  end
  return vim.json.decode(vim.trim(out.stdout or ''))
end

--- @param samples number[]
--- @return string
local function summary(samples)
  local sorted = vim.deepcopy(samples)
  table.sort(sorted)
  return ('%7.2f  %7.2f  %7.2f'):format(median(samples), sorted[1], sorted[#sorted])
end

--- One checkout's samples of one workload.
--- @class canvas.scripts.Samples
--- @field ms number[]
--- @field digests table<string, true>

local function parent()
  local runs, ref = opts['--runs'] or 5, opts['--ref']
  local names = opts._
  if opts['--list'] then
    for _, w in ipairs(Workloads.load(tree)) do
      print(('%-12s %s'):format(w.name, w.about))
    end
    return
  end
  if #names == 0 then
    for _, w in ipairs(Workloads.load(tree)) do
      table.insert(names, w.name)
    end
  end

  --- @type { label: string, root: string }[]
  local checkouts = { { label = 'tree', root = tree } }
  if ref then table.insert(checkouts, 1, { label = ref, root = Workloads.export(tree, ref) }) end

  print(('%d processes x %.2f s each; ms/frame as median, best, worst'):format(runs, seconds))
  for _, name in ipairs(names) do
    print(('\n%s'):format(name))
    --- @type table<string, canvas.scripts.Samples>
    local results = {}
    for _, co in ipairs(checkouts) do
      results[co.label] = { ms = {}, digests = {} }
    end
    for _ = 1, runs do
      for _, co in ipairs(checkouts) do
        local s = sample(co.root, name)
        table.insert(results[co.label].ms, s.ms)
        results[co.label].digests[s.digest] = true
      end
    end
    for _, co in ipairs(checkouts) do
      local digests = vim.tbl_keys(results[co.label].digests)
      print(
        ('  %-8s %s   pixels %s'):format(
          co.label,
          summary(results[co.label].ms),
          table.concat(digests, ',')
        )
      )
    end
    if ref then
      local base, now = results[ref], results.tree
      local change = (median(now.ms) / median(base.ms) - 1) * 100
      local same = vim.deep_equal(base.digests, now.digests)
      print(('  median %+.0f%%, pixels %s'):format(change, same and 'identical' or 'DIFFER'))
    end
  end
end

if opts['--child'] then
  child(opts['--child'] --[[@as string]], opts._[1])
else
  parent()
end
