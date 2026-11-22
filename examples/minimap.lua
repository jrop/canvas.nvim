--[[
minimap - a code minimap of this window's buffer, drawn with canvas.nvim

Open this file and run :luafile % in Neovim 0.10 or newer, on a terminal with
Kitty graphics support, such as kitty, Ghostty, or WezTerm. The example draws a
minimap of the current window's buffer along the window's right edge:

1. Each source line is drawn with canvas's built-in 8x8 font at a scale that
   fits the whole buffer into the window's height, colored by the foreground
   its treesitter capture gets from the colorscheme.
2. The lines in view show as a lighter band, which follows <C-e>, <C-d>, G, and
   the other scroll motions. The cursor's line uses the CursorLine background.
3. Editing the buffer or changing the colorscheme redraws the map, and resizing
   the window resizes it. The glyph layer is cached, so scrolling and moving
   the cursor only repaint the band and the cursor line.

The map is a window image, so it stays fixed to the window while the text
scrolls under it. It covers the window's rightmost cells, so long lines run
beneath it, but floats such as notifications stay on top of it. Closing the
window (:q) or deleting the buffer (:bd) removes it, and so does running
:luafile % again, which starts a fresh map in its place.
--]]

-- `:luafile` normally names the chunk `@/abs/path`, but a runner that executes
-- the file as a string chunk names it `/abs/path` with no `@`. Strip the marker
-- only when it is present, so an absolute path stays absolute.
local chunk = debug.getinfo(1, 'S')
local source = (chunk and chunk.source or ''):gsub('^@', '')
local root = vim.fn.fnamemodify(source, ':p:h:h')
if root ~= '' then
  package.path = ('%s/lua/?.lua;%s/lua/?/init.lua;%s'):format(root, root, package.path)
end

local Img = require 'canvas.vendor.img'
local canvas = require 'canvas'
local color = canvas.color

if not Img.available() then
  vim.notify('examples/minimap.lua needs a terminal with Kitty graphics', vim.log.levels.WARN)
  return
end

-- The map is this many cells wide. Wider buffers are cut off at MAP_CHARS so
-- the glyphs do not get too thin to see; the map is a preview, not a wrap.
local MAP_COLS = 18
local MAP_CHARS = 72
-- Below these, a line gets less than about two pixels of height or a glyph
-- gets less than a quarter pixel of width; draw a colored bar in that case.
local TEXT_MIN_LINE = 2
local TEXT_MIN_SCALE = 0.22

local FONT = canvas.font.default
local ADVANCE = assert(FONT.glyphs[32]).advance
local FONT_HEIGHT = FONT.height

--------------------------------------------------------------------------------
-- Colors
--------------------------------------------------------------------------------

--- @param c integer One channel, 0-255.
--- @return integer
local function toward_white(c) return c + math.floor((255 - c) * 0.18) end

--- @param c integer 0xRRGGBB, as `nvim_get_hl` reports it.
--- @return integer r
--- @return integer g
--- @return integer b
local function channels(c) return math.floor(c / 65536) % 256, math.floor(c / 256) % 256, c % 256 end

--- @param name string
--- @return table
local function highlight(name) return vim.api.nvim_get_hl(0, { name = name, link = false }) end

--- The map's base colors, from the colorscheme in use now.
--- @class Palette
--- @field text canvas.Color Text without a highlight of its own.
--- @field background canvas.Color
--- @field band canvas.Color The background of the lines in view.
--- @field cursor canvas.Color The background of the cursor's line.

--- @return Palette
local function palette()
  local normal = highlight 'Normal'
  local r, g, b = channels(normal.bg or 0x1e1e2e)
  local band_r, band_g, band_b = toward_white(r), toward_white(g), toward_white(b)
  -- A colorscheme can mark the cursor line without a background, e.g. with an
  -- underline; then lighten the band once more so the line still stands out.
  local cursor_bg = highlight('CursorLine').bg
  return {
    text = color.int(normal.fg or 0xc0c0c0),
    background = color.rgb(r, g, b),
    band = color.rgb(band_r, band_g, band_b),
    cursor = cursor_bg and color.int(cursor_bg)
      or color.rgb(toward_white(band_r), toward_white(band_g), toward_white(band_b)),
  }
