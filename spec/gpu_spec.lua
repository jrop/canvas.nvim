--- The GPU backend draws what the CPU backend draws, to within one level per
--- channel: it sums coverage in fixed point and blends in 32-bit floats, where
--- the CPU uses doubles. Each case draws one scene on both backends and
--- compares the bytes. Without a usable GPU the cases are pending; CI runs them
--- on a software Vulkan driver.

local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
-- See spec/support/tiny_font.lua for its glyphs.
local tiny = require 'spec.support.tiny_font'
local describe, it, pending = Test.describe, Test.it, Test.pending
local assert = Test.assert
local color = canvas.color

local available, why = canvas.backend._use 'gpu'
canvas.backend._use 'cpu'

--- `scene()`'s image as bytes, drawn on backend `name`.
--- @param name 'cpu'|'gpu'
--- @param scene fun(): canvas.Image
--- @return string
local function drawn(name, scene)
  assert.ok(canvas.backend._use(name))
  local ok, bytes = pcall(function()
    local img = scene()
    -- A failure would switch to the CPU, and compare the CPU with itself.
    assert.equal((canvas.backend()), name)
    return img:bytes()
  end)
  canvas.backend._use 'cpu'
  if not ok then error(bytes, 0) end
  return bytes
end

--- Check that `scene` draws the same on both backends, to within one level per
--- channel, naming the worst byte when it does not.
--- @param scene fun(): canvas.Image
local function same(scene)
  local want, got = drawn('cpu', scene), drawn('gpu', scene)
  assert.equal(#got, #want)
  local worst, at = 0, 0
  for i = 1, #want do
    local d = math.abs(got:byte(i) - want:byte(i))
    if d > worst then
      worst, at = d, i
    end
  end
  assert.ok(
    worst <= 1,
    ('byte %d (pixel %d, channel %d) differs by %d'):format(at, (at - 1) / 4, (at - 1) % 4, worst)
  )
end

describe('the GPU backend', function()
  if not available then
    pending('needs a GPU: ' .. tostring(why))
    return
  end

  it('fills a solid rectangle as the CPU does', function()
    same(function()
      local img = canvas.image(16, 12)
      img:fill_path(canvas.path():rect(2, 3, 9, 5), color.rgb(200, 100, 50))
      return img
    end)
  end)

  it('antialiases curved and fractional edges as the CPU does', function()
    same(function()
      local img = canvas.image(40, 30)
      img:fill_path(canvas.path():circle(17.3, 14.6, 11.2), color.WHITE)
      img:fill_path(canvas.path():rect(30.25, 2.5, 7.4, 20.75), color.rgb(10, 200, 90))
      return img
    end)
  end)

  it('clips shapes that run past every edge as the CPU does', function()
    same(function()
      local img = canvas.image(24, 16)
      -- Across the left and top edges, across the right and bottom ones,
      -- and a triangle wholly left of the image, which must cover nothing.
      img:fill_path(canvas.path():circle(-3.5, -2.2, 9.7), color.rgb(250, 20, 20))
      img:fill_path(
        canvas.path():polygon { { 10.3, 9.1 }, { 31.7, 4.4 }, { 26.2, 22.8 } },
        color.rgb(20, 20, 250)
      )
      img:fill_path(canvas.path():polygon { { -9, 2 }, { -2, 8 }, { -6, 14 } }, color.WHITE)
      return img
    end)
  end)

  it('applies both fill rules as the CPU does', function()
    for _, rule in ipairs { 'nonzero', 'evenodd' } do
      same(function()
        local img = canvas.image(30, 30)
        -- Two overlapping squares wound the same way, plus a star whose
        -- center the path winds around twice.
        local squares = canvas.path():rect(3.5, 3.5, 14, 14):rect(9.2, 9.2, 14, 14)
        img:fill_path(squares, color.rgb(200, 200, 0), { rule = rule })
        local star = canvas.path()
        for k = 0, 4 do
          local a = k * 4 * math.pi / 5 - math.pi / 2
          local x, y = 15 + 13 * math.cos(a), 15 + 13 * math.sin(a)
          if k == 0 then
            star:move_to(x, y)
          else
            star:line_to(x, y)
          end
        end
        img:fill_path(star:close(), color.rgb(0, 120, 255, 180), { rule = rule })
        return img
      end)
    end
  end)

  it('blends in every mode, with opacity, as the CPU does', function()
    for _, mode in ipairs { 'over', 'add', 'replace' } do
      same(function()
        local img = canvas.image(32, 24, color.rgb(30, 60, 90, 160))
        local glow = canvas.path():move_to(2, 20):line_to(16, 3):line_to(30, 18)
        img:stroke_path(glow, color.rgb(110, 240, 150, 70), {
          width = 9,
          join = 'round',
          cap = 'round',
          mode = mode,
        })
        img:fill_path(canvas.path():circle(16, 12, 7), color.rgb(250, 120, 10, 200), {
          mode = mode,
          opacity = 0.6,
        })
        return img
      end)
    end
  end)

  it('fills a whole image with a color or a gradient as the CPU does', function()
    same(function() return canvas.image(20, 10, color.rgb(12, 34, 56, 78)) end)
    same(function()
      local stops = { { 0, '#5e81ac' }, { 0.4, color.rgb(255, 255, 255, 0) }, { 1, '#b48ead' } }
      return canvas.image(40, 16):fill(canvas.gradient.linear(3, 0, 37, 16, stops))
    end)
    same(function()
      local stops = { { 0, color.WHITE }, { 1, color.rgb(0, 0, 80) } }
      return canvas.image(24, 24):fill(canvas.gradient.radial(9, 14, 13.5, stops))
    end)
  end)

  it('lays a gradient out through a transform as the CPU does', function()
    same(function()
      local img = canvas.image(36, 36, color.rgb(20, 20, 20))
      local t = canvas.transform():translate(18, 18):rotate(0.6):scale(1.3, 0.8)
      local stops = { { 0, '#bf616a' }, { 0.5, '#ebcb8b' }, { 1, '#a3be8c' } }
      img:fill_path(
        canvas.path():rect(-12, -9, 24, 18),
        canvas.gradient.linear(-12, 0, 12, 0, stops),
        { transform = t }
      )
      img:fill_path(
        canvas.path():circle(0, 0, 6),
        canvas.gradient.radial(0, 0, 6, { { 0, color.WHITE }, { 1, color.TRANSPARENT } }),
        { transform = t, mode = 'add' }
      )
      return img
    end)
  end)

  it('draws an image, scaled or turned, under either filter, as the CPU does', function()
    --- A 6 x 4 checker of colors, with one translucent texel.
    local function source()
      local bytes = {}
      for y = 0, 3 do
        for x = 0, 5 do
          local a = (x == 2 and y == 1) and 40 or 255
          bytes[#bytes + 1] = string.char(x * 50, y * 80, (x + y) % 2 * 255, a)
        end
      end
      return canvas.image.from_bytes(6, 4, table.concat(bytes))
    end
    for _, filter in ipairs { 'bilinear', 'nearest' } do
      same(function()
        local img = canvas.image(40, 30, color.rgb(40, 40, 40))
        local src = source()
        img:draw(src, 2, 3, { filter = filter })
        img:draw(src, 10.5, 1.25, { w = 25, h = 13.5, filter = filter })
        img:draw(src, 0, 0, {
          w = 18,
          h = 12,
          filter = filter,
          transform = canvas.transform():translate(20, 16):rotate(0.4),
          opacity = 0.8,
        })
        return img
      end)
    end
  end)

  it('clips to a mask, rows of any width, as the CPU does', function()
    same(function()
      local img = canvas.image(23, 17, color.rgb(0, 0, 60))
      local mask = canvas.mask(23, 17)
      mask:fill_path(canvas.path():circle(8.4, 8.6, 6.3))
      mask:fill_path(canvas.path():rect(12.5, 3.25, 9, 11), { rule = 'evenodd' })
      img:fill_path(canvas.path():rect(0, 0, 23, 17), color.rgb(255, 200, 0), { clip = mask })
      img:stroke_path(
        canvas.path():move_to(0, 0):line_to(23, 17),
        color.rgb(0, 255, 255, 128),
        { width = 5, clip = mask, mode = 'add' }
      )
      return img
    end)
  end)

  it('draws into and edits a view, and nothing outside it, as the CPU does', function()
    --- @param whole boolean Compare the parent rather than the view.
    local function scene(whole)
      return function()
        local img = canvas.image(20, 14, color.rgb(9, 9, 9))
        local v = img:view(5, 3, 11, 8)
        v:fill_path(canvas.path():circle(4, 4, 6.5), color.rgb(240, 80, 80))
        v:fill(color.rgb(0, 0, 0, 0)):fill_path(canvas.path():rect(1, 1, 30, 3), color.WHITE)
        v:edit(function(data, w, h, stride)
          for y = 0, h - 1 do
            local p = data + y * stride + (w - 1) * 4
            p[0], p[1], p[2], p[3] = 1, 2, y, 255
          end
        end)
        return whole and img or v
      end
    end
    same(scene(false))
    same(scene(true))
  end)

  it('keeps drawing, editing, and copying in the order they were called', function()
    same(function()
      local img = canvas.image(24, 16, color.rgb(20, 20, 20))
      img:fill_path(canvas.path():rect(2, 2, 12, 8), color.rgb(200, 0, 0))
      img:edit(function(data, w, h, stride)
        for y = 0, h - 1 do
          for x = 0, w - 1, 3 do
            local p = data + y * stride + x * 4
            p[1] = 255
          end
        end
      end)
      img:fill_path(canvas.path():circle(12, 8, 5.5), color.rgb(0, 0, 255, 160))
      -- A copy reads the image as drawn so far, then more is drawn on both.
      local copy = img:clone()
      img:fill_path(canvas.path():rect(0, 12, 24, 4), color.WHITE)
      copy:fill_path(canvas.path():rect(0, 0, 24, 3), color.rgb(0, 255, 0))
      img:draw(copy, 14, 0, { w = 10, h = 7 })
      return img
    end)
  end)

  it('draws a frame of many more fills than one batch holds', function()
    same(function()
      local img = canvas.image(64, 64)
      for i = 0, 599 do
        local x, y = (i * 37) % 64, (i * 53) % 64
        img:fill_path(
          canvas.path():circle(x + 0.3, y + 0.6, 1.5 + i % 4),
          color.rgb(i % 256, (i * 7) % 256, 200, 120),
          { mode = i % 2 == 0 and 'over' or 'add' }
        )
      end
      return img
    end)
  end)

  it('draws a frame that mixes targets, sources, and masks as the CPU does', function()
    same(function()
      local a = canvas.image(20, 14, color.rgb(10, 10, 40))
      local b = canvas.image(20, 14, color.rgb(40, 10, 10))
      local out = canvas.image(48, 32, color.rgb(5, 5, 5))
      -- A is drawn into, then drawn into out, in the same frame.
      a:fill_path(canvas.path():circle(10, 7, 6), color.rgb(250, 200, 0))
      b:fill_path(canvas.path():rect(2, 2, 16, 10), color.rgb(0, 200, 250, 180))
      out:draw(a, 1, 1)
      out:draw(b, 26, 1, { filter = 'nearest' })
      -- Two masks, one filled in this frame, with unclipped fills between.
      local left, right = canvas.mask(48, 32), canvas.mask(48, 32)
      left:fill_path(canvas.path():rect(0, 0, 24, 32))
      right:fill_path(canvas.path():circle(36, 20, 9.5))
      out:fill_path(canvas.path():rect(4, 16, 40, 12), color.rgb(255, 0, 255, 200), { clip = left })
      out:fill_path(canvas.path():circle(24, 16, 3.5), color.WHITE)
      out:fill_path(canvas.path():rect(4, 16, 40, 12), color.rgb(0, 255, 0, 120), {
        clip = right,
        mode = 'add',
      })
      -- Two views of out, each drawn into.
      out:view(2, 2, 10, 10):fill_path(canvas.path():circle(5, 5, 4), color.rgb(0, 0, 255))
      out:view(36, 0, 12, 12):fill(color.rgb(80, 80, 80, 160))
      return out
    end)
  end)

  it('draws text at any scale, place, and alignment as the CPU does', function()
    local cases = {
      { 'Hello, 01', 2, 3, {} },
      { 'Scale 2', 40, 2, { scale = 2, align = 'center' } },
      -- Glyph pixels straddle image pixels.
      { 'fractions', 3.3, 2.7, { scale = 1.5 } },
      { 'tiny', 1.25, 0.5, { scale = 0.75 } },
      -- Glyphs overlap, so their coverage adds up and saturates.
      { 'overlap', 2, 4, { scale = 2, spacing = -5 } },
      { 'two\nlines', 40, 16, { align = 'right', valign = 'middle', line_height = 11 } },
    }
    for _, case in ipairs(cases) do
      same(function()
        local img = canvas.image(80, 32, color.rgb(20, 30, 40))
        img:text(case[1], case[2], case[3], color.rgb(230, 220, 120), case[4])
        return img
      end)
    end
  end)

  it('draws text with a clip, opacity, and a blend mode as the CPU does', function()
    same(function()
      local img = canvas.image(64, 24, color.rgb(0, 0, 80))
      local mask = canvas.mask(64, 24)
      mask:fill_path(canvas.path():circle(30, 12, 13.5))
      img:text('Clipped!', 1.5, 4.25, color.rgb(255, 120, 0), {
        scale = 1.75,
        clip = mask,
        opacity = 0.7,
        mode = 'add',
      })
      img:text('over', 8, 14, '#ffffffc0', { scale = 1.25 })
      return img
    end)
  end)

  it('draws a frame of many more labels than one batch holds, in two fonts', function()
    same(function()
      local img = canvas.image(96, 64, color.rgb(10, 10, 20))
      for i = 0, 599 do
        local x, y = (i * 29) % 90 - 4, (i * 13) % 64 - 3
        img:text(
          i % 3 == 0 and 'Ag?' or ('w%d'):format(i),
          x + 0.25,
          y + 0.5,
          color.rgb(i % 256, 200, 120, 160),
          {
            font = i % 2 == 0 and tiny or nil,
            scale = 0.5 + (i % 4) * 0.5,
            mode = i % 5 == 0 and 'add' or 'over',
          }
        )
      end
      return img
    end)
  end)

  it('draws text cut off by every edge as the CPU does', function()
    same(function()
      local img = canvas.image(40, 20)
      -- Each line starts before the left edge and ends past the right one;
      -- the first starts above the top, and the last ends below the bottom.
      img:text('cut off on every side\nand here too\nand below', -13.5, -5.25, color.WHITE, {
        scale = 1.5,
      })
      return img
    end)
  end)

  it('draws large glyphs over many tiles, with empty lines between, as the CPU does', function()
    same(function()
      local img = canvas.image(96, 96, color.rgb(30, 0, 30))
      img:text('W\n\n\ni!', 3.5, 1, color.rgb(255, 240, 200), { scale = 5.25, line_height = 22 })
      return img
    end)
  end)

  it('draws turned text as the CPU does', function()
    same(function()
      local img = canvas.image(48, 48)
      local t = canvas.transform():translate(24, 24):rotate(0.5)
      img:text('Turn', -16, -4, color.WHITE, { transform = t })
      return img
    end)
  end)

  it('covers shapes far wider than a row is split into, as the CPU does', function()
    for _, rule in ipairs { 'nonzero', 'evenodd' } do
      same(function()
        local img = canvas.image(1000, 24, color.rgb(10, 10, 10))
        -- Many crossings per row, and edges at fractional positions all along.
        local zigzag = canvas.path():move_to(0.5, 2)
        for i = 1, 40 do
          zigzag:line_to(i * 24.7, i % 2 == 0 and 2.25 or 21.5)
        end
        zigzag:line_to(999.5, 22):line_to(0.5, 22):close()
        img:fill_path(zigzag, color.rgb(250, 180, 40, 200), { rule = rule })
        -- Two overlapping wide bands, and one ending on a multiple of 16.
        img:fill_path(
          canvas.path():rect(3.3, 6, 990, 6):rect(500.5, 9, 480, 8),
          color.rgb(0, 160, 255, 150),
          {
            rule = rule,
            mode = 'add',
          }
        )
        img:fill_path(canvas.path():rect(0, 14, 640, 4), color.WHITE, { rule = rule })
        return img
      end)
    end
  end)

  it('covers wide shapes in more rows than one batch holds', function()
    -- 170 bands of 400 rows each, all wide enough to scan a workgroup a row,
    -- take more accumulation cells than one batch holds, so the frame drains
    -- partway and its rows are numbered again in the next batch.
    same(function()
      local img = canvas.image(400, 400)
      for i = 0, 169 do
        img:fill_path(
          canvas.path():rect(i * 0.5 + 0.25, 0, 300.5, 400),
          color.rgb(i, 255 - i, 128, 12),
          { mode = 'add' }
        )
      end
      return img
    end)
  end)

  it('keeps drawing as batches grow past half the largest binding', function()
    -- Four image-sized fills make a batch of about 17 million cells, 68 MB;
    -- five more of a little less make a larger one, so the GPU's buffers grow
    -- again, past what one binding may span when grown by doubling.
    same(function()
      local img = canvas.image(2000, 2125)
      for i = 1, 4 do
        img:fill_path(canvas.path():rect(0, 0, 2000, 2125), color.rgb(40 * i, 0, 0))
      end
      canvas.flush()
      for i = 1, 5 do
        img:fill_path(canvas.path():rect(0, 0, 2000, 2000), color.rgb(0, 40 * i, 0))
      end
      return img
    end)
  end)

  it('names the backend in use, and why it is not the GPU', function()
    assert.ok(canvas.backend._use 'gpu')
    assert.deep_equal({ canvas.backend() }, { 'gpu' })
    assert.ok(canvas.backend._use 'cpu')
    local name, reason = canvas.backend()
    assert.equal(name, 'cpu')
    assert.equal(type(reason), 'string')
  end)

  -- Last, because a failure ends the GPU for the rest of the process.
  it('falls back to the CPU for good when the GPU fails mid-frame', function()
    --- @param img canvas.Image
    local function frame(img)
      img:fill(color.rgb(5, 5, 5))
      img:fill_path(canvas.path():circle(10, 8, 6.5), color.rgb(250, 60, 120, 200))
      return img:bytes()
    end
    assert.ok(canvas.backend._use 'gpu')
    local img = canvas.image(20, 16)
    frame(img)
    canvas.backend._break()
    frame(img)
    local name, reason = canvas.backend()
    assert.equal(name, 'cpu')
    -- The GPU really failed: the reason is wgpu-native's own error.
    assert.contains(reason, 'canvas.gpu:')
    assert.contains(reason, 'Validation')
    assert.equal(frame(img), frame(canvas.image(20, 16)))
    assert.equal(canvas.backend._use 'gpu', nil)
  end)
end)
