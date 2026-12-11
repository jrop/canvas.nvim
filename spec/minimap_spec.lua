local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local describe, it, pending = Test.describe, Test.it, Test.pending
local assert = Test.assert

--- Draw the minimap over a buffer holding `lines`, with the display
--- module stubbed, and return the frame it showed as an image. With
--- `cursor_line`, the cursor is moved there (centering it) after the
--- first frame, and the frame from that later draw is returned.
--- @param lines string[]
--- @param cursor_line? integer
--- @return canvas.Image
local function drawn(lines, cursor_line)
  local captured --- @type {bytes: string, w: integer, h: integer}?
  local stub = {
    available = function() return true end,
    cell_size = function() return 10, 20 end,
    rgba = function(bytes, w, h)
      captured = { bytes = bytes, w = w, h = h }
      return bytes
    end,
    window = function()
      return {
        update = function() end,
        delete = function() end,
      }
    end,
  }
  local saved_img = package.loaded['canvas.vendor.img']
  package.loaded['canvas.vendor.img'] = stub

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_set_current_buf(buf)

  local ok, err = pcall(dofile, 'lua/canvas/examples/minimap.lua')
  local flushed = ok and vim.wait(500, function() return captured ~= nil end)
  if flushed and cursor_line then
    local first = captured
    -- With no UI attached, 0.10 skips `:redraw`, so nothing recomputes the
    -- bottom line a jump moved; centering with `zz` recomputes it. Neovim
    -- fires CursorMoved from its main loop, which `nvim -l` never enters,
    -- so fire the event a session would.
    vim.cmd(('normal! %dGzz'):format(cursor_line))
    vim.api.nvim_exec_autocmds('CursorMoved', { buffer = buf })
    flushed = vim.wait(500, function() return captured ~= first end)
  end
  if _G.__canvas_minimap_stop then _G.__canvas_minimap_stop() end
  package.loaded['canvas.vendor.img'] = saved_img
  assert.ok(ok, tostring(err))
  assert.ok(flushed, 'minimap drew a frame')
  local cap = captured --[[@as {bytes: string, w: integer, h: integer}]]
  return canvas.image.from_bytes(cap.w, cap.h, cap.bytes)
end

--- The widest run of bright pixels in any row, the bright pixel count,
--- the rightmost bright column, and the count of rows with bright ink.
--- @param img canvas.Image
--- @return integer best
--- @return integer count
--- @return integer maxx
--- @return integer inked_rows
local function bright_stats(img)
  local data = img:bytes()
  local best, count, maxx, inked_rows = 0, 0, -1, 0
  for y = 0, img.h - 1 do
    local run, row_ink = 0, false
    for x = 0, img.w - 1 do
      local at = (y * img.w + x) * 4
      if data:byte(at + 1) > 120 and data:byte(at + 2) > 120 then
        run = run + 1
        count = count + 1
        row_ink = true
        maxx = math.max(maxx, x)
        best = math.max(best, run)
      else
        run = 0
      end
    end
    if row_ink then inked_rows = inked_rows + 1 end
  end
  return best, count, maxx, inked_rows
end

--- The rightmost bright column at or below row `y0`.
--- @param img canvas.Image
--- @param y0 integer
--- @return integer
local function bright_maxx_below(img, y0)
  local data = img:bytes()
  local maxx = -1
  for y = y0, img.h - 1 do
    for x = 0, img.w - 1 do
      local at = (y * img.w + x) * 4
      if data:byte(at + 1) > 120 and data:byte(at + 2) > 120 then maxx = math.max(maxx, x) end
    end
  end
  return maxx
end

describe('minimap example', function()
  local ok_font = pcall(canvas.font.default)
  if not ok_font then
    pending 'needs a discoverable font'
    return
  end

  it('draws mini text, not bars, for a dense buffer', function()
    local lines = {}
    for i = 1, 150 do
      lines[i] = string.rep('local x = 0123456789 ', 4)
    end
    local img = drawn(lines)
    local best, count, maxx = bright_stats(img)
    assert.ok(count >= 100, ('bright ink is %d pixels'):format(count))
    assert.ok(best <= 20, ('widest bright run is %d pixels (solid bars?)'):format(best))
    assert.ok(img.w >= 170 and img.w <= 200, ('map is %d pixels wide'):format(img.w))
    assert.ok(maxx >= img.w * 0.8, ('text reaches column %d of %d'):format(maxx, img.w))
  end)

  it('stacks many short lines at the font line height without overlap', function()
    local lines = {}
    for i = 1, 150 do
      lines[i] = 'local x = 1'
    end
    local img = drawn(lines)
    local _, count, maxx, inked_rows = bright_stats(img)
    assert.ok(count >= 30, ('bright ink is %d pixels'):format(count))
    assert.ok(maxx >= 28, ('text reaches column %d'):format(maxx))
    assert.ok(img.w >= 170 and img.w <= 200, ('map is %d pixels wide'):format(img.w))
    assert.ok(
      inked_rows < img.h * 0.9,
      ('%d of %d rows inked (lines overlap?)'):format(inked_rows, img.h)
    )
  end)

  it('keeps the scrolled viewport in view at the bottom of the strip', function()
    local lines = {}
    for i = 1, 400 do
      lines[i] = i <= 199 and 'local x = 1' or string.rep('local x = 0123456789 ', 4)
    end
    local img = drawn(lines, 350)
    local maxx = bright_maxx_below(img, math.floor(img.h * 2 / 3))
    assert.ok(maxx >= img.w * 0.8, ('bottom third reaches column %d of %d'):format(maxx, img.w))
  end)

  it('draws text filling its lines for a sparse buffer', function()
    local lines = {}
    for i = 1, 20 do
      lines[i] = 'local x = 1'
    end
    local img = drawn(lines)
    local _, count = bright_stats(img)
    assert.ok(count >= 4000, ('bright ink is %d pixels'):format(count))
  end)
end)
