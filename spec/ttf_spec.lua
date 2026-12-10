local Test = require 'canvas.vendor.test'
local canvas = require 'canvas'
local pixel = require 'spec.support.pixel'
local describe, it, pending = Test.describe, Test.it, Test.pending
local assert = Test.assert
local color = canvas.color

--- @param paths string[]
--- @return string? bytes
local function read_first(paths)
  for _, p in ipairs(paths) do
    local f = io.open(p, 'rb')
    if f then
      local bytes = f:read '*a'
      f:close()
      return bytes
    end
  end
  return nil
end

local ARIAL = {
  '/System/Library/Fonts/Supplemental/Arial.ttf',
  '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf',
  '/usr/share/fonts/TTF/DejaVuSans.ttf',
  'C:/Windows/Fonts/arial.ttf',
}

describe('TrueType fonts', function()
  local bytes = read_first(ARIAL)
  if not bytes then
    pending 'needs a system TrueType font'
    return
  end

  it('loads by bytes and lays out outline glyphs', function()
    local font = canvas.font.truetype(bytes, { size = 32 })
    assert.ok(font:has(65), 'has A')
    assert.equal(font:has(0xE001), false)
    local l = font:layout('AV', { size = 32 })
    assert.equal(#l.placed, 2)
    assert.ok(l.placed[2].x > 0, 'second glyph placed after the first')
  end)

  it('applies kerning between glyphs in layout', function()
    local font = canvas.font.truetype(bytes, { size = 32 })
    local wa = font:measure('A', { size = 32 })
    local wv = font:measure('V', { size = 32 })
    local w = font:measure('AV', { size = 32 })
    assert.ok(w < wa + wv, ('AV kerned narrower than A+V: %s < %s+%s'):format(w, wa, wv))
  end)

  it('applies GPOS kerning from a font with no legacy kern table', function()
    local gpos_only = read_first { '/System/Library/Fonts/NewYork.ttf' }
    if not gpos_only then
      pending 'needs a GPOS-only system font'
      return
    end
    local font = canvas.font.truetype(gpos_only, { size = 32 })
    local wa = font:measure('A', { size = 32 })
    local wv = font:measure('V', { size = 32 })
    local w = font:measure('AV', { size = 32 })
    assert.ok(w < wa + wv, ('GPOS AV kerned narrower than A+V: %s < %s+%s'):format(w, wa, wv))
  end)

  it('renders anchor composites (accented letters)', function()
    local font = canvas.font.truetype(bytes, { size = 32 })
    local img = canvas.image(48, 48)
    img:text('\195\169', 0, 0, color.WHITE, { font = font, size = 32 })
    local ink_top_right = false
    local get = pixel.reader(img)
    for y = 0, 11 do
      for x = 4, 47 do
        if select(4, get(x, y)) > 0 then ink_top_right = true end
      end
    end
    assert.ok(ink_top_right, 'accent inks above the x-height')
  end)

  it('selects faces from a TrueType collection by index', function()
    local ttc = read_first { '/System/Library/Fonts/Helvetica.ttc' }
    if not ttc then
      pending 'needs a system TrueType collection'
      return
    end
    local face = canvas.font.truetype(ttc, { index = 1, size = 32 })
    assert.ok(face:has(65), 'second face has A')
    assert.ok(canvas.font.truetype(ttc, { size = 32 }):has(65), 'first face by default has A')
    assert.raises(function() return canvas.font.truetype(ttc, { index = 99 }) end, 'font.truetype')
    assert.raises(function() return canvas.font.truetype(bytes, { index = 1 }) end, 'font.truetype')
  end)

  it('rejects bytes that are not a TrueType font', function()
    assert.raises(function() return canvas.font.truetype 'not a font' end, 'not a TrueType font')
  end)

  it('renders glyphs whose flag runs use repeats', function()
    local font = canvas.font.truetype(bytes, { size = 32 })
    for _, ch in ipairs { 'e', 'v', 'm' } do
      local img = canvas.image(64, 48)
      img:text(ch, 0, 0, color.WHITE, { font = font, size = 32 })
      local ink, get = 0, pixel.reader(img)
      for y = 0, img.h - 1 do
        for x = 0, img.w - 1 do
          if select(4, get(x, y)) > 0 then ink = ink + 1 end
        end
      end
      assert.ok(ink > 100, ('%s inks %d pixels'):format(ch, ink))
    end
  end)

  it('renders Menlo glyphs whose flag runs use repeats', function()
    local menlo = read_first { '/System/Library/Fonts/Menlo.ttc' }
    if not menlo then
      pending 'needs Menlo'
      return
    end
    local font = canvas.font.truetype(menlo, { size = 32 })
    for _, ch in ipairs { 'e', 'v', 'm' } do
      local img = canvas.image(64, 48)
      img:text(ch, 0, 0, color.WHITE, { font = font, size = 32 })
      local ink, get = 0, pixel.reader(img)
      for y = 0, img.h - 1 do
        for x = 0, img.w - 1 do
          if select(4, get(x, y)) > 0 then ink = ink + 1 end
        end
      end
      assert.ok(ink > 100, ('Menlo %s inks %d pixels'):format(ch, ink))
    end
  end)
end)

describe('font.find', function()
  local path = nil
  for _, p in ipairs(ARIAL) do
    local f = io.open(p, 'rb')
    if f then
      f:close()
      path = p
      break
    end
  end
  if not path then
    pending 'needs a system TrueType font'
    return
  end

  it('finds a font by path', function()
    local font = canvas.font.find(path, { size = 32 })
    assert.ok(font:has(65), 'found font has A')
  end)

  it('rejects a path that cannot be read', function()
    assert.raises(function() return canvas.font.find '/nonexistent/nope.ttf' end, 'font.find')
  end)

  it('finds a font by family name', function()
    local family = path:match 'Arial%.ttf$' and 'Arial' or 'DejaVu Sans'
    local font = canvas.font.find(family, { size = 32 })
    assert.ok(font:has(65), 'family font has A')
    local styled = canvas.font.find(family .. ':h12', { size = 32 })
    assert.ok(styled:has(65), 'guifont-style entry has A')
  end)

  it('rejects a family that is not installed', function()
    assert.raises(function() return canvas.font.find 'CanvasNoSuchFamilyXYZ' end, 'font.find')
  end)

  it('default() follows vim.g.canvas_font', function()
    local saved = vim.g.canvas_font
    vim.g.canvas_font = path
    local ok, result = pcall(canvas.font.default, { size = 32 })
    vim.g.canvas_font = saved
    assert.ok(ok, tostring(result))
    assert.ok(result:has(65), 'default font has A')
  end)

  it('default() raises when vim.g.canvas_font names nothing usable', function()
    local saved = vim.g.canvas_font
    for _, setting in ipairs { '/nonexistent/nope.ttf', 'CanvasNoSuchFamilyXYZ' } do
      vim.g.canvas_font = setting
      local ok, err = pcall(canvas.font.default, { size = 32 })
      vim.g.canvas_font = saved
      assert.equal(ok, false)
      assert.contains(tostring(err), 'vim.g.canvas_font')
      assert.contains(tostring(err), setting)
    end
  end)

  it('default() follows guifont', function()
    local family = path:match 'Arial%.ttf$' and 'Arial' or 'DejaVu Sans'
    local saved_font, saved_canvas, saved_guifont = vim.g.font, vim.g.canvas_font, vim.o.guifont
    vim.g.font, vim.g.canvas_font = nil, nil
    vim.o.guifont = family .. ':h12'
    local ok, result = pcall(canvas.font.default, { size = 32 })
    vim.g.font, vim.g.canvas_font, vim.o.guifont = saved_font, saved_canvas, saved_guifont
    assert.ok(ok, tostring(result))
    assert.ok(result:has(65), 'default font has A')
  end)
end)

describe('TrueType fonts built for the spec', function()
  local builder = require 'spec.support.ttf_builder'

  --- @param bytes string
  --- @param str string
  --- @return fun(x: integer, y: integer): integer alpha
  local function draw(bytes, str)
    local img = canvas.image(40, 30)
    img:text(str, 0, 0, color.WHITE, { font = canvas.font.truetype(bytes), size = 10 })
    local get = pixel.reader(img)
    return function(x, y) return select(4, get(x, y)) end
  end

  --- A font whose 'A' and 'V' each advance 10 pixels at size 10, kerned
  --- by `gpos`; the width of "AV" is 20 plus the kerning that applies.
  --- @param gpos canvas.spec.Gpos
  --- @return number
  local function av_width(gpos)
    local bytes = builder.build {
      glyphs = {
        { cp = 65, advance = 10, contours = builder.box(0, 0, 5, 5) },
        { cp = 86, advance = 10, contours = builder.box(0, 0, 5, 5) },
      },
      gpos = gpos,
    }
    return (canvas.font.truetype(bytes):measure('AV', { size = 10 }))
  end

  local A, V = 1, 2
  local AV_PAIR = { format = 1, pairs = { [A] = { [V] = -3 } } }
  local AV_CLASS =
    { format = 2, class1 = { [A] = 1 }, class2 = { [V] = 1 }, values = { [1] = { [1] = -2 } } }

  it('places a composite part by a negative byte offset', function()
    local bytes = builder.build {
      glyphs = {
        { advance = 30, contours = builder.box(10, 0, 12, 2) },
        { cp = 66, advance = 30, components = { { glyph = 1, dx = -5, dy = 0 } } },
      },
    }
    local alpha = draw(bytes, 'B')
    assert.equal(alpha(5, 18), 255)
    assert.equal(alpha(10, 18), 0)
  end)

  it('applies a two-by-two component matrix with scale10 shearing x by y', function()
    local bytes = builder.build {
      glyphs = {
        { advance = 30, contours = builder.box(0, 0, 2, 10) },
        {
          cp = 66,
          advance = 30,
          components = { { glyph = 1, dx = 0, dy = 0, matrix = { 1, 0, 1, 1 } } },
        },
      },
    }
    local alpha = draw(bytes, 'B')
    assert.equal(alpha(10, 10), 255)
    assert.equal(alpha(1, 10), 0)
  end)

  it('applies only the first subtable of a lookup that covers a pair', function()
    local width =
      av_width { features = { { 0 } }, lookups = { { subtables = { AV_PAIR, AV_CLASS } } } }
    assert.equal(width, 17)
  end)

  it('applies the lookups of every kern feature record', function()
    local width = av_width {
      features = { { 0 }, { 1 } },
      lookups = { { subtables = { AV_PAIR } }, { subtables = { AV_CLASS } } },
    }
    assert.equal(width, 15)
  end)

  it('applies a lookup once when several kern feature records share it', function()
    local width =
      av_width { features = { { 0 }, { 0 } }, lookups = { { subtables = { AV_PAIR } } } }
    assert.equal(width, 17)
  end)

  it('applies kerning stored in extension lookups', function()
    local width = av_width {
      features = { { 0 } },
      lookups = { { extension = true, subtables = { AV_PAIR } } },
    }
    assert.equal(width, 17)
  end)
end)

describe('font.find through fontconfig', function()
  local builder = require 'spec.support.ttf_builder'

  -- A private-use code point no installed font draws, so only the stub has it.
  local MARK = 0xE123

  --- Runs `fn` while `fc-match` answers every query with `reply(pattern)`.
  --- @param reply fun(pattern: string): string
  --- @param fn fun()
  local function with_fc_match(reply, fn)
    local exepath, system = vim.fn.exepath, vim.fn.system
    --- @param name string
    vim.fn.exepath = function(name)
      return name == 'fc-match' and '/usr/bin/fc-match' or exepath(name)
    end
    vim.fn.system = function(cmd)
      return reply((cmd --[[@as string[] ]])[#cmd])
    end
    local ok, err = pcall(fn)
    vim.fn.exepath, vim.fn.system = exepath, system
    if not ok then error(err, 0) end
  end

  --- Writes a font of `family` to a path with a space in it.
  --- @param family string
  --- @return string path
  local function font_file(family)
    local path = vim.fn.tempname() .. ' font.ttf'
    local f = assert(io.open(path, 'wb'))
    f:write(builder.build {
      family = family,
      glyphs = { { cp = MARK, advance = 10, contours = builder.box(0, 0, 5, 5) } },
    })
    f:close()
    return path
  end

  it('loads the file and face fc-match names', function()
    local path = font_file 'Canvas Stub One'
    with_fc_match(
      function() return path .. ' 0\n' end,
      function() assert.ok(canvas.font.find('Canvas Stub One'):has(MARK), 'found the stub font') end
    )
  end)

  it('reads underscores in a guifont family as spaces', function()
    local path = font_file 'Canvas Stub Two'
    local saved = { vim.g.canvas_font, vim.g.font, vim.o.guifont }
    vim.g.canvas_font, vim.g.font, vim.o.guifont = nil, nil, 'Canvas_Stub_Two:h12'
    local ok, err = pcall(
      with_fc_match,
      function(pattern) return pattern == 'Canvas Stub Two' and path .. ' 0\n' or '' end,
      function() assert.ok(canvas.font.default():has(MARK), 'found the stub font') end
    )
    vim.g.canvas_font, vim.g.font, vim.o.guifont = saved[1], saved[2], saved[3]
    if not ok then error(err, 0) end
  end)
end)
