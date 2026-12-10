--- The drawing workloads that `benchmark.lua` times and `profile.lua` samples.
---
--- A workload is a fixed, deterministic sequence of frames: `frame(i)` draws
--- frame `i` the same way on every run and every machine, so two runs of one
--- workload do the same work, and a refactor that keeps the output keeps the
--- checksum. Each one isolates one kind of work, e.g. additive strokes or
--- gradient fills, because LuaJIT compiles each kind differently, and a mix
--- would hide which kind a change moved. `mixed` is the exception on purpose:
--- kinds that share code can slow each other down, and only a mix shows it.
---
--- `load` takes a checkout's root and loads canvas from that checkout, and
--- `export` makes such a checkout from a git ref: that is how the scripts
--- compare the working tree against a ref.

--- @class canvas.scripts.Workload
--- @field name string
--- @field about string
--- @field setup fun(): canvas.scripts.Run

--- @class canvas.scripts.Run
--- @field image canvas.Image What the frames draw into; its pixels are hashed.
--- @field frame fun(i: integer): string? Draws frame `i`; a returned string is hashed instead of the image.

local W, H = 640, 640

--- A deterministic stream of numbers in 0..1. math.random's sequence differs
--- between LuaJIT builds, which would make checksums differ between machines.
--- @param seed integer
--- @return fun(): number
local function rng(seed)
  local s = seed
  return function()
    s = (s * 1103515245 + 12345) % 2147483648
    return s / 2147483648
  end
end

local M = {}

--- A copy of `ref`'s files from the repository at `repo`, in a fresh temp
--- directory.
--- @param repo string
--- @param ref string
--- @return string
function M.export(repo, ref)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, 'p')
  local archive = vim.system({ 'git', '-C', repo, 'archive', ref }):wait()
  if archive.code ~= 0 then error(('git archive %s failed: %s'):format(ref, archive.stderr), 0) end
  local untar = vim.system({ 'tar', '-x', '-C', dir }, { stdin = archive.stdout }):wait()
  if untar.code ~= 0 then error(('extracting %s failed: %s'):format(ref, untar.stderr), 0) end
  return dir
end

