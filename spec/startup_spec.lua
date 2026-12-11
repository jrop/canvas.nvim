local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local describe, it, pending = Test.describe, Test.it, Test.pending
local assert = Test.assert

local EXAMPLE = vim.fn.getcwd() .. '/lua/canvas/examples/startup.lua'

--- Where an image placement last put its picture: a buffer cell and a
--- size in cells, as `update` takes them.
--- @class spec.Box
--- @field row integer
--- @field col integer
--- @field width integer
--- @field height integer

--- What one run of the startup screen showed: its buffer's lines, and the
--- PNG path and box each image placement last showed, in creation order.
--- @class spec.Startup
--- @field buf integer
--- @field lines string[]
--- @field images string[]
--- @field boxes spec.Box[]
--- @field fonts integer Calls to `canvas.font.default` during the run.

--- A project folder holding `files`, each a name and its lines, listed as
--- the recent files in order, with the cache under its own folder.
--- @param files {[1]: string, [2]: string[]}[]
--- @return string dir
--- @return string cache
local function project(files)
  local dir = vim.fn.tempname() .. '/demo'
  vim.fn.mkdir(dir, 'p')
  local recent = {}
  for i, file in ipairs(files) do
    local path = dir .. '/' .. file[1]
    vim.fn.writefile(file[2], path)
    recent[i] = path
  end
  vim.v.oldfiles = recent
  return dir, vim.fn.tempname()
end

--- Run the startup screen in `dir` with `cache` as Neovim's cache folder
--- and the display module stubbed, wait for its images unless `available`
--- is false, and return what it showed. The screen keeps running; call
--- `_G.__canvas_startup_stop` to end it.
--- @param dir string
--- @param cache string
--- @param available? boolean Defaults to true.
--- @return spec.Startup
local function run(dir, cache, available)
  local images, boxes = {}, {} --- @type string[], spec.Box[]
  local stub = {
    available = function() return available ~= false end,
    cell_size = function() return 10, 20 end,
    file = function(path) return { kind = 'file', path = path } end,
    buffer = function()
      local i = #images + 1
      images[i], boxes[i] = '', { row = 0, col = 0, width = 0, height = 0 }
      return {
        update = function(_, opts)
          if opts.src then images[i] = opts.src.path end
          for _, field in ipairs { 'row', 'col', 'width', 'height' } do
            boxes[i][field] = opts[field] or boxes[i][field]
          end
        end,
        delete = function() end,
      }
    end,
  }
  local saved = {
    img = package.loaded['canvas.vendor.img'],
    stdpath = vim.fn.stdpath,
    default = canvas.font.default,
  }
  local fonts = 0
  package.loaded['canvas.vendor.img'] = stub
  vim.fn.stdpath = function(what) return what == 'cache' and cache or saved.stdpath(what) end
  canvas.font.default = function(...)
    fonts = fonts + 1
    return saved.default(...)
  end
  local cwd = vim.fn.chdir(dir)

  local ok, err = pcall(dofile, EXAMPLE)
  local shown = ok
    and (
      available == false
      or vim.wait(5000, function()
        if #images == 0 then return false end
        for _, path in ipairs(images) do
          if path == '' then return false end
        end
        return true
      end)
    )
  package.loaded['canvas.vendor.img'] = saved.img
  vim.fn.stdpath = saved.stdpath
  canvas.font.default = saved.default
  vim.fn.chdir(cwd)
  assert.ok(ok, tostring(err))
  assert.ok(shown, 'the screen showed its images')
  local buf = vim.api.nvim_get_current_buf()
  return {
    buf = buf,
    lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false),
    images = images,
    boxes = boxes,
    fonts = fonts,
  }
end

local function stop()
  if _G.__canvas_startup_stop then _G.__canvas_startup_stop() end
end

--- @param lines string[]
--- @param text string
--- @return boolean
local function shows(lines, text)
  for _, line in ipairs(lines) do
    if line:find(text, 1, true) then return true end
  end
  return false
end

--- The pixels of `path` that differ from its top-left corner's color by
--- more than a faint tint, i.e. its drawn ink.
--- @param path string
--- @return integer
local function ink(path)
  local f = assert(io.open(path, 'rb'))
  local img = canvas.image.decode(f:read '*a')
  f:close()
  local data = img:bytes()
  local count = 0
  local r0, g0, b0, a0 = data:byte(1, 4)
  for i = 1, #data, 4 do
    local r, g, b, a = data:byte(i, i + 3)
    if math.abs(r - r0) + math.abs(g - g0) + math.abs(b - b0) + math.abs(a - a0) > 60 then
      count = count + 1
    end
  end
  return count
end

local CODE = {
  'local M = {}',
  '',
  'function M.greet(name)',
  "  return 'hello, ' .. name",
  'end',
  '',
  'return M',
}

