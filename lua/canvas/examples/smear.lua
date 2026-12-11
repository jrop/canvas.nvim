--[[
smear - a cursor that smears between jumps and sheds particles, drawn with
canvas.nvim

With canvas.nvim on the runtimepath, run :luafile % on this file in Neovim
0.11 or newer, on a terminal with Kitty graphics support, such as kitty,
Ghostty, or WezTerm. Run it again to start over, or call
_G.__canvas_smear_stop() to bring the terminal's cursor back. WezTerm on macOS
flickers while the cursor moves, and a floating window opened afterward can
stay partly drawn until you type in it; WezTerm on Linux draws it cleanly.

1. The terminal's own cursor is hidden: 'guicursor' gives the editing modes a
   highlight with blend=100, which the TUI turns into "hide the cursor".
2. The cursor is drawn instead, as a picture below the text, so the terminal
   still draws the character under it in the background color. Insert mode
   draws a bar, replace mode an underline, and the cursor smears onto the
   command line.
3. A jump moves the four corners of the cursor's box on springs: the corners
   that lead the motion are stiff and the trailing ones loose, which stretches
   the box into a smear. A step to a neighboring cell moves without one.
4. The smear sheds particles as it moves, or fire on a long jump.
--]]

vim.o.rtp = '.,' .. vim.o.rtp
local Img = require 'canvas.vendor.img'
local canvas = require 'canvas'
local color = canvas.color

if not Img.available() then
  vim.notify('examples/smear.lua needs a terminal with Kitty graphics', vim.log.levels.WARN)
  return
end

-- A corner's spring constant, in 1/s^2: critically damped, a corner settles
-- in about 4/sqrt(k) seconds, 60 ms for the leading corners and 150 ms for
-- the trailing ones, the length of Neovide's animation.
local LEAD_K, TRAIL_K = 4444, 711
local STEP = 1 / 240
-- Pixels the smear moves per particle it sheds.
local SPACING, FIRE_SPACING = 14, 4
local MAX_PARTICLES = 240
local FIRE_CELLS = 8

--------------------------------------------------------------------------------
-- The cursor's target
--------------------------------------------------------------------------------

--- The cursor's box in editor pixels, for the mode's shape, whether it is a
--- block, and whether it covers a character of the buffer.
--- @class smear.Target
--- @field x0 number
--- @field y0 number
--- @field x1 number
--- @field y1 number
--- @field block boolean
--- @field covers boolean

--- @param mode string The mode, as `nvim_get_mode` names it.
--- @param cw integer
--- @param ch integer
--- @return smear.Target? # Nil until Neovim has drawn the cursor's line, e.g. right after a jump off screen.
local function target(mode, cw, ch)
  local cmdline = mode:find '^c' ~= nil
  local row, col, cells
  if cmdline then
    -- The command line takes the bottom row, also with 'cmdheight' 0, where
    -- it shows over the last row; a command longer than a row is not followed.
    row, col, cells = vim.o.lines - math.max(vim.o.cmdheight, 1) + 1, vim.fn.getcmdscreenpos(), 1
  else
    local cursor = vim.api.nvim_win_get_cursor(0)
    local screen = vim.fn.screenpos(0, cursor[1], cursor[2] + 1)
    local char = vim.fn.strcharpart(vim.api.nvim_get_current_line():sub(cursor[2] + 1), 0, 1)
    row, col, cells = screen.row, screen.col, math.max(1, vim.fn.strdisplaywidth(char))
  end
  if row == 0 or col == 0 then return nil end
  local x0, y0 = (col - 1) * cw, (row - 1) * ch
  local replace = mode:find '^R' or mode:find '^cv?r'
  local t = {
    x0 = x0,
    y0 = y0,
    x1 = x0 + cells * cw,
    y1 = y0 + ch,
    block = not (mode:find '^i' or replace),
    covers = not (cmdline or mode:find '^i' or replace),
  }
  if mode:find '^i' then t.x1 = x0 + math.max(1, math.floor(cw / 4 + 0.5)) end
  if replace then t.y0 = t.y1 - math.max(1, math.floor(ch / 5 + 0.5)) end
  return t
end

--------------------------------------------------------------------------------
-- Corners
--------------------------------------------------------------------------------

--- One corner of the smear: where it is, where it is going, how fast, and
--- how stiff its spring is.
--- @class smear.Corner
--- @field x number
--- @field y number
--- @field tx number
--- @field ty number
--- @field vx number
--- @field vy number
--- @field k number

