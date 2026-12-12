--[[
Canvas cells - the glowing Neovim mark of examples/canvas.lua, drawn as text

With canvas.nvim on the runtimepath, open this file and run :luafile % in
Neovim 0.10 or newer, on any terminal with 256 colors. It needs no graphics
protocol: the example paints the mark at 4 times the size of a canvas of one
pixel per cell column and two per cell row, shrinks it into that canvas by
averaging, snaps it to 16 levels per channel with `img:quantize`, and
`canvas.cells` turns each frame into rows of half blocks, which the demo's
buffer shows as text colored by highlights.

The mark is a 3D wireframe projected by a small camera defined below: it sways
on its own, and the pointer nudges the yaw and pitch. Each group of connected
edges is stroked as one path, twice, in additive mode: a wide translucent halo
and a bright core. Light accumulates where groups cross instead of overwriting,
but a vertex inside a group is lit only once. The "Neovim" caption is
drawn with the font `canvas.font.default()` finds through the `vim.g.*`
preference chain.
--]]

vim.o.rtp = '.,' .. vim.o.rtp
local canvas = require 'canvas'
local color = canvas.color

local font_ok, font = pcall(canvas.font.default)
if not font_ok then
  vim.notify(tostring(font), vim.log.levels.ERROR)
  return
end
local FONT = font --[[@as canvas.Font]]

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

--- @class CellsExampleState
--- @field t number Seconds since the first frame.
--- @field last number Monotonic timestamp of the previous frame.
--- @field yaw number Smoothed pointer yaw target.
--- @field pitch number Smoothed pointer pitch target.
--- @field mx number Pointer x, 0..1 across the image.
--- @field my number Pointer y, 0..1 down the image.
--- @field alive boolean False after the tab closes; the timer checks it.
--- @field timer? uv.uv_timer_t
--- @field prev_mousemoveevent boolean The option's value before the demo set it.
--- @field frame? string The last frame's pixels, as `c:bytes()` returned them.
--- @field backdrop canvas.Color The Normal background the frame is drawn on.

-- The glow fades from the center to the rim as (1 - d)^2, sampled into stops
-- that the gradient interpolates between.
--- @type canvas.GradientStop[]
local GLOW = {}
for i = 0, 8 do
  GLOW[i + 1] = { i / 8, color.rgb(40, 120, 75, 36 * (1 - i / 8) ^ 2) }
end

--- Paint one frame: the rotated mark above, the static caption below.
--- @param c canvas.Image
--- @param state CellsExampleState
local function draw(c, state)
  -- Cells drop partial alpha, so the additive glow is blended onto the
  -- theme's own background here rather than by the terminal.
  c:fill(state.backdrop)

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

-- Close a previous run before opening another tab. The timer and the mouse
-- option are process-wide, so leaving them behind would stack animations.
local previous = _G.__canvas_cells_example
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
vim.wo[win].list = false
vim.wo[win].wrap = false
vim.wo[win].fillchars = 'eob: '

local cols = vim.api.nvim_win_get_width(win)
local rows = vim.api.nvim_win_get_height(win)
-- A cell is about twice as tall as it is wide, so two pixels stacked in one
-- cell are about square.
local c = canvas.image(cols, rows * 2)
-- The mark's strokes are sized in pixels, so drawn straight into `c` its
-- 1.4-pixel core would span 1.4 half-cells and hide the shape. Drawn 4 times
-- larger and averaged down, a line thinner than a cell dims the cell instead.
-- At 200x60 cells this costs about 12 ms a frame, against 45 ms at 8 times,
-- which looks little different.
local SCALE = 4

-- 'cube16' or 'xterm256': the palette each frame is snapped to.
--- @type canvas.QuantizePreset
local PALETTE = 'cube16'
local big = canvas.image(cols * SCALE, rows * 2 * SCALE)
local ns = vim.api.nvim_create_namespace 'CanvasCellsExample'

--- The theme's background, or black when the theme leaves it to the terminal.
--- @return canvas.Color
local function backdrop() return color.int(vim.api.nvim_get_hl(0, { name = 'Normal' }).bg or 0) end

--- @type CellsExampleState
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
  backdrop = backdrop(),
}

