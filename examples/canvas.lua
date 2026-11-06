--[[
Canvas - a glowing Neovim mark with bitmap text

Open this file and run :luafile % in Neovim 0.13 nightly on a terminal with
Kitty graphics support (kitty, Ghostty, or WezTerm). The example adds this
checkout to the module path, paints the mark into a canvas, and hands each
encoded frame to vim.ui.img.

The mark is a 3D wireframe seen through the canvas camera: it sways on its own,
and the pointer nudges the yaw and pitch. Every edge is drawn as a chain of soft
additive dots, so the light accumulates along the frame instead of overwriting
it. The "Neovim" caption is drawn with the canvas bitmap font. Canvas itself does
not depend on Neovim or on an image backend; vim.ui.img supplies this demo's
placement step.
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

local Canvas = require 'canvas'
local Color = Canvas.Color

-- `_supported` is the terminal query used by `:checkhealth vim.health`. The
-- public API has no non-blocking check, and a terminal that ignores Kitty
-- graphics would leave an empty tab with no explanation. A custom backend may
-- omit `_supported`, in which case the demo trusts it to handle `set`/`del`.
if not vim.ui.img then
  vim.notify('examples/canvas.lua needs Neovim 0.13 with vim.ui.img', vim.log.levels.WARN)
  return
end

if vim.ui.img._supported then
  local supported, reason = vim.ui.img._supported()
  if not supported then
    vim.notify(
      'examples/canvas.lua needs Neovim 0.13 and a Kitty-graphics terminal'
        .. (reason and (': ' .. reason) or ''),
      vim.log.levels.WARN
    )
    return
  end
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

--- Draw one projected 3D segment as a chain of soft additive dots.
---
--- The dots, rather than a plain line, are what produce the halo. `add` keeps
--- the color at full intensity and grows alpha, so the center saturates while
--- the falloff fades into the background. Nearer edges are brighter, because
--- that is the only depth cue a wireframe has.
--- @param c canvas.Canvas
--- @param camera canvas.Camera
--- @param a [number, number, number]
--- @param b [number, number, number]
--- @param oy number Vertical offset from the canvas center to the mark center.
--- @param r number
--- @param g number
--- @param bl number
--- @param strength number
local function draw_edge(c, camera, a, b, oy, r, g, bl, strength)
  local ax, ay, adep = camera:project(a[1], a[2], a[3])
  local bx, by, bdep = camera:project(b[1], b[2], b[3])
  if not ax or not ay or not bx or not by then return end
  ay, by = ay + oy, by + oy

  local near = math.max(0.12, math.min(1, 3.2 / ((adep + bdep) * 0.5)))
  local s = strength * near
  local color = Color.rgb(r * s * 0.8, g * s * 0.8, bl * s * 0.8)

  local dx, dy = bx - ax, by - ay
  local steps = math.max(1, math.floor(math.sqrt(dx * dx + dy * dy) / 1.3))
  local radius = math.max(1.6, c.h * 0.018)
  for i = 0, steps do
    local t = i / steps
    c:splat(ax + dx * t, ay + dy * t, radius, color, s)
  end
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
--- @field image_id? integer Placement id of the current frame.
--- @field png? string Last encoded frame.

--- Paint one frame: the rotated mark above, the static caption below.
--- @param c canvas.Canvas
--- @param state ExampleState
local function draw(c, state)
  -- A transparent clear lets the terminal background show through, so the mark
  -- reads as light on the user's own theme rather than on a black card.
  c:clear(Color.rgb(0, 0, 0, 0))

  local scale = math.max(1, math.floor(c.w * 0.8 / (#TEXT * 8)))
  local text_w, text_h = c:measure_text(TEXT, { scale = scale })
  local margin = math.max(2, math.floor(c.h * 0.03))
  local text_x = math.floor((c.w - text_w) / 2)
  local text_y = c.h - text_h - margin

  -- The camera projects around the canvas center, so shift the mark up by the
  -- difference between the canvas center and the middle of the caption-free area.
  local gap = margin * 2
  local area_top, area_bottom = margin, text_y - gap
  local center = (area_top + area_bottom) / 2
  local oy = center - c.h / 2

  -- A wide, very dim dot behind the wireframe is the ambient bloom.
  c:splat(c.w / 2, center, c.h * 0.34, Color.rgb(40, 120, 75), 0.14)

  -- Idle sway keeps the mark alive; the pointer target is already smoothed by
  -- the frame loop, so this only adds the continuous oscillation on top.
  local yaw = state.yaw + math.sin(state.t * 0.55) * 0.18
  local pitch = state.pitch + math.sin(state.t * 0.8) * 0.03
  local Vec3 = c.Math.Vec3
  local camera = c.camera:reset():rotate(-yaw, Vec3.Y):rotate(-pitch, Vec3.X):translate(0, 0, 3.0)

  -- Build the letter in world space and let the camera project it. Coordinates
  -- stay in world units, because mixing pixel coordinates with the camera is the
  -- classic way to project every edge behind the eye and render nothing.
  local count = #OUTLINE
  --- @type [number, number, number][]
  local front = {}
  --- @type [number, number, number][]
  local back = {}
  for i = 1, count do
    local p = assert(OUTLINE[i])
    local x = (p[1] - 0.5) * 2 * HALF_EXTENT
    local y = (p[2] - 0.5) * 2 * HALF_EXTENT
    front[i] = { x, y, HALF_DEPTH }
    back[i] = { x, y, -HALF_DEPTH }
  end

  -- The two faces differ in color so the frame separates visually when seen at
  -- an angle: the front is Neovim green, the back a cooler blue.
  for i = 1, count do
    local j = i % count + 1
    draw_edge(c, camera, assert(front[i]), assert(front[j]), oy, 110, 240, 150, 1.0)
    draw_edge(c, camera, assert(back[i]), assert(back[j]), oy, 60, 120, 230, 0.45)
  end

  for _, i in ipairs(DEPTH_VERTICES) do
    draw_edge(c, camera, assert(front[i]), assert(back[i]), oy, 120, 190, 210, 0.35)
  end

  -- Ignition sweep: a bright pulse runs around the front outline, so even a
  -- settled frame has a focal point.
  local lit = math.floor(((state.t * 0.9) % 1) * count) + 1
  for offset = 0, 2 do
    local i = (lit + offset - 1) % count + 1
    local j = i % count + 1
    draw_edge(c, camera, assert(front[i]), assert(front[j]), oy, 210, 255, 220, 1.1)
  end

  c:text(text_x, text_y, TEXT, Color.rgb(205, 245, 220), { scale = scale })
end

-- Close a previous run before opening another tab. The timer, the mouse option,
-- and the image are process-wide, so leaving them behind would stack animations.
local previous = _G.__canvas_example
local previous_tab = previous and previous.tab or nil
if previous then previous.stop() end

-- A terminal cell is about twice as tall as it is wide, so twice as many
-- columns as rows leaves the image's pixels looking square on screen.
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
local cells_h = math.max(8, math.min(20, win_h - 2))
cells_h = math.max(1, math.min(cells_h, math.floor((win_w - 2) / 2)))
local cells_w = cells_h * 2

-- `vim.ui.img` positions are 1-based screen cells. `screenpos` names the first
-- text cell of the window, so the placement follows the tabline and any window
-- decorations instead of assuming the window starts at the screen origin.
local origin = vim.fn.screenpos(win, 1, 1)
local row = origin.row + math.max(0, math.floor((win_h - cells_h) / 2))
local col = origin.col + math.max(0, math.floor((win_w - cells_w) / 2))

-- 3x6 pixels per cell: the x factor is half the y factor, so the canvas pixels
-- come out square once the terminal stretches the image over the cell block.
local c = Canvas.new(cells_w * 3, cells_h * 6)
local image_opts = {
  row = row,
  col = col,
  width = cells_w,
  height = cells_h,
  zindex = 50,
}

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
  image_id = nil,
  png = nil,
}

--- Remove the current frame from the terminal without stopping the animation.
local function hide()
  if not state.image_id then return end
  vim.ui.img.del(state.image_id)
  state.image_id = nil
end

--- Put the last encoded frame back on screen when the demo's tab is current.
local function show()
  if not state.alive or not state.png or state.image_id then return end
  if vim.api.nvim_get_current_tabpage() ~= tab then return end
  state.image_id = vim.ui.img.set(state.png, image_opts)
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
  hide()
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

-- `vim.ui.img` placements are screen-global, unlike a window-scoped image, so
-- the demo removes its image when another tab becomes current and restores it on
-- return.
vim.api.nvim_create_autocmd('TabLeave', { group = group, callback = hide })
vim.api.nvim_create_autocmd('TabEnter', { group = group, callback = show })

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
  local x = (mouse.screencol - col) / math.max(1, cells_w - 1)
  local y = (mouse.screenrow - row) / math.max(1, cells_h - 1)
  if x < 0 or x > 1 or y < 0 or y > 1 then return end
  state.mx, state.my = x, y
end

draw(c, state)
state.png = c:png()
show()

--- Draw and transmit one frame.
local function frame()
  if not state.alive then return end
  if not vim.api.nvim_win_is_valid(win) then return stop() end
  -- `hide` removed the image when another tab became current, so there is
  -- nothing to animate until this tab is current again.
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
  local png = c:png()
  if png == state.png then return end
  state.png = png

  -- `vim.ui.img.set` with bytes creates a new placement; placing the new frame
  -- before deleting the old one keeps the previous frame on screen during the
  -- swap.
  local new_id = vim.ui.img.set(png, image_opts)
  if state.image_id then vim.ui.img.del(state.image_id) end
  state.image_id = new_id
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