--- Aim `corners` at `t`, clockwise from the top-left. Each corner gets a
--- spring between `TRAIL_K` and `LEAD_K` by how far it leads the motion; with
--- `snap`, the corners land at once.
--- @param corners smear.Corner[]
--- @param t smear.Target
--- @param snap boolean
local function aim(corners, t, snap)
  local gx, gy = (t.x0 + t.x1) / 2, (t.y0 + t.y1) / 2
  local cx = (corners[1].x + corners[2].x + corners[3].x + corners[4].x) / 4
  local cy = (corners[1].y + corners[2].y + corners[3].y + corners[4].y) / 4
  local dx, dy = gx - cx, gy - cy
  local travel = math.sqrt(dx * dx + dy * dy) + 1e-9
  for i, c in ipairs(corners) do
    c.tx = (i == 2 or i == 3) and t.x1 or t.x0
    c.ty = i >= 3 and t.y1 or t.y0
    local rx, ry = c.tx - gx, c.ty - gy
    local lead = (rx * dx + ry * dy) / (math.sqrt(rx * rx + ry * ry) * travel)
    c.k = TRAIL_K + (LEAD_K - TRAIL_K) * (lead + 1) / 2
    if snap then
      c.x, c.y, c.vx, c.vy = c.tx, c.ty, 0, 0
    end
  end
end

--- Advance the corners by `dt` seconds, and land them once they are close.
--- @param corners smear.Corner[]
--- @param dt number
--- @return number speed The fastest corner's, in pixels per second.
--- @return boolean settled
local function advance(corners, dt)
  local steps = math.max(1, math.ceil(dt / STEP))
  local h = dt / steps
  local speed = 0 --- @type number
  local settled = true
  for _, c in ipairs(corners) do
    local damping = 2 * math.sqrt(c.k)
    for _ = 1, steps do
      c.vx = c.vx + (c.k * (c.tx - c.x) - damping * c.vx) * h
      c.vy = c.vy + (c.k * (c.ty - c.y) - damping * c.vy) * h
      c.x, c.y = c.x + c.vx * h, c.y + c.vy * h
    end
    speed = math.max(speed, math.sqrt(c.vx * c.vx + c.vy * c.vy))
    if math.abs(c.tx - c.x) + math.abs(c.ty - c.y) > 0.3 or speed > 5 then settled = false end
  end
  if settled then
    for _, c in ipairs(corners) do
      c.x, c.y, c.vx, c.vy = c.tx, c.ty, 0, 0
    end
  end
  return speed, settled
end

--------------------------------------------------------------------------------
-- Particles
--------------------------------------------------------------------------------

--- @class smear.Particle
--- @field x number
--- @field y number
--- @field vx number
--- @field vy number
--- @field r number Radius, in pixels.
--- @field age number Seconds.
--- @field life number Seconds.
--- @field fire boolean Whether it burns in fire colors and rises.