end

-- Highlight names are looked up for every capture in every redraw of the
-- glyph layer. A colorscheme change clears this table.
local fg_cache = {}
--- @param name string
--- @param lang string
--- @return canvas.Color?
local function capture_color(name, lang)
  local key = name .. '\0' .. lang
  local cached = fg_cache[key]
  if cached == nil then
    local group = '@' .. name .. '.' .. lang
    local fg = highlight(group).fg or highlight('@' .. name).fg
    cached = fg and color.int(fg) or false
    fg_cache[key] = cached
  end
  return cached or nil
end

--------------------------------------------------------------------------------
-- The text layer
--------------------------------------------------------------------------------

--- The visible text of a cell, with every byte of a multi-byte character
--- reduced to `?`, so a run's glyph advances stay aligned with its columns.
--- @param line string
--- @param col integer 0-based byte column.
--- @return string?
local function cell_text(line, col)
  local ch = line:sub(col + 1, col + 1)
  if ch == '' or ch:match '%s' then return nil end
  return ch:byte() < 128 and ch or '?'
end

--- The buffer's text as runs of one color, plus the per-cell colors and the
--- lines themselves. Runs skip whitespace; their column is absolute, so the
--- spaces stay as gaps.
--- @param buf integer
--- @param text canvas.Color
--- @return { row: integer, col: integer, text: string, color: canvas.Color }[]
--- @return string[]
--- @return table<integer, table<integer, canvas.Color>>
local function runs_for(buf, text)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local colored = {} --- @type table<integer, table<integer, canvas.Color>>
  for row = 0, #lines - 1 do
    local line, cells = lines[row + 1], {}
    for col = 0, math.min(#line, MAP_CHARS) - 1 do
      if cell_text(line, col) then cells[col] = text end
    end
    colored[row] = cells
  end

  local lang = vim.bo[buf].filetype
  if lang == '' then lang = 'lua' end
  if vim.treesitter and vim.treesitter.get_parser then
    local ok_parser, parser = pcall(vim.treesitter.get_parser, buf, lang)
    local ok_query, query = pcall(vim.treesitter.query.get, lang, 'highlights')
    if ok_parser and parser and ok_query and query then
      local ok_parse, trees = pcall(function() return parser:parse() end)
      local tree = ok_parse and trees and trees[1]
      if tree then
        pcall(function()
          for id, node in query:iter_captures(tree:root(), buf) do
            local captured = capture_color(query.captures[id], lang)
            if captured then
              local start_row, start_col, end_row, end_col = node:range()
              for row = start_row, end_row do
                local cells = colored[row]
                if cells then
                  local first = row == start_row and start_col or 0
                  local last = row == end_row and end_col - 1 or MAP_CHARS - 1
                  last = math.min(last, #lines[row + 1] - 1, MAP_CHARS - 1)
                  for col = first, last do
                    if cells[col] then cells[col] = captured end
                  end
                end
              end
            end
          end
        end)
      end
    end
  end

  local runs = {} --- @type { row: integer, col: integer, text: string, color: canvas.Color }[]
  for row = 0, #lines - 1 do
    local line, cells = lines[row + 1], colored[row]
    local limit = math.min(#line, MAP_CHARS)
    local col = 0
    while col < limit do
      local c = cells[col]
      if not c then
        col = col + 1
      else
        local first, parts = col, {}
        while col < limit and cells[col] == c do
          parts[#parts + 1] = cell_text(line, col) --[[@as string]]
          col = col + 1
        end
        runs[#runs + 1] = { row = row, col = first, text = table.concat(parts), color = c }
      end
    end
  end
  return runs, lines, colored
end

--- @param content canvas.Image
--- @param runs { row: integer, col: integer, text: string, color: canvas.Color }[]
--- @param line_h number
--- @param scale number
local function draw_runs(content, runs, line_h, scale)
  for _, run in ipairs(runs) do
    content:text(run.text, run.col * ADVANCE * scale, run.row * line_h, run.color, {
      font = FONT,
      scale = scale,
    })
  end
end

--- A dense buffer cannot show glyphs: at one pixel per line the font becomes a
--- blur. Draw one thin bar per non-blank line instead, in its first color.
--- @param content canvas.Image
--- @param lines string[]
--- @param colored table<integer, table<integer, canvas.Color>>
--- @param line_h number
--- @param scale number
local function draw_bars(content, lines, colored, line_h, scale)
  local paths, order = {}, {} --- @type table<canvas.Color, canvas.Path>, canvas.Color[]
  for row = 0, #lines - 1 do
    local line, cells = lines[row + 1], colored[row]
    local c
    for col = 0, math.min(#line, MAP_CHARS) - 1 do
      if cells[col] then
        c = cells[col]
        break
      end
    end
    if c then
      local path = paths[c]
      if not path then
        path = canvas.path()
        paths[c] = path
        order[#order + 1] = c
      end
      --- @type number
      local width = math.max(1, math.min(#line, MAP_CHARS) * ADVANCE * scale)
      path:rect(0, row * line_h, width, math.max(0.5, line_h * 0.8))
    end
  end
  for _, c in ipairs(order) do
    content:fill_path(paths[c], c)
  end
end

--------------------------------------------------------------------------------
-- The map
--------------------------------------------------------------------------------

-- The map image and its glyph layer. A scroll or cursor move reuses both; a
-- resize, edit, or colorscheme change rebuilds what that change invalidated.
local cache = {
  map = nil, --- @type canvas.Image?
  content = nil, --- @type canvas.Image?
  content_key = nil, --- @type string?
}

--- @param buf integer
--- @param info table The current `getwininfo()` entry.
--- @param cursor integer 0-based.
--- @param pal Palette
--- @param cw integer
--- @param ch integer
--- @return canvas.Image?
--- @return integer cells
local function make_map(buf, info, cursor, pal, cw, ch)
  local text_width = info.width - info.textoff
  local cells = math.min(MAP_COLS, text_width) --[[@as integer]]
  if cells < 1 or info.height < 1 then return nil, 0 end

  local map_w, map_h = cells * cw, info.height * ch
  local line_count = vim.api.nvim_buf_line_count(buf)
  local line_h = map_h / line_count
  local scale = math.min(1.0, map_w / (MAP_CHARS * ADVANCE), line_h / FONT_HEIGHT)
  local text_mode = line_h >= TEXT_MIN_LINE and scale >= TEXT_MIN_SCALE

  if not cache.map or cache.map.w ~= map_w or cache.map.h ~= map_h then
    cache.map = canvas.image(map_w, map_h)
  end
  local map = cache.map
  map:fill(pal.background)

  local top = math.max(0, info.topline - 1)
  local bottom = math.min(line_count - 1, info.botline - 1)
  if bottom >= top then
    local band_y, band_h = top * line_h, (bottom - top + 1) * line_h
    local band = canvas.path():rect(0, band_y, map_w, band_h)
    -- Fade the band's top and bottom edges into the map, the way a viewport
    -- indicator shades the lines it covers without a hard border.
    local ramp = math.min(3, band_h / 4)
    if ramp < 1 then
      map:fill_path(band, pal.band)
    else
      local fade = color.rgb(pal.band.r, pal.band.g, pal.band.b, 0)
      map:fill_path(
        band,
        canvas.gradient.linear(0, band_y, 0, band_y + band_h, {
          { 0, fade },
          { ramp / band_h, pal.band },
          { 1 - ramp / band_h, pal.band },
          { 1, fade },
        })
      )
    end
  end
  local cursor_row = math.max(0, math.min(line_count - 1, cursor))
  map:fill_path(canvas.path():rect(0, cursor_row * line_h, map_w, line_h), pal.cursor)

  local key = table.concat({
    vim.api.nvim_buf_get_changedtick(buf),
    map_w,
    map_h,
    line_h,
    scale,
    text_mode and 1 or 0,
    vim.g.colors_name or '',
  }, ',')
  if cache.content_key ~= key then
    local runs, lines, colored = runs_for(buf, pal.text)
    local content = canvas.image(map_w, map_h)
    if text_mode then
      draw_runs(content, runs, line_h, scale)
    else
      draw_bars(content, lines, colored, line_h, scale)
    end
    cache.content, cache.content_key = content, key
  end
  if cache.content then map:draw(cache.content, 0, 0) end
  return map, cells
end

--------------------------------------------------------------------------------
-- Redraw bookkeeping
--------------------------------------------------------------------------------

-- Running the example again starts a new map, so remove the one before it.
if _G.__canvas_minimap_stop then _G.__canvas_minimap_stop() end

local buf = vim.api.nvim_get_current_buf()
local win = vim.api.nvim_get_current_win()
local placement = Img.window { win = win }
local redraws = vim.api.nvim_create_namespace 'canvas.example.minimap'
local group = vim.api.nvim_create_augroup('CanvasMinimap', { clear = true })

-- What the map last showed: the text's version, the lines in view, and the
-- window's size and text columns. Most redraws (a cursor move) change none.
local shown = ''
local stopped = false

--- Remove the map and everything that redraws it. A later run may call this
--- after the map already stopped itself, so a second call does nothing.
local function stop()
  if stopped then return end
  stopped = true
  placement:delete()
  vim.api.nvim_set_decoration_provider(redraws, {})
  pcall(vim.api.nvim_del_augroup_by_id, group)
  if _G.__canvas_minimap_stop == stop then rawset(_G, '__canvas_minimap_stop', nil) end
end
_G.__canvas_minimap_stop = stop

local draw = vim.schedule_wrap(function()
  if stopped then return end
  -- The window can close, or show another buffer after :edit, and :bdelete
  -- unloads the buffer before the window lets go of it. Then the map has
  -- nothing left to show.
  if
    not vim.api.nvim_win_is_valid(win)
    or vim.api.nvim_win_get_buf(win) ~= buf
    or not vim.api.nvim_buf_is_loaded(buf)
  then
    return stop()
  end

  local info = vim.fn.getwininfo(win)[1]
  local cursor = vim.api.nvim_win_get_cursor(win)[1] - 1
  local cw, ch = Img.cell_size()
  local state = table.concat({
    vim.api.nvim_buf_get_changedtick(buf),
    cursor,
    info.topline,
    info.botline,
    info.width,
    info.height,
    info.textoff,
    cw,
    ch,
    vim.g.colors_name or '',
  }, ',')
  if state == shown then return end

  local pal = palette()
  local map, cells = make_map(buf, info, cursor, pal, cw, ch)
  if not map then return end
  shown = state
  local text_width = info.width - info.textoff
  placement:update {
    src = Img.rgba(map:bytes(), map.w, map.h),
    row = 0,
    col = math.max(0, text_width - cells),
    width = cells,
    height = info.height,
    -- Notifications and other floats stay readable on top of the map.
    under_floats = true,
  }
end)

-- Most changes redraw the window: a scroll, an edit, and a sign column opening,
-- which fires no autocmd. So check after each redraw of the window, once the
-- redraw is done.
vim.api.nvim_set_decoration_provider(redraws, {
  on_win = function(_, winid)
    if winid == win then vim.schedule(draw) end
  end,
})

-- Moving the cursor does not always redraw the window, so follow it directly.
vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI' }, {
  group = group,
  buffer = buf,
  callback = draw,
})

-- A new colorscheme changes every pixel but nothing `shown` records, so forget
-- the text layer and draw it again.
vim.api.nvim_create_autocmd('ColorScheme', {
  group = group,
  callback = function()
    fg_cache = {}
    cache.content_key, shown = nil, ''
    draw()
  end,
})

-- A resize changes the map's dimensions without changing the buffer or cursor.
-- A terminal resize fires VimResized, while moving a split fires only
-- WinResized, so follow both.
vim.api.nvim_create_autocmd({ 'VimResized', 'WinResized' }, { group = group, callback = draw })
vim.api.nvim_create_autocmd('WinClosed', {
  group = group,
  pattern = tostring(win),
  once = true,
  callback = stop,
})
vim.api.nvim_create_autocmd('BufWipeout', {
  group = group,
  buffer = buf,
  once = true,
  callback = stop,
})

draw()