describe('startup example', function()
  if not pcall(canvas.font.default) then
    pending 'needs a discoverable font'
    return
  end

  it('labels each recent file with the key that opens it', function()
    local dir, cache = project { { 'alpha.lua', CODE }, { 'beta.lua', CODE } }
    local shown = run(dir, cache)
    stop()
    assert.ok(shows(shown.lines, '1 alpha.lua'), 'alpha.lua is labeled with 1')
    assert.ok(shows(shown.lines, '2 beta.lua'), 'beta.lua is labeled with 2')
    assert.ok(shows(shown.lines, 'e new file'), 'the new-file key is listed')
    assert.ok(shows(shown.lines, 'q quit'), 'the quit key is listed')
  end)

  it('shows the title and a code thumbnail per recent file', function()
    local dir, cache = project { { 'alpha.lua', CODE }, { 'beta.lua', CODE } }
    local shown = run(dir, cache)
    stop()
    assert.equal(#shown.images, 3)
    for _, path in ipairs(shown.images) do
      assert.ok(vim.startswith(path, cache), ('%s is in the cache folder'):format(path))
      local n = ink(path)
      assert.ok(n > 200, ('%s has %d pixels of ink'):format(path, n))
    end
  end)

  it('anchors each picture at a cell its line reaches', function()
    local dir, cache =
      project { { 'alpha.lua', CODE }, { 'beta.lua', CODE }, { 'gamma.lua', CODE } }
    local shown = run(dir, cache)
    stop()
    -- img.nvim finds a buffer placement's screen cell with screenpos(),
    -- which clamps a column past the end of its line to the line's end.
    for i, box in ipairs(shown.boxes) do
      local line = shown.lines[box.row + 1] or ''
      assert.ok(
        #line > box.col and vim.fn.strdisplaywidth(line:sub(1, box.col)) == box.col,
        ('picture %d anchors at column %d of a line %d bytes long'):format(i, box.col, #line)
      )
    end
    local cols = {}
    for i = 2, #shown.boxes do
      cols[shown.boxes[i].col] = true
    end
    assert.equal(vim.tbl_count(cols), 3)
  end)

  it('shows only the cards that fit in the window', function()
    local files = {}
    for i = 1, 6 do
      files[i] = { ('file%d.lua'):format(i), CODE }
    end
    local dir, cache = project(files)
    local shown = run(dir, cache)
    local height = vim.api.nvim_win_get_height(0)
    stop()
    assert.ok(#shown.boxes > 1, 'some cards fit')
    for i, box in ipairs(shown.boxes) do
      assert.ok(
        box.row + box.height <= height,
        ('picture %d ends at row %d of %d'):format(i, box.row + box.height, height)
      )
    end
    assert.ok(
      not shows(shown.lines, ('%d file%d.lua'):format(#shown.boxes, #shown.boxes)),
      'no label without its card'
    )
  end)

  it('opens a card with its number key', function()
    local dir, cache = project { { 'alpha.lua', CODE }, { 'beta.lua', CODE } }
    run(dir, cache)
    vim.api.nvim_feedkeys('2', 'x', false)
    local name = vim.api.nvim_buf_get_name(0)
    stop()
    assert.ok(vim.endswith(name, 'beta.lua'), ('opened %s'):format(name))
  end)

  it('shows cached images on the next run without loading a font', function()
    local dir, cache = project { { 'alpha.lua', CODE } }
    local first = run(dir, cache)
    stop()
    local stamps = {}
    for i, path in ipairs(first.images) do
      stamps[i] = assert(vim.uv.fs_stat(path)).mtime.nsec
    end
    local second = run(dir, cache)
    stop()
    assert.deep_equal(second.images, first.images)
    for i, path in ipairs(second.images) do
      assert.equal(assert(vim.uv.fs_stat(path)).mtime.nsec, stamps[i])
    end
    assert.equal(second.fonts, 0)
  end)

  it('draws new images for a new colorscheme', function()
    local dir, cache = project { { 'alpha.lua', CODE } }
    local saved = vim.g.colors_name
    local first = run(dir, cache)
    stop()
    vim.cmd.colorscheme 'blue'
    local second = run(dir, cache)
    stop()
    vim.cmd.colorscheme(saved or 'default')
    assert.ok(second.images[2] ~= first.images[2], 'the thumbnail was drawn again')
  end)

  it('lists the recent files as text where the terminal shows no images', function()
    local dir, cache = project { { 'alpha.lua', CODE } }
    local shown = run(dir, cache, false)
    stop()
    assert.ok(shows(shown.lines, '1 alpha.lua'), 'alpha.lua is labeled with 1')
    assert.equal(#shown.images, 0)
  end)
end)