--- Draw a frame into `c`: large, then averaged down and snapped to
--- `PALETTE`. Dithering would scatter the colors so that neighboring cells
--- rarely share a pair and runs stop merging: at 200x60 cells it took 22500
--- marks a frame instead of 4200, and 38 ms instead of 19, so the animation
--- goes without it.
---
--- Pixels left at the snapped backdrop become transparent, so `canvas.cells`
--- leaves their colors unset and an empty cell is a plain space: the theme's
--- own background shows there, the cursor draws on it as on any text, and a
--- glow faint enough to snap to the backdrop does not leave a band of the
--- snapped color, which is only near the theme's.
local function render()
  draw(big, state)
  c:draw(big, 0, 0, { w = c.w, h = c.h, filter = 'area' })
  c:quantize(PALETTE, { dither = 'none' })
  local br, bg, bb =
    canvas.image(1, 1, state.backdrop):quantize(PALETTE, { dither = 'none' }):bytes():byte(1, 3)
  c:edit(function(data, w, h, stride)
    for y = 0, h - 1 do
      for x = 0, w - 1 do
        local p = data + y * stride + x * 4
        if p[0] == br and p[1] == bg and p[2] == bb then p[3] = 0 end
      end
    end
  end)
end

-- Neovim never frees a highlight group and allows about 20000, so the frame
-- is snapped to a fixed palette, each color with one group for text and one
-- for background: at most 8192 groups under 'cube16', or 480 under
-- 'xterm256', however long the demo runs. Each group carries its nearest
-- xterm index as well, so it also shows without 'termguicolors'.
--- @type table<string, true>
local defined = {}

--- The group that sets one side of a cell to a quantized color.
--- @param n integer
--- @param side 'fg'|'bg'
--- @return string
local function highlight(n, side)
  local name = ('CanvasCell%s%06x'):format(side, n)
  if not defined[name] then
    vim.api.nvim_set_hl(0, name, { [side] = n, ['cterm' .. side] = color.xterm(n) })
    defined[name] = true
  end
  return name
end

--- Write a frame into the buffer: one line per cell row, and one highlight
--- per side of each run, placed by the run's byte offset in its line. The two
--- marks over a run combine, the way a single mark stacking both groups
--- would from Neovim 0.11.
--- @param bytes string What `c:bytes()` returned for this frame.
local function show(bytes)
  state.frame = bytes
  local cell_rows = canvas.cells(c)
  local lines = {}
  for i, runs in ipairs(cell_rows) do
    local texts = {}
    for j, run in ipairs(runs) do
      texts[j] = run.text
    end
    lines[i] = table.concat(texts)
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for i, runs in ipairs(cell_rows) do
    local start = 0
    for _, run in ipairs(runs) do
      local stop = start + #run.text
      for side, n in pairs { fg = run.fg, bg = run.bg } do
        vim.api.nvim_buf_set_extmark(buf, ns, i - 1, start, {
          end_col = stop,
          hl_group = highlight(n, side),
        })
      end
      start = stop
    end
  end
end

--- Stop the animation and restore the mouse option.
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
  local active = _G.__canvas_cells_example
  if active and active.stop == stop then rawset(_G, '__canvas_cells_example', nil) end
  pcall(vim.api.nvim_del_augroup_by_name, 'CanvasCellsExample')
end

local group = vim.api.nvim_create_augroup('CanvasCellsExample', { clear = true })
vim.api.nvim_create_autocmd('WinClosed', {
  group = group,
  pattern = tostring(win),
  once = true,
  callback = stop,
})
-- A colorscheme clears every highlight group, ours included, and may change
-- the background the frame is drawn on, so the next frame redraws in full.
vim.api.nvim_create_autocmd('ColorScheme', {
  group = group,
  callback = function()
    defined = {}
    state.backdrop = backdrop()
    state.frame = nil
  end,
})

_G.__canvas_cells_example = { stop = stop, tab = tab }

-- The terminal only reports mouse *motion* when this is on; without it
-- getmousepos() is updated by clicks alone, so the mark would sit still as the
-- mouse moved. The previous value is restored on stop.
vim.o.mousemoveevent = true

--- Map the pointer into image space, if it is over this window.
---
--- The position is polled here, on the frame clock, rather than pushed in by a
--- mapping: steering must not consume input or abort a pending key sequence.
local function poll_mouse()
  local ok, mouse = pcall(vim.fn.getmousepos)
  if not ok or not mouse or mouse.winid ~= win then return end
  -- The image fills the window, which has no number or sign column, so the
  -- 1-based `wincol` and `winrow` map straight onto it.
  state.mx = (mouse.wincol - 1) / math.max(1, cols - 1)
  state.my = (mouse.winrow - 1) / math.max(1, rows - 1)
end

render()
show(c:bytes())

--- Draw and show one frame.
local function frame()
  if not state.alive then return end
  if not vim.api.nvim_win_is_valid(win) then return stop() end
  -- Drawing a frame while another tab is current would be wasted work.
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

  render()
  local bytes = c:bytes()
  -- A still frame would rewrite the same text and highlights.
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
