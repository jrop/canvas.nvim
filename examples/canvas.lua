--[[
Canvas - a glowing Neovim mark with bitmap text

Open this file and run :luafile % in Neovim 0.10 or newer, on a terminal with
Kitty graphics support (kitty, Ghostty, or WezTerm). The example adds this
checkout to the module path, paints the mark into a canvas sized to the
terminal's cells, and hands each encoded frame to img.nvim, vendored in
lua/canvas/vendor/img.lua, which places it in the demo's window.

The mark is a 3D wireframe projected by a small camera defined below: it sways
on its own, and the pointer nudges the yaw and pitch. Every edge is stroked
twice in additive mode, a wide translucent halo and a bright core, so the light
accumulates where edges cross instead of overwriting. The "Neovim" caption is
drawn with the built-in bitmap font. Canvas itself has no image backend; img.nvim
supplies this demo's placement step.
--]]

-- `:luafile` normally names the chunk `@/abs/path`, but a runner that executes
-- the file as a string chunk names it `/abs/path` with no `@`. Strip the marker
-- only when it is present; `:sub(2)` would turn an absolute path into a relative
-- one in the string-chunk case. Adding the checkout to `package.path` directly
-- also avoids depending on the runtimepath or on the package being packadd'ed.
local chunk = debug.getinfo(1, 'S')
local source = (chunk and chunk.source or ''):gsub('^@', '')
local root = vim.fn.fnamemodify(source, ':p:h:h')
if root ~= '' then
  package.path = ('%s/lua/?.lua;%s/lua/?/init.lua;%s'):format(root, root, package.path)
end

local Img = require 'canvas.vendor.img'
local canvas = require 'canvas'
local color = canvas.color

-- A terminal that ignores Kitty graphics would leave an empty tab with no
-- explanation, so ask first; the probe blocks for up to a second.
if not Img.available() then
  vim.notify('examples/canvas.lua needs a terminal with Kitty graphics', vim.log.levels.WARN)
  return
end

local TEXT = 'Neovim'
local FPS = 20

-- The mark's chamfered silhouette, traced once around the outside in 0..1 with
-- y pointing up. The four outer corners are cut at 45 degrees, which is what
-- gives the ribbon its folded character.
--- @type [number, number][]
local OUTLINE = {
  { 0.00, 0.12 },
  { 0.00, 0.88 },
  { 0.12, 1.00 },
  { 0.30, 1.00 },
  { 0.78, 0.32 },
  { 0.78, 1.00 },
  { 0.88, 1.00 },
  { 1.00, 0.88 },
  { 1.00, 0.12 },
  { 0.88, 0.00 },
  { 0.70, 0.00 },
  { 0.22, 0.68 },
  { 0.22, 0.00 },
  { 0.12, 0.00 },
}

-- Only the chamfer corners and the points where the diagonal meets a stem get a
-- front-to-back edge. Joining every vertex turns the letter into a cage and
-- hides the shape.
--- @type integer[]
local DEPTH_VERTICES = { 1, 3, 6, 7, 9, 10, 12, 14 }

local HALF_DEPTH = 0.18
local HALF_EXTENT = 0.70

--- A pinhole camera orbiting the origin: it turns the world by `yaw` about
--- the vertical axis and `pitch` about the horizontal one, then looks at it
--- from `distance` away. World space has +y up; the canvas has +y down, so the
--- projection flips y once here.
--- @param yaw number
--- @param pitch number
--- @param distance number
--- @param focal number Focal length in pixels.
--- @param cx number Screen x of the view center.
--- @param cy number Screen y of the view center.
--- @return fun(p: [number, number, number]): number?, number?, number
local function camera(yaw, pitch, distance, focal, cx, cy)
  local cyw, syw = math.cos(yaw), math.sin(yaw)
  local cp, sp = math.cos(pitch), math.sin(pitch)
  return function(p)
    local x, y, z = p[1], p[2], p[3]
    x, z = x * cyw + z * syw, -x * syw + z * cyw
    y, z = y * cp - z * sp, y * sp + z * cp
    local depth = distance - z
    -- A point at or behind the eye would mirror through the center.
    if depth <= 0.05 then return nil, nil, 0 end
    return cx + x * focal / depth, cy - y * focal / depth, depth
  end
end

--- Stroke one projected 3D edge as light: a wide, faint halo under a narrow,
--- bright core, both added rather than painted over, so crossings brighten.
--- Nearer edges are brighter, because that is the only depth cue a wireframe
--- has.
--- @param c canvas.Image
--- @param project fun(p: [number, number, number]): number?, number?, number
--- @param a [number, number, number]
--- @param b [number, number, number]
--- @param tint canvas.Color
--- @param strength number
local function draw_edge(c, project, a, b, tint, strength)
  local ax, ay, adep = project(a)
  local bx, by, bdep = project(b)
  if not ax or not ay or not bx or not by then return end
  local near = math.max(0.12, math.min(1, 3.2 / ((adep + bdep) * 0.5)))
  local s = math.min(1, strength * near)
  local edge = canvas.path():move_to(ax, ay):line_to(bx, by)
  local glow = math.max(3, c.h * 0.05)
  c:stroke_path(
    edge,
    color.rgb(tint.r, tint.g, tint.b, 70 * s),
    { width = glow, cap = 'round', mode = 'add' }
  )
  c:stroke_path(
    edge,
    color.rgb(tint.r, tint.g, tint.b, 255 * s),
    { width = 1.4, cap = 'round', mode = 'add' }
  )
