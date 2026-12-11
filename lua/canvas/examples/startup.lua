--[[
startup - a startup screen of recent files, drawn with canvas.nvim

With canvas.nvim on the runtimepath, run :luafile % on this file in Neovim
0.10 or newer, or start Neovim with it:

  nvim -c 'lua require "canvas.examples.startup"'

The current window shows:

1. "Neovim" as a title in the font `canvas.font.default()` finds, in the
   logo's colors: "Neo" in its blue and "vim" in its green. Under it, the
   version and the working directory.
2. Up to six recent files as cards in a grid, as many to a row as the
   window's width allows and spread evenly over the rows, and only as many
   rows as its height holds. Each card is a thumbnail of the file's first
   lines, colored by treesitter the way the colorscheme colors them, and
   under it, the key that opens the file, its name, and its folder. Files
   under the working directory come first.
3. The keys: 1-6 open a card, e starts a new file, and q quits.

The keys and names are buffer text, so they stay readable, searchable, and
usable on a terminal without Kitty graphics, where the screen shows only
the text. The pictures are PNGs cached under stdpath('cache'), named by
everything that decides their pixels, so a later start shows them without
loading a font or drawing anything. Resizing the window or changing the
colorscheme draws the screen again.
--]]

local this_file = assert(debug.getinfo(1, 'S')).source:gsub('^@', '')

vim.o.rtp = '.,' .. vim.o.rtp
local Img = require 'canvas.vendor.img'
local canvas = require 'canvas'
local color = canvas.color

local CARDS = 6
local CARD_COLS, CARD_ROWS, GAP = 24, 7, 2
local TITLE_ROWS = 4
-- A thumbnail shows this many characters of each line, so every card's
-- text has the same size, whatever its file's line lengths.
local THUMB_CHARS = 44
-- Treesitter parses this many lines, far more than a card shows, so a block
-- the card cuts off, e.g. a long comment, still closes where the file does.
local PARSE_LINES = 400

--------------------------------------------------------------------------------
-- Colors
--------------------------------------------------------------------------------

--- @param name string
--- @return table
local function highlight(name) return vim.api.nvim_get_hl(0, { name = name, link = false }) end

--- @param c integer 0xRRGGBB, as `nvim_get_hl` reports it.
--- @param toward integer 0xRRGGBB.
--- @param amount number 0 keeps `c`, 1 gives `toward`.
--- @return integer
local function mix(c, toward, amount)
  local out = 0
  for _, shift in ipairs { 65536, 256, 1 } do
    local a, b = math.floor(c / shift) % 256, math.floor(toward / shift) % 256
    out = out + math.floor(a + (b - a) * amount + 0.5) * shift
  end
  return out
end

--- The screen's colors as 0xRRGGBB, from the colorscheme in use now.
--- @class startup.Palette
--- @field text integer
--- @field card integer A card's background.
--- @field border integer

--- @return startup.Palette
local function palette()
  local normal = highlight 'Normal'
  local bg = normal.bg or (vim.o.background == 'light' and 0xffffff or 0x1e1e2e)
  local text = normal.fg or (vim.o.background == 'light' and 0x202020 or 0xd0d0d0)
  return {
    text = text,
    card = mix(bg, text, 0.06),
    border = mix(bg, text, 0.2),
  }
end

--- @param pal startup.Palette
--- @return string
local function palette_key(pal) return ('%06x%06x%06x'):format(pal.text, pal.card, pal.border) end

--------------------------------------------------------------------------------
-- Pictures
--------------------------------------------------------------------------------

--- @type canvas.Font?
local loaded_font

--- The font, loaded on first use, so a start whose pictures are all cached
--- never pays for finding one.
--- @return canvas.Font
local function font()
  loaded_font = loaded_font or canvas.font.default()
  return loaded_font
end

--- @param img canvas.Image
--- @param path string
local function save(img, path)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ':h'), 'p')
  local f = assert(io.open(path, 'wb'))
  f:write(canvas.png.encode(img))
  f:close()
