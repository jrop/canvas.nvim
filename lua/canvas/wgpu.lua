--- wgpu-native, the WebGPU implementation a GPU backend would draw through:
--- fetching a pinned build of its shared library.
---
--- Only Homebrew and a few Linux sources package wgpu-native, and their
--- versions differ, while its C API still changes between major versions. So
--- canvas pins one release and fetches that release's prebuilt library from
--- GitHub itself, rather than load whichever copy the system might have: the C
--- declarations a backend binds must match the library exactly.
---
--- A fetch is three steps:
---
--- 1. Pick this host's asset from LuaJIT's `jit.os` and `jit.arch`.
--- 2. Download the release zip with `curl`, which macOS, Linux, and Windows 10
---    and later all ship.
--- 3. Extract only the shared library, and move it into place last, so a
---    failure part-way never leaves a half-written library to be loaded.
---
--- Unlike the rest of canvas, this module needs Neovim, for `vim.system` and
--- the data directory. A failure returns nil and a message rather than
--- raising, because no network, no `curl`, or an unsupported host is an
--- expected outcome, and the caller's answer to it is to draw on the CPU.

local options = require 'canvas.options'

local M = {}

--- The pinned wgpu-native release.
M.VERSION = 'v29.0.1.1'

--- One prebuilt library: which release asset holds it, where inside the zip,
--- and the zip's SHA-256 as GitHub publishes it.
--- @class canvas.wgpu.Asset
--- @field name string The release asset, without `.zip`.
--- @field member string The library's path inside the zip.
--- @field sha256 string Not checked yet; see the TODO in `download`.

--- The assets for `M.VERSION`, keyed by `jit.os .. '-' .. jit.arch`.
---
--- Windows x64 uses the MinGW build, because it imports only DLLs that ship
--- with Windows 10 and later, while the MSVC build also needs the Visual C++
--- runtime (VCRUNTIME140.dll), which a fresh install may lack. Windows on ARM
--- has only an MSVC build, so it needs that runtime.
--- @type table<string, canvas.wgpu.Asset>
M.ASSETS = {
  ['OSX-arm64'] = {
    name = 'wgpu-macos-aarch64-release',
    member = 'lib/libwgpu_native.dylib',
    sha256 = 'a5797a37b1adf720bcd5dcffb291edbbd5b7b14be0a3874c28e6393a655a7a3e',
  },
  ['OSX-x64'] = {
    name = 'wgpu-macos-x86_64-release',
    member = 'lib/libwgpu_native.dylib',
    sha256 = '8e2f7378548ddd0e2cf21e7d864dda46e953f0af724855a33778b85ead206d41',
  },
  ['Linux-arm64'] = {
    name = 'wgpu-linux-aarch64-release',
    member = 'lib/libwgpu_native.so',
    sha256 = '015fcdf1dbae82e614a783cc38017e5399ae0927a889fe9b69c9b664bc61b47a',
  },
  ['Linux-x64'] = {
    name = 'wgpu-linux-x86_64-release',
    member = 'lib/libwgpu_native.so',
    sha256 = '95a4d90c071005a98d03eab348beaa6b07e16eb00d1dcdb9f8348f75eb97ec5a',
  },
  ['Windows-x64'] = {
    name = 'wgpu-windows-x86_64-gnu-release',
    member = 'lib/wgpu_native.dll',
    sha256 = 'd471e3614733c1d4ddd61bfd19868356477d0d37bf531bf8c6cb64a7f579bd2a',
  },
  ['Windows-arm64'] = {
    name = 'wgpu-windows-aarch64-msvc-release',
    member = 'lib/wgpu_native.dll',
    sha256 = '4a876421a8c1e5fe72f849b3722214280fe485cb1c56f77f8b0c82414be5b29f',
  },
}

--------------------------------------------------------------------------------
-- Fetching
--------------------------------------------------------------------------------

--- What `path` and `download` accept.
--- @type canvas.OptionSpec
local OPTIONS = {
  dir = options.instance(function(v) return type(v) == 'string' end, 'a directory path'),
}

--- @class canvas.wgpu.Opts
--- @field dir? string Where downloaded libraries live; defaults to `stdpath('data')/canvas/wgpu`.

--- This host's asset, or nil and why there is none.
--- @return canvas.wgpu.Asset?
--- @return string? reason
function M.asset()
  local key = jit.os .. '-' .. jit.arch
  local asset = M.ASSETS[key]
  if not asset then return nil, ('wgpu: no prebuilt wgpu-native for %s'):format(key) end
  return asset
end

--- The directory that holds this host's library for `M.VERSION`. Each version
--- and asset has its own, so a version bump downloads beside the old library
--- rather than over a file another Neovim may have loaded.
--- @param opts canvas.wgpu.Opts Checked.
--- @param asset canvas.wgpu.Asset
--- @return string
local function home(opts, asset)
  local root = opts.dir or vim.fs.joinpath(tostring(vim.fn.stdpath 'data'), 'canvas', 'wgpu')
  return vim.fs.joinpath(root, M.VERSION, asset.name)
end