--- @param root string The checkout whose `lua/` provides canvas.
--- @return canvas.scripts.Workload[]
function M.load(root)
  package.path = ('%s/lua/?.lua;%s/lua/?/init.lua;%s'):format(root, root, package.path)
  local canvas = require 'canvas'
  local color = canvas.color
  local font = canvas.font.default()

  -- The glow fades from the center to the rim as (1 - d)^2, sampled into stops
  -- that the gradient interpolates between.
  --- @type canvas.GradientStop[]
  local GLOW = {}
  for i = 0, 8 do
    GLOW[i + 1] = { i / 8, color.rgb(40, 120, 75, 36 * (1 - i / 8) ^ 2) }
  end

  --- Draw frame `i` of the `mixed` workload into `c`: a radial-gradient bloom, glowing outlines stroked twice in add mode, and a caption in
  --- over mode, the kinds of drawing an animated overlay combines.
  --- @param c canvas.Image
  --- @param i integer
  local function mixed(c, i)
    c:fill(color.TRANSPARENT)
    local cx, cy = W / 2, H * 0.45
    local radius = H * 0.34
    local glow = canvas.gradient.radial(cx, cy, radius, GLOW)
    c:fill_path(canvas.path():circle(cx, cy, radius), glow, { mode = 'add' })
    for ring = 1, 4 do
      local radius, sides = H * (0.1 + ring * 0.06), 5 + ring
      local path = canvas.path()
      for k = 0, sides - 1 do
        local a = (k / sides + i / 200 * ring) * 2 * math.pi
        local x, y = cx + math.cos(a) * radius, cy + math.sin(a) * radius
        if k == 0 then
          path:move_to(x, y)
        else
          path:line_to(x, y)
        end
      end
      path:close()
      local r, g, b = 60 + ring * 40, 240 - ring * 30, 150 + ring * 20
      c:stroke_path(path, color.rgb(r, g, b, 60), { width = 32, join = 'round', mode = 'add' })
      c:stroke_path(path, color.rgb(r, g, b, 255), { width = 1.4, join = 'round', mode = 'add' })
    end
    c:text(
      'Frame ' .. i,
      W / 2,
      H - 70,
      color.rgb(205, 245, 220),
      { font = font, size = 48, align = 'center' }
    )
  end

  --- @type canvas.scripts.Workload[]
  local workloads = {
    {
      name = 'mixed',
      about = 'a gradient bloom, glow strokes in add mode, and a caption, in one frame',
      setup = function()
        local c = canvas.image(W, H)
        return { image = c, frame = function(i) mixed(c, i) end }
      end,
    },
    {
      name = 'stroke-add',
      about = 'wide translucent polylines in add mode, like glow halos',
      setup = function()
        local c = canvas.image(W, H)
        return {
          image = c,
          frame = function(i)
            local r = rng(i)
            c:fill(color.TRANSPARENT)
            for _ = 1, 12 do
              local p = canvas.path():move_to(r() * W, r() * H)
              for _ = 1, 6 do
                p:line_to(r() * W, r() * H)
              end
              local tint = color.rgb(r() * 255, r() * 255, r() * 255, 40 + r() * 60)
              c:stroke_path(p, tint, { width = 4 + r() * 28, join = 'round', mode = 'add' })
            end
          end,
        }
      end,
    },
    {
      name = 'fill-over',
      about = 'opaque and translucent circles and polygons in over mode',
      setup = function()
        local c = canvas.image(W, H)
        return {
          image = c,
          frame = function(i)
            local r = rng(i)
            c:fill(color.rgb(20, 20, 30))
            for _ = 1, 40 do
              local tint = color.rgb(r() * 255, r() * 255, r() * 255, 80 + r() * 175)
              local path = canvas.path():circle(r() * W, r() * H, 10 + r() * 80)
              c:fill_path(path, tint)
              local x, y = r() * W, r() * H
              local tri = canvas.path():polygon {
                { x, y },
                { x + r() * 120, y + r() * 40 },
                { x + r() * 40, y + r() * 120 },
              }
              c:fill_path(tri, tint)
            end
          end,
        }
      end,
    },
    {
      name = 'text',
      about = 'lines of outline text at several sizes',
      setup = function()
        local c = canvas.image(W, H)
        return {
          image = c,
          frame = function(i)
            c:fill(color.TRANSPARENT)
            local y = 0
            for line = 1, 12 do
              local scale = 1 + (line + i) % 4
              c:text(('line %d of frame %d'):format(line, i), 4, y, color.rgb(230, 230, 230), {
                font = font,
                size = 8 * scale,
              })
              y = y + 12 * scale
            end
          end,
        }
      end,
    },
    {
      name = 'gradient',
      about = 'radial and linear gradient fills, which paint per pixel',
      setup = function()
        local c = canvas.image(W, H)
        return {
          image = c,
          frame = function(i)
            local r = rng(i)
            c:fill(color.TRANSPARENT)
            for _ = 1, 6 do
              local x, y, radius = r() * W, r() * H, 40 + r() * 160
              local g = canvas.gradient.radial(x, y, radius, {
                { 0, color.rgb(255, 220, 120, 220) },
                { 1, color.rgb(40, 0, 80, 0) },
              })
              c:fill_path(canvas.path():circle(x, y, radius), g, { mode = 'add' })
            end
            local g = canvas.gradient.linear(0, 0, W, H, {
              { 0, color.rgb(0, 80, 160, 120) },
              { 1, color.rgb(160, 40, 0, 120) },
            })
            c:fill_path(canvas.path():rect(40, 40, W - 80, H - 80), g)
          end,
        }
      end,
    },
    {
      name = 'png-encode',
      about = 'PNG encoding of one frame of mixed',
      setup = function()
        local c = canvas.image(W, H)
        mixed(c, 1)
        return {
          image = c,
          frame = function() return canvas.png.encode(c) end,
        }
      end,
    },
  }
  return workloads
end

--- The workload named `name` among `workloads`.
--- @param workloads canvas.scripts.Workload[]
--- @param name string
--- @return canvas.scripts.Workload
function M.find(workloads, name)
  for _, w in ipairs(workloads) do
    if w.name == name then return w end
  end
  local names = vim.tbl_map(function(w) return w.name end, workloads)
  error(('no workload named %q; there are %s'):format(name, table.concat(names, ', ')), 0)
end

return M