end

--- "Neovim" in the logo's colors: "Neo" in its blue, deepening to the
--- right, and "vim" in its green, the way the logo's two halves shade.
--- @param w integer Pixels.
--- @param h integer Pixels.
--- @return canvas.Image
local function draw_title(w, h)
  local img = canvas.image(w, h)
  local size = h * 0.8
  local width = font():measure('Neovim', { size = size })
  if width > w * 0.9 then
    size = size * w * 0.9 / width
    width = w * 0.9
  end
  local split = font():measure('Neo', { size = size }) / width
  local x0 = (w - width) / 2
  local fill = canvas.gradient.linear(x0, 0, x0 + width, 0, {
    { 0, color.int(0x16B0ED) },
    { split - 0.001, color.int(0x0F59B7) },
    { split + 0.001, color.int(0x88C649) },
    { 1, color.int(0x439E47) },
  })
  local opts = { font = font(), size = size, align = 'center', valign = 'middle' }
  img:text('Neovim', w / 2, h / 2, fill, opts)
  return img
end

--- The first lines of `path` as printable ASCII, with tabs as two spaces,
--- so each byte is one character cell of the thumbnail.
--- @param path string
--- @return string[]
local function head(path)
  local ok, lines = pcall(vim.fn.readfile, path, '', PARSE_LINES)
  if not ok then return {} end
  for i, line in ipairs(lines) do
    lines[i] = line:gsub('\t', '  '):gsub('[%c\128-\255]', '?')
  end
  return lines
end

