--[[
Canvas - a glowing Neovim mark with outline text

Open this file and run :luafile % in Neovim 0.10 or newer, on a terminal with
Kitty graphics support (kitty, Ghostty, or WezTerm). The example adds this
checkout to the module path, paints the mark into a canvas sized to the
terminal's cells, and hands each frame to img.nvim, vendored in
lua/canvas/vendor/img.lua, which places it in the demo's window.

The mark is a 3D wireframe projected by a small camera defined below: it sways
on its own, and the pointer nudges the yaw and pitch. Each group of connected
edges is stroked as one path, twice, in additive mode: a wide translucent halo
and a bright core. Light accumulates where groups cross instead of overwriting,
but a vertex inside a group is lit only once. The "Neovim" caption is
drawn with the font `canvas.font.default()` finds through the `vim.g.*`
preference chain.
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

local font_ok, FONT = pcall(canvas.font.default)
if not font_ok then
  vim.notify(tostring(FONT), vim.log.levels.ERROR)
  return
end

local TEXT = 'Neovim'
local FPS = 15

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

--- Project runs of 3D points into one 2D path, one subpath per run, and report
--- the mean depth of every point. Edges that share a vertex must land in the
--- same path: a stroke fills its pieces as a union, so the vertex is covered
--- once, whereas two separate additive strokes would each add a cap there and
--- swell it into a bulb.
--- @param project fun(p: [number, number, number]): number?, number?, number
--- @param runs [number, number, number][][]
--- @param closed boolean
--- @return canvas.Path?, number
local function project_runs(project, runs, closed)
  local path = canvas.path()
  local total, count = 0.0, 0
  for _, run in ipairs(runs) do
    for i, p in ipairs(run) do
      local x, y, depth = project(p)
      -- One point behind the eye would bend the whole run through infinity,
      -- so the group is dropped rather than drawn wrong.
      if not x or not y then return nil, 0 end
      if i == 1 then
        path:move_to(x, y)
      else
        path:line_to(x, y)
      end
      total, count = total + depth, count + 1
    end
    if closed then path:close() end
  end
  return path, total / math.max(1, count)
end

--- Stroke a projected group as light: a wide, faint halo under a narrow,
--- bright core. Within the group the stroke is a union, but separate groups
--- are added rather than painted over, so places where one group crosses
--- another brighten. Nearer groups are brighter, because that is the only depth
--- cue a wireframe has.
--- @param c canvas.Image
--- @param project fun(p: [number, number, number]): number?, number?, number
--- @param runs [number, number, number][][]
--- @param closed boolean
--- @param tint canvas.Color
--- @param strength number
local function draw_light(c, project, runs, closed, tint, strength)
  local path, depth = project_runs(project, runs, closed)
  if not path then return end
  local near = math.max(0.12, math.min(1, 3.2 / depth))
  local s = math.min(1, strength * near)
  local glow = math.max(3, c.h * 0.05)
  c:stroke_path(
    path,
    color.rgb(tint.r, tint.g, tint.b, 70 * s),
    { width = glow, cap = 'round', join = 'round', mode = 'add' }
  )
  c:stroke_path(
    path,
    color.rgb(tint.r, tint.g, tint.b, 255 * s),
    { width = 1.4, cap = 'round', join = 'round', mode = 'add' }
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
--- @field frame? string The last frame's bytes, as `snapshot` returned them.

-- The glow fades from the center to the rim as (1 - d)^2, sampled into stops
-- that the gradient interpolates between.
--- @type canvas.GradientStop[]
local GLOW = {}
for i = 0, 8 do
  GLOW[i + 1] = { i / 8, color.rgb(40, 120, 75, 36 * (1 - i / 8) ^ 2) }
end

--- Paint one frame: the rotated mark above, the static caption below.
--- @param c canvas.Image
--- @param state ExampleState
local function draw(c, state)
  -- A transparent fill lets the terminal background show through, so the mark
  -- reads as light on the user's own theme rather than on a black card.
  c:fill(color.TRANSPARENT)

  local w100, h100 = FONT:measure(TEXT, { size = 100 })
  local font_size = math.max(4, math.min(c.w * 0.8 / w100, c.h * 0.18 / h100) * 100)
  local _, text_h = FONT:measure(TEXT, { size = font_size })
  local margin = math.max(2, math.floor(c.h * 0.03))
  local text_y = c.h - text_h - margin
  local center = (margin + text_y - margin * 2) / 2

  -- A wide, dim radial glow behind the wireframe is the ambient bloom.
  local bloom = c.h * 0.34
  local glow = canvas.gradient.radial(c.w / 2, center, bloom, GLOW)
  c:fill_path(canvas.path():circle(c.w / 2, center, bloom), glow, { mode = 'add' })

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
  draw_light(c, project, { back }, true, back_tint, 0.45)
  draw_light(c, project, { front }, true, front_tint, 1.0)

  --- @type [number, number, number][][]
  local struts = {}
  for _, i in ipairs(DEPTH_VERTICES) do
    struts[#struts + 1] = { front[i], back[i] }
  end
  draw_light(c, project, struts, false, color.rgb(120, 190, 210), 0.35)

  -- Ignition sweep: a bright pulse runs around the front outline, so even a
  -- settled frame has a focal point. Its three edges form one run, so the two
  -- vertices inside the pulse are lit once, like the rest of it.
  local lit = math.floor(((state.t * 0.9) % 1) * count) + 1
  --- @type [number, number, number][]
  local pulse = {}
  for offset = 0, 3 do
    pulse[#pulse + 1] = front[(lit + offset - 1) % count + 1]
  end
  draw_light(c, project, { pulse }, false, color.rgb(210, 255, 220), 1.1)

  c:text(
    TEXT,
    c.w / 2,
    text_y,
    color.rgb(205, 245, 220),
    { font = FONT, size = font_size, align = 'center' }
  )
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
  frame = nil,
}

-- img hands a local terminal the pixels through a temp file, so raw RGBA
-- costs one file write, while PNG encoding was over half of each frame's CPU.
-- Over SSH, img sends the pixels inline as base64 instead, and raw RGBA is
-- many times the size of the PNG, so there the encoder pays for itself.
local REMOTE = vim.env.SSH_CONNECTION ~= nil or vim.env.SSH_TTY ~= nil

--- The canvas's pixels in the form `show` uploads.
--- @return string
local function snapshot() return REMOTE and canvas.png.encode(c) or c:bytes() end

--- Show a frame. img uploads it under a new id and deletes the old frame only
--- once the new one is placed, so the swap never shows a gap.
--- @param bytes string What `snapshot` returned.
local function show(bytes)
  state.frame = bytes
  image:update {
    src = REMOTE and Img.png(bytes) or Img.rgba(bytes, c.w, c.h),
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
show(snapshot())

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
  local bytes = snapshot()
  -- A still frame would upload the same pixels again.
  if bytes == state.frame then return end
  show(bytes)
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