--- Shed `count` particles at random points of the smear, so they cover the
--- ground it sweeps however far it moves in a frame.
--- @param particles smear.Particle[]
--- @param corners smear.Corner[]
--- @param count integer
--- @param fire boolean
local function shed(particles, corners, count, fire)
  local a, b, c, d = corners[1], corners[2], corners[3], corners[4]
  for _ = 1, math.min(count, MAX_PARTICLES - #particles) do
    local u, v = math.random(), math.random()
    local top_x, top_y = a.x + (b.x - a.x) * u, a.y + (b.y - a.y) * u
    local bottom_x, bottom_y = d.x + (c.x - d.x) * u, d.y + (c.y - d.y) * u
    local angle, speed = math.random() * 2 * math.pi, 20 + math.random() * 50
    particles[#particles + 1] = {
      x = top_x + (bottom_x - top_x) * v,
      y = top_y + (bottom_y - top_y) * v,
      vx = math.cos(angle) * speed,
      vy = math.sin(angle) * speed,
      r = (2 + math.random() * 3) * (fire and 2.4 or 1),
      age = 0,
      life = fire and 0.4 + math.random() * 0.4 or 0.35,
      fire = fire,
    }
  end
end

--- Move and age the particles by `dt` seconds, dropping those past their
--- life. Fire rises.
--- @param particles smear.Particle[]
--- @param dt number
local function drift(particles, dt)
  local drag = math.exp(-4 * dt)
  for i = #particles, 1, -1 do
    local p = particles[i]
    p.age = p.age + dt
    p.vx, p.vy = p.vx * drag, p.vy * drag - (p.fire and 300 * dt or 0)
    p.x, p.y = p.x + p.vx * dt, p.y + p.vy * dt
    if p.age >= p.life then table.remove(particles, i) end
  end
end

--------------------------------------------------------------------------------
-- Drawing
--------------------------------------------------------------------------------

--- The smear and its particles, drawn into the whole cells they cover.
--- @param corners smear.Corner[]
--- @param particles smear.Particle[]
--- @param paint canvas.Color
--- @param cw integer
--- @param ch integer
--- @return canvas.Image
--- @return integer row
--- @return integer col
--- @return integer rows
--- @return integer cols
local function draw(corners, particles, paint, cw, ch)
  local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
  for _, c in ipairs(corners) do
    x0, y0, x1, y1 = math.min(x0, c.x), math.min(y0, c.y), math.max(x1, c.x), math.max(y1, c.y)
  end
  for _, p in ipairs(particles) do
    local r = p.r * 1.2
    x0, y0 = math.min(x0, p.x - r), math.min(y0, p.y - r)
    x1, y1 = math.max(x1, p.x + r), math.max(y1, p.y + r)
  end
  local col, row = math.max(0, math.floor(x0 / cw)), math.max(0, math.floor(y0 / ch))
  local cols = math.max(1, math.min(vim.o.columns, math.ceil(x1 / cw)) - col)
  local rows = math.max(1, math.min(vim.o.lines, math.ceil(y1 / ch)) - row)
  local ox, oy = col * cw, row * ch
  local img = canvas.image(cols * cw, rows * ch)
  local quad = canvas.path():move_to(corners[1].x - ox, corners[1].y - oy)
  for i = 2, 4 do
    quad:line_to(corners[i].x - ox, corners[i].y - oy)
  end
  img:fill_path(quad:close(), paint)
  for _, p in ipairs(particles) do
    local x, y, r, t = p.x - ox, p.y - oy, p.r, p.age / p.life
    local red, green, blue, strength = paint.r, paint.g, paint.b, 1 - t
    if p.fire then
      -- Fire cools from white-hot through orange to a dull red, and flickers.
      red, green, blue = 255 - 145 * t * t, 245 * (1 - t) ^ 1.6, 200 * (1 - t) ^ 6
      strength, r = (1 - t) ^ 1.5, r * (0.8 + math.random() * 0.4)
    end
    local glow = canvas.gradient.radial(x, y, r, {
      { 0, color.rgb(red, green, blue, 255 * strength) },
      { 1, color.rgb(red, green, blue, 0) },
    })
    img:fill_path(canvas.path():circle(x, y, r), glow, { mode = 'add' })
  end
  return img, row, col, rows, cols
end

--------------------------------------------------------------------------------
-- The running smear
--------------------------------------------------------------------------------

if _G.__canvas_smear_stop then _G.__canvas_smear_stop() end

local HIDDEN, INVERSE = 'CanvasSmearHidden', 'CanvasSmearInverse'
local guicursor = vim.o.guicursor
local group = vim.api.nvim_create_augroup('CanvasSmear', { clear = true })
local marks = vim.api.nvim_create_namespace 'canvas.example.smear'
local timer = assert(vim.uv.new_timer())
local corners = {} --- @type smear.Corner[]
for i = 1, 4 do
  corners[i] = { x = 0, y = 0, tx = 0, ty = 0, vx = 0, vy = 0, k = LEAD_K }
end
local particles = {} --- @type smear.Particle[]
local goal --- @type smear.Target?
local placement --- @type img.Image?
local marked_buf --- @type integer?
local fire = false
local debt = 0 --- @type number Particles owed, as a fraction.
local last_tick = 0
local stopped = false

--- The cursor's color, after setting the highlights the smear needs; a
--- colorscheme change clears them, so this runs again after one.
--- @return canvas.Color
local function paint()
  local normal = vim.api.nvim_get_hl(0, { name = 'Normal', link = false })
  local cursor = vim.api.nvim_get_hl(0, { name = 'Cursor', link = false })
  vim.api.nvim_set_hl(0, HIDDEN, { blend = 100, nocombine = true })
  vim.api.nvim_set_hl(0, INVERSE, { fg = normal.bg or 0x000000 })
  return color.int(cursor.bg or normal.fg or 0xd0d0d0)
end
local cursor_color = paint()

--- Draw the character under the cursor in the background color, for a block
--- that has landed on it, or clear that mark. Neovim does not redraw the
--- buffer while the command line is open, so clearing it there redraws.
--- @param block boolean
local function mark(block)
  if marked_buf and vim.api.nvim_buf_is_valid(marked_buf) then
    vim.api.nvim_buf_clear_namespace(marked_buf, marks, 0, -1)
    if vim.api.nvim_get_mode().mode:find '^c' then vim.cmd.redraw() end
  end
  marked_buf = nil
  local pos = vim.api.nvim_win_get_cursor(0)
  local char = vim.fn.strcharpart(vim.api.nvim_get_current_line():sub(pos[2] + 1), 0, 1)
  if not block or char == '' then return end
  marked_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_extmark(marked_buf, marks, pos[1] - 1, pos[2], {
    end_col = pos[2] + #char,
    hl_group = INVERSE,
    priority = 10000,
  })
end

local function hide()
  if placement then placement:delete() end
  placement = nil
  timer:stop()
  mark(false)
end

--- Show the current frame. Once the corners settle, the character under a
--- block takes the background color, and the timer stops when the last
--- particle is gone.
--- @param settled boolean
local function show(settled)
  local cw, ch = Img.cell_size()
  local img, row, col, rows, cols = draw(corners, particles, cursor_color, cw, ch)
  placement = placement or Img.editor()
  placement:update {
    src = Img.rgba(img:bytes(), img.w, img.h),
    row = row,
    col = col,
    width = cols,
    height = rows,
    zindex = -1,
  }
  if settled and goal then mark(goal.covers) end
  if settled and #particles == 0 then timer:stop() end
end

local function tick()
  if stopped then return end
  local now = vim.uv.hrtime()
  local dt = math.min(1 / 30, (now - last_tick) / 1e9)
  last_tick = now
  local speed, settled = advance(corners, dt)
  debt = debt + speed * dt / (fire and FIRE_SPACING or SPACING)
  local count = math.floor(debt)
  debt = debt - count
  shed(particles, corners, count, fire)
  drift(particles, dt)
  show(settled)
end

--- Aim the smear at the cursor, and start the timer if it has a way to go.
local function retarget()
  if stopped then return end
  local mode = vim.api.nvim_get_mode().mode
  if mode:find '^[tr]' then return hide() end
  local cw, ch = Img.cell_size()
  local t = target(mode, cw, ch)
  if not t then return end
  local same = goal and goal.x0 == t.x0 and goal.y0 == t.y0 and goal.x1 == t.x1 and goal.y1 == t.y1
  if placement and same then return end
  local cells = goal and math.max(math.abs(t.x0 - goal.x0) / cw, math.abs(t.y0 - goal.y0) / ch) or 0
  local snap = not goal or goal.block ~= t.block or cells <= 1
  fire = cells >= FIRE_CELLS
  aim(corners, t, snap)
  goal = t
  mark(false)
  if snap then return show(true) end
  if timer:is_active() then return end
  last_tick = vim.uv.hrtime()
  timer:start(0, 16, vim.schedule_wrap(tick))
end

--- Bring the terminal's cursor back and remove everything the smear added.
local function stop()
  if stopped then return end
  stopped = true
  hide()
  timer:close()
  vim.o.guicursor = guicursor
  vim.api.nvim_del_augroup_by_id(group)
  vim.api.nvim_set_decoration_provider(marks, {})
  if _G.__canvas_smear_stop == stop then rawset(_G, '__canvas_smear_stop', nil) end
end
_G.__canvas_smear_stop = stop

vim.o.guicursor = guicursor .. ',n-v-ve-o-i-r-sm-c-ci-cr:' .. HIDDEN
vim.api.nvim_create_autocmd(
  { 'CursorMoved', 'CursorMovedI', 'ModeChanged' },
  { group = group, callback = retarget }
)
-- The command line's cursor moves after these events, so they aim on the
-- next tick; the buffer's mark goes at once.
vim.api.nvim_create_autocmd({ 'CmdlineEnter', 'CmdlineChanged', 'CmdlineLeave' }, {
  group = group,
  callback = function()
    mark(false)
    vim.schedule(retarget)
  end,
})
vim.api.nvim_create_autocmd('ColorScheme', {
  group = group,
  callback = function()
    cursor_color = paint()
    hide()
    retarget()
  end,
})
vim.api.nvim_create_autocmd('VimLeavePre', { group = group, callback = stop })
-- The text can move with no cursor event, e.g. when a sign column appears
-- after a reload, and a jump off screen has no position until the view
-- scrolls, so the smear aims again after every redraw. An aim at the box it
-- already has returns at once, so the redraws its own marks cause end there.
vim.api.nvim_set_decoration_provider(marks, { on_end = function() vim.schedule(retarget) end })

retarget()