--- The color of each character cell of `lines`, by row and 0-based column:
--- what the colorscheme gives its innermost treesitter capture, or nil for
--- plain text.
--- @param path string
--- @param lines string[]
--- @return table<integer, table<integer, integer>>
local function capture_colors(path, lines)
  local colors = {} --- @type table<integer, table<integer, integer>>
  local filetype = vim.filetype.match { filename = path, contents = lines }
  local lang = filetype and vim.treesitter.language.get_lang(filetype)
  if not lang then return colors end
  local src = table.concat(lines, '\n')
  local ok_parser, parser = pcall(vim.treesitter.get_string_parser, src, lang)
  local ok_query, query = pcall(vim.treesitter.query.get, lang, 'highlights')
  if not (ok_parser and parser and ok_query and query) then return colors end
  local tree = parser:parse()[1]
  for id, node in query:iter_captures(tree:root(), src) do
    local name = query.captures[id]
    local fg = highlight('@' .. name .. '.' .. lang).fg or highlight('@' .. name).fg
    if fg then
      local r0, c0, r1, c1 = node:range()
      for row = r0, math.min(r1, #lines - 1) do
        local cells = colors[row] or {}
        colors[row] = cells
        local last = row == r1 and c1 - 1 or #lines[row + 1] - 1
        for col = row == r0 and c0 or 0, last do
          cells[col] = fg
        end
      end
    end
  end
  return colors
end

--- @param path string
--- @param w integer Pixels.
--- @param h integer Pixels.
--- @param pal startup.Palette
--- @return canvas.Image
local function draw_card(path, w, h, pal)
  local img = canvas.image(w, h)
  local radius = math.min(w, h) * 0.08
  local outline = canvas.path():rounded_rect(0.5, 0.5, w - 1, h - 1, radius)
  img:fill_path(outline, color.int(pal.card))
  img:stroke_path(outline, color.int(pal.border), { width = 1 })

  local pad = math.floor(h * 0.08)
  local size = (w - 2 * pad) / (THUMB_CHARS * assert(font():advance(32, { size = 1 })))
  local advance = assert(font():advance(32, { size = size }))
  local line_h = font():metrics({ size = size }).line_height
  local lines = head(path)
  local colors = capture_colors(path, lines)
  local clip = canvas.path():rounded_rect(1, 1, w - 2, h - 2, radius)
  local shown = math.max(1, math.floor((h - 2 * pad) / line_h))
  for row = 1, math.min(shown, #lines) do
    local line = lines[row]:sub(1, THUMB_CHARS)
    local cells = colors[row - 1] or {}
    local col = 0
    while col < #line do
      local fg = cells[col] or pal.text
      local first = col
      while col < #line and (cells[col] or pal.text) == fg do
        col = col + 1
      end
      local text = line:sub(first + 1, col)
      if text:find '%S' then
        img:text(text, pad + first * advance, pad + (row - 1) * line_h, color.int(fg), {
          font = font(),
          size = size,
          clip = clip,
        })
      end
    end
  end
  return img
end

--- Where the picture that `key` describes is cached: a name derived from
--- everything that decides its pixels.
--- @param key string[]
--- @return string
local function cached(key)
  local name = vim.fn.sha256(table.concat(key, '\n')):sub(1, 24)
  return ('%s/canvas-startup/%s.png'):format(vim.fn.stdpath 'cache', name)
end

--- Delete the cached pictures nobody drew for a month, since a renamed file
--- or a retired colorscheme leaves its pictures behind.
local function prune()
  local dir = vim.fn.stdpath 'cache' .. '/canvas-startup'
  local month_ago = os.time() - 30 * 24 * 3600
  for name, kind in vim.fs.dir(dir) do
    local path = dir .. '/' .. name
    local stat = kind == 'file' and vim.uv.fs_stat(path)
    if stat and stat.mtime.sec < month_ago then os.remove(path) end
  end
end

--------------------------------------------------------------------------------
-- The screen
--------------------------------------------------------------------------------

--- The readable recent files, those under `cwd` first, at most `CARDS`.
--- @param cwd string
--- @return string[]
local function recent_files(cwd)
  local inside, outside = {}, {} --- @type string[], string[]
  for _, path in ipairs(vim.v.oldfiles) do
    local full = vim.fn.fnamemodify(path, ':p')
    if vim.fn.filereadable(full) == 1 then
      local list = vim.startswith(full, cwd .. '/') and inside or outside
      list[#list + 1] = full
    end
  end
  return vim.list_slice(vim.list_extend(inside, outside), 1, CARDS)
end

--- `text` cut to `width` display cells, keeping its end when `keep_end`.
--- @param text string
--- @param width integer
--- @param keep_end? boolean
--- @return string
local function fit(text, width, keep_end)
  if vim.fn.strdisplaywidth(text) <= width then return text end
  local n = vim.fn.strchars(text)
  if keep_end then return '…' .. vim.fn.strcharpart(text, n - width + 1) end
  return vim.fn.strcharpart(text, 0, width - 1) .. '…'
end

--- Lines of buffer text built from pieces placed at display columns, and
--- the highlights of those pieces.
--- @class startup.Page
--- @field lines string[]
--- @field marks {row: integer, col: integer, end_col: integer, hl: string}[]

--- @param page startup.Page
--- @param row integer 0-based.
--- @param col integer Display column; pieces of a row come left to right.
--- @param text string
--- @param hl? string
local function put(page, row, col, text, hl)
  for r = #page.lines, row do
    page.lines[r + 1] = page.lines[r + 1] or ''
  end
  local line = page.lines[row + 1]
  line = line .. string.rep(' ', col - vim.fn.strdisplaywidth(line))
  if hl then
    page.marks[#page.marks + 1] = { row = row, col = #line, end_col = #line + #text, hl = hl }
  end
  page.lines[row + 1] = line .. text
end

--- Running the example again starts a new screen, so remove the one before it.
if _G.__canvas_startup_stop then _G.__canvas_startup_stop() end

local cwd = vim.fn.getcwd()
local files = recent_files(cwd)
local graphics = Img.available()
local win = vim.api.nvim_get_current_win()
local buf = vim.api.nvim_create_buf(false, true)
local marks = vim.api.nvim_create_namespace 'canvas.example.startup'
local group = vim.api.nvim_create_augroup('CanvasStartup', { clear = true })
local placements = {} --- @type img.Image[]
-- How many cards the window has room for; the keys of the rest do nothing.
local visible = 0
local stopped = false

vim.bo[buf].bufhidden = 'wipe'
vim.bo[buf].filetype = 'canvas-startup'
vim.api.nvim_win_set_buf(win, buf)
for option, value in pairs {
  number = false,
  relativenumber = false,
  cursorline = false,
  signcolumn = 'no',
  foldcolumn = '0',
  list = false,
  wrap = false,
} do
  vim.api.nvim_set_option_value(option, value, { win = win, scope = 'local' })
end

--- Remove the screen's pictures and autocmds. A later run may call this after
--- the screen already stopped itself, so a second call does nothing.
local function stop()
  if stopped then return end
  stopped = true
  for _, placement in ipairs(placements) do
    placement:delete()
  end
  pcall(vim.api.nvim_del_augroup_by_id, group)
  if _G.__canvas_startup_stop == stop then rawset(_G, '__canvas_startup_stop', nil) end
end
_G.__canvas_startup_stop = stop

--- One picture of the screen: where it goes, in buffer cells, and how to
--- draw it when its cache misses.
--- @class startup.Picture
--- @field row integer
--- @field col integer
--- @field cols integer
--- @field rows integer
--- @field key string[]
--- @field draw fun(w: integer, h: integer, pal: startup.Palette): canvas.Image

--- Lay the screen out for the window's width: write its text, and return the
--- pictures that go with it, or none without graphics.
--- @return startup.Picture[]
local function layout()
  local width = vim.api.nvim_win_get_width(win)
  local height = vim.api.nvim_win_get_height(win)
  local thumb_rows = graphics and CARD_ROWS or 0
  local block = thumb_rows + 3
  local top = graphics and 1 + TITLE_ROWS + 2 or 4
  -- Spread the cards evenly over the rows they need, e.g. six on a window
  -- with room for five go three and three rather than five and one.
  local room = math.max(1, math.floor((width + GAP) / (CARD_COLS + GAP)))
  local per_row = math.max(1, math.ceil(#files / math.ceil(#files / room)))
  local card_rows = math.max(1, math.floor((height - top - 1) / block))
  visible = math.min(#files, per_row * card_rows)
  local span = per_row * CARD_COLS + (per_row - 1) * GAP
  local left = math.max(0, math.floor((width - span) / 2))
  local page = { lines = {}, marks = {} } --- @type startup.Page
  local pictures = {} --- @type startup.Picture[]

  --- Put `pieces`, each a text and its highlight, side by side at `row`,
  --- centered in the `cols` cells from `col`.
  --- @param row integer
  --- @param col integer
  --- @param cols integer
  --- @param pieces {[1]: string, [2]: string?}[]
  local function centered(row, col, cols, pieces)
    local total = 0
    for _, piece in ipairs(pieces) do
      total = total + vim.fn.strdisplaywidth(piece[1])
    end
    local at = col + math.max(0, math.floor((cols - total) / 2))
    for _, piece in ipairs(pieces) do
      put(page, row, at, piece[1], piece[2])
      at = at + vim.fn.strdisplaywidth(piece[1])
    end
  end

  if graphics then
    pictures[1] =
      { row = 1, col = left, cols = span, rows = TITLE_ROWS, key = { 'title' }, draw = draw_title }
  else
    centered(1, 0, width, { { 'Neovim', 'Title' } })
  end
  local v = vim.version()
  local version = ('v%d.%d.%d  '):format(v.major, v.minor, v.patch)
  local folder = fit(vim.fn.fnamemodify(cwd, ':~'), math.max(1, width - #version), true)
  centered(top - 2, 0, width, { { version .. folder, 'Comment' } })

  for i = 1, visible do
    local path = files[i]
    local row = top + math.floor((i - 1) / per_row) * block
    local col = left + (i - 1) % per_row * (CARD_COLS + GAP)
    if graphics then
      local stat = assert(vim.uv.fs_stat(path))
      pictures[#pictures + 1] = {
        row = row,
        col = col,
        cols = CARD_COLS,
        rows = CARD_ROWS,
        key = {
          'card',
          path,
          tostring(stat.mtime.sec),
          tostring(stat.mtime.nsec),
          tostring(stat.size),
        },
        draw = function(w, h, pal) return draw_card(path, w, h, pal) end,
      }
    end
    local name = fit(vim.fn.fnamemodify(path, ':t'), CARD_COLS - 2)
    centered(row + thumb_rows, col, CARD_COLS, { { tostring(i), 'Special' }, { ' ' .. name } })
    local folder = vim.fn.fnamemodify(path, ':~:.:h')
    folder = fit(folder == '.' and './' or folder .. '/', CARD_COLS, true)
    centered(row + thumb_rows + 1, col, CARD_COLS, { { folder, 'Comment' } })
  end

  local footer = top + math.ceil(visible / per_row) * block
  centered(
    footer,
    0,
    width,
    { { 'e', 'Special' }, { ' new file    ' }, { 'q', 'Special' }, { ' quit' } }
  )

  -- img.nvim finds a picture's screen cell with screenpos(), which clamps a
  -- column past the end of its line, so every line reaches the window's edge.
  for i, line in ipairs(page.lines) do
    page.lines[i] = line .. string.rep(' ', width - vim.fn.strdisplaywidth(line))
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, page.lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, marks, 0, -1)
  for _, m in ipairs(page.marks) do
    vim.api.nvim_buf_set_extmark(buf, marks, m.row, m.col, { end_col = m.end_col, hl_group = m.hl })
  end
  return pictures
end

--- Show `pictures`, drawing and caching those whose cache misses.
--- @param pictures startup.Picture[]
local function show(pictures)
  if stopped then return end
  local cw, ch = Img.cell_size()
  local pal = palette()
  local shared = {
    tostring(cw),
    tostring(ch),
    palette_key(pal),
    vim.g.canvas_font or vim.g.font or vim.o.guifont,
    tostring(assert(vim.uv.fs_stat(this_file)).mtime.sec),
  }
  for i, pic in ipairs(pictures) do
    local key = vim.list_extend(vim.list_extend({}, pic.key), shared)
    vim.list_extend(key, { tostring(pic.cols), tostring(pic.rows) })
    local path = cached(key)
    if not vim.uv.fs_stat(path) then save(pic.draw(pic.cols * cw, pic.rows * ch, pal), path) end
    placements[i] = placements[i] or Img.buffer { bufnr = buf }
    placements[i]:update {
      src = Img.file(path),
      row = pic.row,
      col = pic.col,
      width = pic.cols,
      height = pic.rows,
      under_floats = true,
    }
  end
  for i = #pictures + 1, #placements do
    placements[i]:delete()
    placements[i] = nil
  end
end

--- Lay the screen out again and show its pictures once the text is on screen.
local function draw()
  if stopped then return end
  local pictures = layout()
  if graphics then vim.schedule(function() show(pictures) end) end
end

for i, path in ipairs(files) do
  vim.keymap.set('n', tostring(i), function()
    if i <= visible then vim.cmd.edit(vim.fn.fnameescape(path)) end
  end, { buffer = buf })
end
vim.keymap.set('n', 'e', function() vim.cmd.enew() end, { buffer = buf })
vim.keymap.set('n', 'q', function() vim.cmd 'confirm qall' end, { buffer = buf })

vim.api.nvim_create_autocmd({ 'VimResized', 'ColorScheme' }, { group = group, callback = draw })
vim.api.nvim_create_autocmd(
  'BufWipeout',
  { group = group, buffer = buf, once = true, callback = stop }
)

draw()
if graphics then vim.schedule(prune) end
