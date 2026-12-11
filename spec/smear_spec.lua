local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local describe, it, pending = Test.describe, Test.it, Test.pending
local assert = Test.assert

local EXAMPLE = vim.fn.getcwd() .. '/lua/canvas/examples/smear.lua'
local CW, CH = 10, 20

--- One picture the smear placed: its box in editor cells, 0-based, and its
--- pixels.
--- @class spec.Frame
--- @field row integer
--- @field col integer
--- @field width integer
--- @field height integer
--- @field zindex integer
--- @field image canvas.Image

--- @class spec.Smear
--- @field frames spec.Frame[] Every picture placed, in order.
--- @field shown boolean Whether a picture is on screen now.

--- Start the smear over a buffer of 30 lines, with the display module
--- stubbed and the cursor at `row`, `col` (1-based row, 0-based column),
--- and wait for its first frame.
--- @param row integer
--- @param col integer
--- @return spec.Smear
local function start(row, col)
  local state = { frames = {}, shown = false } --- @type spec.Smear
  local box = { row = 0, col = 0, width = 0, height = 0, zindex = 0 }
  local stub = {
    available = function() return true end,
    cell_size = function() return CW, CH end,
    rgba = function(bytes, w, h) return { bytes = bytes, width = w, height = h } end,
    editor = function()
      return {
        update = function(_, opts)
          for _, field in ipairs { 'row', 'col', 'width', 'height', 'zindex' } do
            box[field] = opts[field] or box[field]
          end
          if opts.src then
            state.shown = true
            state.frames[#state.frames + 1] = {
              row = box.row,
              col = box.col,
              width = box.width,
              height = box.height,
              zindex = box.zindex,
              image = canvas.image.from_bytes(opts.src.width, opts.src.height, opts.src.bytes),
            }
          end
        end,
        delete = function() state.shown = false end,
      }
    end,
  }
  local lines = {}
  for i = 1, 200 do
    lines[i] = string.rep('word ', 12)
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { row, col })

  local saved = package.loaded['canvas.vendor.img']
  package.loaded['canvas.vendor.img'] = stub
  local ok, err = pcall(dofile, EXAMPLE)
  package.loaded['canvas.vendor.img'] = saved
  assert.ok(ok, tostring(err))
  assert.ok(vim.wait(1000, function() return #state.frames > 0 end), 'the smear drew a frame')
  return state
end

local function stop()
  if _G.__canvas_smear_stop then _G.__canvas_smear_stop() end
end

--- Move the cursor and fire the event a session would; `nvim -l` never
--- fires CursorMoved itself.
--- @param row integer
--- @param col integer
local function move(row, col)
  vim.api.nvim_win_set_cursor(0, { row, col })
  vim.api.nvim_exec_autocmds('CursorMoved', {})
end

--- Wait until no frame has arrived for 150 ms, i.e. the animation is over.
--- @param state spec.Smear
local function settle(state)
  local count, since = #state.frames, vim.uv.hrtime()
  local settled = vim.wait(3000, function()
    if #state.frames ~= count then
      count, since = #state.frames, vim.uv.hrtime()
    end
    return vim.uv.hrtime() - since > 150e6
  end, 10)
  assert.ok(settled, 'the animation settled')
end

--- @param frame spec.Frame
--- @param x integer
--- @param y integer
--- @return integer
local function alpha(frame, x, y)
  local data = frame.image:bytes()
  return data:byte((y * frame.image.w + x) * 4 + 4)
end

--- The frame's inked pixels, as `x, y, alpha` triples in editor pixels.
--- @param frame spec.Frame
--- @return {[1]: integer, [2]: integer, [3]: integer}[]
local function ink(frame)
  local out = {}
  for y = 0, frame.image.h - 1 do
    for x = 0, frame.image.w - 1 do
      local a = alpha(frame, x, y)
      if a > 0 then out[#out + 1] = { frame.col * CW + x, frame.row * CH + y, a } end
    end
  end
  return out
end

--- How many visible pixels after frame `from` are fire-colored, i.e. far
--- redder than they are blue, which the cursor's gray never is.
--- @param state spec.Smear
--- @param from integer
--- @return integer
local function fiery(state, from)
  local count = 0
  for i = from + 1, #state.frames do
    local data = state.frames[i].image:bytes()
    for at = 1, #data, 4 do
      local r, _, b, a = data:byte(at, at + 3)
      if a > 30 and r - b > 80 then count = count + 1 end
    end
  end
  return count
end

--- Asserts that `frame` is a full block on editor cell `row`, `col`.
--- @param frame spec.Frame
--- @param row integer
--- @param col integer
local function assert_block(frame, row, col)
  assert.deep_equal({ frame.row, frame.col, frame.width, frame.height }, { row, col, 1, 1 })
  for y = 0, CH - 1 do
    for x = 0, CW - 1 do
      assert.equal(alpha(frame, x, y), 255)
    end
  end
end

describe('smear example', function()
  -- Neovim 0.10 runs `nvim -l` without a screen view: each window scrolls to
  -- keep the cursor's line on its top row, so every cursor lands on row 0.
  if vim.fn.has 'nvim-0.11' == 0 then
    pending 'needs a screen view, which nvim -l keeps from Neovim 0.11'
    return
  end

  it('leaves the cursor alone on a terminal without images', function()
    local before = vim.o.guicursor
    local saved, notify = package.loaded['canvas.vendor.img'], vim.notify
    local warned = false
    package.loaded['canvas.vendor.img'] = { available = function() return false end }
    vim.notify = function() warned = true end
    local ok, err = pcall(dofile, EXAMPLE)
    package.loaded['canvas.vendor.img'], vim.notify = saved, notify
    local started = _G.__canvas_smear_stop ~= nil
    stop()
    assert.ok(ok, tostring(err))
    assert.ok(warned, 'it says why')
    assert.equal(started, false)
    assert.equal(vim.o.guicursor, before)
  end)

  it('hides the terminal cursor while it runs, and restores it', function()
    local before = vim.o.guicursor
    start(3, 5)
    local hidden = vim.o.guicursor
    local hl = vim.api.nvim_get_hl(0, { name = 'CanvasSmearHidden' })
    stop()
    assert.contains(hidden, 'CanvasSmearHidden')
    assert.equal(hl.blend, 100)
    assert.equal(vim.o.guicursor, before)
  end)

  it('rests as a block on the cursor cell, below the text', function()
    local state = start(3, 5)
    settle(state)
    stop()
    local last = state.frames[#state.frames]
    assert_block(last, 2, 5)
    assert.ok(last.zindex < 0, 'the text draws over the block')
  end)

  it('smears across the cells between a jump', function()
    local state = start(2, 10)
    settle(state)
    local before = #state.frames
    move(22, 10)
    settle(state)
    stop()
    -- The longest solid run down the cursor's column, in cells, i.e. how far
    -- the smear stretched at its longest.
    local longest = 0
    for i = before + 1, #state.frames do
      local f = state.frames[i]
      local x, run = 10 * CW + CW / 2 - f.col * CW, 0
      for row = 0, f.height - 1 do
        run = alpha(f, x, row * CH + CH / 2) > 200 and run + 1 or 0
        longest = math.max(longest, run)
      end
    end
    assert.ok(longest >= 5, ('the smear stretched over %d cells of a 20-cell jump'):format(longest))
  end)

  it('settles on the new cell and stops drawing', function()
    local state = start(2, 10)
    settle(state)
    move(22, 10)
    settle(state)
    local count = #state.frames
    vim.wait(200)
    stop()
    assert_block(state.frames[#state.frames], 21, 10)
    assert.equal(#state.frames, count)
  end)

  it('sheds particles that leave the cursor column', function()
    local state = start(2, 10)
    settle(state)
    local before = #state.frames
    move(22, 10)
    settle(state)
    stop()
    local outside = 0
    for i = before + 1, #state.frames do
      for _, p in ipairs(ink(state.frames[i])) do
        if p[1] < 10 * CW or p[1] >= 11 * CW then outside = outside + 1 end
      end
    end
    assert.ok(outside > 0, 'particles drift beside the vertical smear')
  end)

  it('inverts the character under the cursor only once the block covers it', function()
    local state = start(2, 10)
    settle(state)
    local marks = vim.api.nvim_create_namespace 'canvas.example.smear'
    local function inverted()
      return #vim.api.nvim_buf_get_extmarks(0, marks, { 21, 10 }, { 21, 10 }, {}) > 0
    end
    move(22, 10)
    local during = inverted()
    settle(state)
    local after = inverted()
    stop()
    assert.equal(during, false)
    assert.equal(after, true)
  end)

  it('trails fire behind a long jump', function()
    local state = start(2, 10)
    settle(state)
    local before = #state.frames
    move(22, 10)
    settle(state)
    stop()
    assert.ok(fiery(state, before) > 20, 'embers glow red and orange')
  end)

  it('sheds plain particles on a short jump', function()
    local state = start(10, 10)
    settle(state)
    local before = #state.frames
    move(14, 10)
    settle(state)
    stop()
    assert.ok(#state.frames > before + 2, 'the short jump animated')
    assert.equal(fiery(state, before), 0)
  end)

  it('follows the text when the sign column widens without a cursor move', function()
    local state = start(5, 10)
    settle(state)
    vim.wo.signcolumn = 'yes'
    vim.cmd.redraw()
    settle(state)
    local col = vim.fn.screenpos(0, 5, 11).col - 1
    local count = #state.frames
    vim.cmd.redraw()
    vim.wait(100)
    local redrawn = #state.frames
    vim.wo.signcolumn = 'auto'
    stop()
    assert.equal(col, 12)
    assert_block(state.frames[#state.frames], 4, col)
    assert.equal(redrawn, count, 'a redraw that moves nothing draws no frame')
  end)

  it('waits for the view to scroll before chasing a jump off screen', function()
    local state = start(2, 10)
    settle(state)
    local before = #state.frames
    move(150, 10)
    vim.wait(50)
    vim.cmd.redraw()
    settle(state)
    local screen = vim.fn.screenpos(0, 150, 11)
    stop()
    for i = before + 1, #state.frames do
      assert.ok(state.frames[i].col >= 7, 'no frame heads for the top-left corner')
    end
    assert_block(state.frames[#state.frames], screen.row - 1, screen.col - 1)
  end)

  it('steps to a neighboring cell without smearing', function()
    local state = start(5, 10)
    settle(state)
    local before = #state.frames
    move(5, 11)
    settle(state)
    stop()
    assert.ok(#state.frames > before, 'the cursor was drawn again')
    for i = before + 1, #state.frames do
      assert_block(state.frames[i], 4, 11)
    end
  end)

  it('draws a bar in insert mode', function()
    local state = start(5, 10)
    settle(state)
    local get_mode = vim.api.nvim_get_mode
    vim.api.nvim_get_mode = function() return { mode = 'i', blocking = false } end
    vim.api.nvim_exec_autocmds('ModeChanged', { pattern = 'n:i' })
    settle(state)
    vim.api.nvim_get_mode = get_mode
    stop()
    local last = state.frames[#state.frames]
    local inked_columns = 0
    for x = 0, CW - 1 do
      if alpha(last, x, CH / 2) > 127 then inked_columns = inked_columns + 1 end
    end
    assert.ok(
      inked_columns >= 1 and inked_columns <= CW / 2,
      ('the bar is %d of %d columns wide'):format(inked_columns, CW)
    )
  end)

  it('smears to the command line and back', function()
    local state = start(5, 10)
    settle(state)
    local marks = vim.api.nvim_create_namespace 'canvas.example.smear'
    local get_mode, getcmdscreenpos = vim.api.nvim_get_mode, vim.fn.getcmdscreenpos
    vim.api.nvim_get_mode = function() return { mode = 'c', blocking = false } end
    vim.fn.getcmdscreenpos = function() return 2 end
    local before = #state.frames
    vim.api.nvim_exec_autocmds('CmdlineEnter', {})
    local marked = #vim.api.nvim_buf_get_extmarks(0, marks, 0, -1, {})
    settle(state)
    local on_cmdline = state.frames[#state.frames]
    local marked_there = #vim.api.nvim_buf_get_extmarks(0, marks, 0, -1, {})
    local tallest = 0
    for i = before + 1, #state.frames do
      tallest = math.max(tallest, state.frames[i].height)
    end
    local hidden = vim.o.guicursor
    vim.api.nvim_get_mode, vim.fn.getcmdscreenpos = get_mode, getcmdscreenpos
    vim.api.nvim_exec_autocmds('CmdlineLeave', {})
    settle(state)
    local back = state.frames[#state.frames]
    stop()
    assert.equal(marked, 0)
    assert.equal(marked_there, 0)
    assert.ok(tallest >= 5, 'the cursor smeared down to the command line')
    assert_block(on_cmdline, vim.o.lines - math.max(vim.o.cmdheight, 1), 1)
    assert.contains(hidden, 'c-ci-cr')
    assert_block(back, 4, 10)
  end)

  it('redraws the buffer when it leaves for the command line', function()
    local state = start(5, 10)
    settle(state)
    local get_mode = vim.api.nvim_get_mode
    local redraws = 0
    vim.api.nvim_get_mode = function() return { mode = 'c', blocking = false } end
    vim.cmd.redraw = function() redraws = redraws + 1 end
    vim.api.nvim_exec_autocmds('CmdlineEnter', {})
    vim.api.nvim_get_mode = get_mode
    vim.cmd.redraw = nil
    stop()
    assert.ok(redraws > 0, 'the character it left is drawn again')
  end)
end)