end

--- @class ExampleState
--- @field t number Seconds since the first frame.
--- @field last number Monotonic timestamp of the previous frame.
--- @field yaw number Smoothed pointer yaw target.
--- @field pitch number Smoothed pointer pitch target.
--- @field mx number Pointer x, 0..1 across the image.
--- @field my number Pointer y, 0..1 down the image.
--- @field alive boolean False after the tab closes; the timer checks it.
--- @field timer? uv.uv_timer_t
--- @field prev_mousemoveevent boolean The option's value before the demo set it.
--- @field png? string Last encoded frame.

--- Paint one frame: the rotated mark above, the static caption below.
--- @param c canvas.Image
--- @param state ExampleState
local function draw(c, state)
  -- A transparent fill lets the terminal background show through, so the mark
  -- reads as light on the user's own theme rather than on a black card.
  c:fill(color.TRANSPARENT)

  local scale = math.max(1, math.floor(c.w * 0.8 / (#TEXT * 8)))
  local _, text_h = canvas.font.default:measure(TEXT, { scale = scale })
  local margin = math.max(2, math.floor(c.h * 0.03))
  local text_y = c.h - text_h - margin
  local center = (margin + text_y - margin * 2) / 2

  -- A wide, dim radial glow behind the wireframe is the ambient bloom.
  local bloom = c.h * 0.34
  c:fill_path(canvas.path():circle(c.w / 2, center, bloom), function(_, _, u, v)
    local d = math.sqrt((u - 0.5) ^ 2 + (v - 0.5) ^ 2) * 2
    return 40, 120, 75, 36 * (1 - d) ^ 2
  end, { mode = 'add' })

  -- Idle sway keeps the mark alive; the pointer target is already smoothed by
  -- the frame loop, so this only adds the continuous oscillation on top.
  local yaw = state.yaw + math.sin(state.t * 0.55) * 0.18
  local pitch = state.pitch + math.sin(state.t * 0.8) * 0.03
  local project = camera(yaw, pitch, 3.0, c.h * 1.25, c.w / 2, center)

  local count = #OUTLINE
  --- @type [number, number, number][]
  local front = {}
  --- @type [number, number, number][]
  local back = {}
  for i = 1, count do
    local p = OUTLINE[i]
    local x = (p[1] - 0.5) * 2 * HALF_EXTENT
    local y = (p[2] - 0.5) * 2 * HALF_EXTENT
    front[i] = { x, y, HALF_DEPTH }
    back[i] = { x, y, -HALF_DEPTH }
  end

  -- The two faces differ in color so the frame separates visually when seen at
  -- an angle: the front is Neovim green, the back a cooler blue.
  local front_tint, back_tint = color.rgb(110, 240, 150), color.rgb(60, 120, 230)
  for i = 1, count do
    local j = i % count + 1
    draw_edge(c, project, back[i], back[j], back_tint, 0.45)
    draw_edge(c, project, front[i], front[j], front_tint, 1.0)
  end
  for _, i in ipairs(DEPTH_VERTICES) do
    draw_edge(c, project, front[i], back[i], color.rgb(120, 190, 210), 0.35)
  end

  -- Ignition sweep: a bright pulse runs around the front outline, so even a
  -- settled frame has a focal point.
  local lit = math.floor(((state.t * 0.9) % 1) * count) + 1
  for offset = 0, 2 do
    local i = (lit + offset - 1) % count + 1
    local j = i % count + 1
    draw_edge(c, project, front[i], front[j], color.rgb(210, 255, 220), 1.1)
  end

  c:text(TEXT, c.w / 2, text_y, color.rgb(205, 245, 220), { scale = scale, align = 'center' })
end

-- Close a previous run before opening another tab. The timer, the mouse option,
-- and the image are process-wide, so leaving them behind would stack animations.
local previous = _G.__canvas_example
local previous_tab = previous and previous.tab or nil
if previous then previous.stop() end

vim.cmd 'tabnew'
if previous_tab and vim.api.nvim_tabpage_is_valid(previous_tab) then
  vim.cmd(('%dtabclose'):format(vim.api.nvim_tabpage_get_number(previous_tab)))
end
local tab = vim.api.nvim_get_current_tabpage()
local win = vim.api.nvim_get_current_win()
local buf = vim.api.nvim_get_current_buf()
vim.bo[buf].buftype = 'nofile'
vim.bo[buf].bufhidden = 'wipe'
vim.bo[buf].swapfile = false
vim.bo[buf].modifiable = false

vim.wo[win].number = false
vim.wo[win].relativenumber = false
vim.wo[win].signcolumn = 'no'
vim.wo[win].cursorline = false
vim.wo[win].fillchars = 'eob: '

local win_h = vim.api.nvim_win_get_height(win)
local win_w = vim.api.nvim_win_get_width(win)
local cw, ch = Img.cell_size()
-- Cells are taller than they are wide, so a square on screen spans `ch / cw`
-- times as many columns as rows.
local aspect = ch / cw
local cells_h = math.max(8, math.min(20, win_h - 2))
cells_h = math.max(1, math.min(cells_h, math.floor((win_w - 2) / aspect)))
local cells_w = math.max(1, math.floor(cells_h * aspect + 0.5))

-- A window image is placed at a 0-based offset inside the window's text area,
-- so img follows the window wherever the layout moves it.
local row = math.max(0, math.floor((win_h - cells_h) / 2))
local col = math.max(0, math.floor((win_w - cells_w) / 2))

-- Exactly the block's pixels, so the terminal shows the frame unscaled and
-- its edges and text stay sharp.
local c = canvas.image(cells_w * cw, cells_h * ch)
-- img removes the placement while the window's tab is not current and puts it
-- back on return, and deletes the image when the buffer is wiped.
local image = Img.window { win = win, bufnr = buf }

--- @type ExampleState
local state = {
  t = 0,
  last = vim.uv.hrtime() / 1e9,
  yaw = 0.35,
  pitch = 0.15,
  mx = 0.5,
  my = 0.5,
  alive = true,
  timer = nil,
  prev_mousemoveevent = vim.o.mousemoveevent,
  png = nil,
}

--- Show an encoded frame. img uploads it under a new id and deletes the old
--- frame only once the new one is placed, so the swap never shows a gap.
--- @param png string
local function show(png)
  state.png = png
  image:update {
    src = Img.png(png),
    row = row,
    col = col,
    width = cells_w,
    height = cells_h,
    zindex = 50,
  }
end

--- Stop the animation, remove the image, and restore the mouse option.
local function stop()
  if not state.alive then return end
  state.alive = false
  vim.o.mousemoveevent = state.prev_mousemoveevent
  if state.timer then
    state.timer:stop()
    -- close() can only run from the main loop; a pcall keeps an already-closed
    -- handle from erroring teardown.
    pcall(state.timer.close, state.timer)
    state.timer = nil
  end
  image:delete()
  local active = _G.__canvas_example
  if active and active.stop == stop then rawset(_G, '__canvas_example', nil) end
  pcall(vim.api.nvim_del_augroup_by_name, 'CanvasExample')
end

local group = vim.api.nvim_create_augroup('CanvasExample', { clear = true })
vim.api.nvim_create_autocmd('WinClosed', {
  group = group,
  pattern = tostring(win),
  once = true,
  callback = stop,
})

_G.__canvas_example = { stop = stop, tab = tab }

-- The terminal only reports mouse *motion* when this is on; without it
-- getmousepos() is updated by clicks alone, so the mark would sit still as the
-- mouse moved. The previous value is restored on stop.
vim.o.mousemoveevent = true

--- Map the pointer into image space, if it is over this image.
---
--- The position is polled here, on the frame clock, rather than pushed in by a
--- mapping: steering must not consume input or abort a pending key sequence.
local function poll_mouse()
  local ok, mouse = pcall(vim.fn.getmousepos)
  if not ok or not mouse or mouse.winid ~= win then return end
  -- `wincol` and `winrow` are 1-based within the window, and the window has no
  -- number or sign column, so they line up with the image's 0-based offset.
  local x = (mouse.wincol - 1 - col) / math.max(1, cells_w - 1)
  local y = (mouse.winrow - 1 - row) / math.max(1, cells_h - 1)
  if x < 0 or x > 1 or y < 0 or y > 1 then return end
  state.mx, state.my = x, y
end

draw(c, state)
show(canvas.png.encode(c))

--- Draw and transmit one frame.
local function frame()
  if not state.alive then return end
  if not vim.api.nvim_win_is_valid(win) then return stop() end
  -- img hides the image while another tab is current, so drawing a frame then
  -- would be wasted work.
  if vim.api.nvim_get_current_tabpage() ~= tab then return end

  local now = vim.uv.hrtime() / 1e9
  local dt = now - state.last
  state.last = now
  -- Clamp: a suspended terminal or a GC pause can report a huge gap, and the
  -- oscillation would visibly jump if it integrated that much.
  if dt > 0.25 then dt = 1 / FPS end
  state.t = state.t + dt

  poll_mouse()
  local ease = math.min(1, dt * 3)
  state.yaw = state.yaw + ((state.mx - 0.5) * 1.0 - state.yaw) * ease
  state.pitch = state.pitch + (0.15 + (state.my - 0.5) * 0.36 - state.pitch) * ease

  draw(c, state)
  local png = canvas.png.encode(c)
  -- A still frame would upload the same pixels again.
  if png == state.png then return end
  show(png)
end

local period = math.floor(1000 / FPS)
local timer = assert(vim.uv.new_timer())
state.timer = timer
timer:start(
  period,
  period,
  vim.schedule_wrap(function()
    -- A uv callback runs in a fast context, where buffer and window APIs are
    -- forbidden; schedule_wrap moves the frame onto the main loop.
    frame()
  end)
)