--- Where this host's library is, or would be once downloaded, or nil and why
--- this host has none.
--- @param opts? canvas.wgpu.Opts
--- @return string?
--- @return string? reason
function M.path(opts)
  local o = options.check(opts, OPTIONS, 'wgpu.path') --[[@as canvas.wgpu.Opts]]
  local asset, reason = M.asset()
  if not asset then return nil, reason end
  return vim.fs.joinpath(home(o, asset), vim.fs.basename(asset.member))
end

--- Run `cmd` to completion.
--- @param cmd string[]
--- @return boolean ok
--- @return string output What it wrote to stderr, for a failure's message.
local function run(cmd)
  local ok, result = pcall(function() return vim.system(cmd, { text = true }):wait() end)
  if not ok then return false, tostring(result) end
  return result.code == 0, vim.trim(result.stderr or '')
end

-- The tools that can pull one file out of a zip, tried in order, since no one
-- tool is on every host. Each keeps the member's path under `dir`.
--- @type (fun(zip: string, member: string, dir: string): string[])[]
local EXTRACTORS = {
  -- Info-ZIP's unzip, on most Linux systems and on macOS.
  function(zip, member, dir) return { 'unzip', '-o', '-q', zip, member, '-d', dir } end,
  -- bsdtar reads zip files, and it is the `tar` of macOS and of Windows 10 and
  -- later. GNU tar, Linux's usual `tar`, does not, and fails here.
  function(zip, member, dir) return { 'tar', '-x', '-f', zip, '-C', dir, member } end,
}

--- Extract `member` from `zip` into `dir`, with the first tool that works.
--- @param zip string
--- @param member string
--- @param dir string
--- @return string? path The extracted file.
--- @return string? reason
local function extract(zip, member, dir)
  local tried = {}
  for _, extractor in ipairs(EXTRACTORS) do
    local cmd = extractor(zip, member, dir)
    if vim.fn.executable(cmd[1]) == 1 then
      local ok, err = run(cmd)
      local out = vim.fs.joinpath(dir, member)
      if ok and vim.uv.fs_stat(out) then return out end
      table.insert(tried, ('%s: %s'):format(cmd[1], err ~= '' and err or 'failed'))
    end
  end
  if #tried == 0 then return nil, 'wgpu: no unzip or tar to extract the library with' end
  return nil, 'wgpu: could not extract the library; ' .. table.concat(tried, '; ')
end

--- Download and unpack this host's pinned library, unless it is already in
--- place, and return its path, or nil and why it is not there.
---
--- It blocks while it downloads, about 15 MB once per version.
--- @param opts? canvas.wgpu.Opts
--- @return string?
--- @return string? reason
function M.download(opts)
  local o = options.check(opts, OPTIONS, 'wgpu.download') --[[@as canvas.wgpu.Opts]]
  local asset, reason = M.asset()
  if not asset then return nil, reason end
  local dir = home(o, asset)
  local final = vim.fs.joinpath(dir, vim.fs.basename(asset.member))
  if vim.uv.fs_stat(final) then return final end

  if vim.fn.executable 'curl' ~= 1 then return nil, 'wgpu: downloading needs curl' end
  vim.fn.mkdir(dir, 'p')
  -- Names unique to this process, so two Neovims fetching at once each finish
  -- their own copy, and the second rename replaces the first with the same file.
  local tag = tostring(vim.uv.os_getpid())
  local zip = vim.fs.joinpath(dir, ('%s.%s.zip'):format(asset.name, tag))
  local stage = vim.fs.joinpath(dir, 'stage.' .. tag)

  --- Remove the scratch files and pass `...` through.
  local function done(...)
    vim.fn.delete(zip)
    vim.fn.delete(stage, 'rf')
    return ...
  end

  local url = ('https://github.com/gfx-rs/wgpu-native/releases/download/%s/%s.zip'):format(
    M.VERSION,
    asset.name
  )
  local ok, err = run {
    'curl',
    '--fail',
    '--location',
    '--silent',
    '--show-error',
    '--retry',
    '2',
    '--output',
    zip,
    url,
  }
  if not ok then return done(nil, ('wgpu: downloading %s failed: %s'):format(url, err)) end

  -- TODO: check the zip against `asset.sha256` before extracting, so a
  -- truncated download or a changed release fails here instead of being
  -- loaded. `sha256(readblob(zip))` does it in Neovim 0.12 and later; older
  -- versions reject a Blob, so they need `shasum -a 256` (macOS),
  -- `sha256sum` (Linux), or `certutil -hashfile <zip> SHA256` (Windows).

  vim.fn.mkdir(stage, 'p')
  local extracted, why = extract(zip, asset.member, stage)
  if not extracted then return done(nil, why) end
  -- Windows cannot rename over an existing file. One only exists here if
  -- another Neovim finished first, and it holds the same bytes.
  if vim.uv.fs_stat(final) then return done(final) end
  local moved, move_err = os.rename(extracted, final)
  if not moved then
    return done(nil, ('wgpu: moving the library into place failed: %s'):format(move_err))
  end
  return done(final)
end

return M
