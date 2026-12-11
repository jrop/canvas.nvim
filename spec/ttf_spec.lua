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

  local gpos_only = read_first { '/System/Library/Fonts/NewYork.ttf' }
  local gpos_case = 'applies GPOS kerning from a font with no legacy kern table'
  if gpos_only then
    it(gpos_case, function()
      local font = canvas.font.truetype(gpos_only, { size = 32 })
      local wa = font:measure('A', { size = 32 })
      local wv = font:measure('V', { size = 32 })
      local w = font:measure('AV', { size = 32 })
      assert.ok(w < wa + wv, ('GPOS AV kerned narrower than A+V: %s < %s+%s'):format(w, wa, wv))
    end)
  else
    pending(gpos_case .. ' (needs New York)')
  end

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

  local menlo = read_first { '/System/Library/Fonts/Menlo.ttc' }
  local menlo_case = 'renders Menlo glyphs whose flag runs use repeats'
  if menlo then
    it(menlo_case, function()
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
  else
    pending(menlo_case .. ' (needs Menlo)')
  end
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
    assert.ok((result --[[@as canvas.Font]]):has(65), 'default font has A')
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
    assert.ok((result --[[@as canvas.Font]]):has(65), 'default font has A')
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

  it('selects faces from a TrueType collection by index', function()
    local function only(cp)
      return { glyphs = { { cp = cp, advance = 10, contours = builder.box(0, 0, 5, 5) } } }
    end
    local ttc = builder.collection { only(65), only(66) }
    local first, second = canvas.font.truetype(ttc), canvas.font.truetype(ttc, { index = 1 })
    assert.ok(first:has(65) and not first:has(66), 'index 0 by default is the first face')
    assert.ok(second:has(66) and not second:has(65), 'index 1 is the second face')
    assert.raises(
      function() canvas.font.truetype(ttc, { index = 2 }) end,
      'face index 2 out of range (collection has 2 faces)'
    )
    assert.raises(
      function() canvas.font.truetype(builder.build(only(65)), { index = 1 }) end,
      'not a collection'
    )
  end)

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

describe('CFF fonts built for the spec', function()
  local builder = require 'spec.support.ttf_builder'

  --- A CFF font whose 'B' is the glyph `cs` draws.
  --- @param cs canvas.spec.Charstring
  --- @param cff? canvas.spec.Cff
  --- @return string
  local function font_of(cs, cff)
    return builder.build { cff = cff or {}, glyphs = { { cp = 66, advance = 30, charstring = cs } } }
  end

  --- @param str string
  --- @param bytes string
  --- @return fun(x: integer, y: integer): integer alpha
  local function draw(bytes, str)
    local img = canvas.image(40, 30)
    img:text(str, 0, 0, color.WHITE, { font = canvas.font.truetype(bytes), size = 10 })
    local get = pixel.reader(img)
    return function(x, y) return select(4, get(x, y)) end
  end

  --- Asserts that `str` in the font `bytes` covers the pixels `shape` does.
  --- The shape lists path commands in font units, y up, at the pen:
  --- `{ 'move', x, y }`, `{ 'line', x, y }`, and `{ 'cubic', x1, y1, x2, y2, x, y }`.
  --- @param bytes string
  --- @param shape (string|number)[][]
  --- @param str? string Defaults to 'B'.
  local function assert_draws(bytes, shape, str)
    local got = draw(bytes, str or 'B')
    local p = canvas.path()
    for _, cmd in ipairs(shape) do
      --- The `i`th number of `cmd`, flipped to y down when it is a y.
      --- @param i integer
      --- @return number
      local function at(i)
        local n = cmd[i] --[[@as number]]
        return i % 2 == 1 and 20 - n or n
      end
      if cmd[1] == 'move' then
        p:close():move_to(at(2), at(3))
      elseif cmd[1] == 'line' then
        p:line_to(at(2), at(3))
      else
        p:cubic_to(at(2), at(3), at(4), at(5), at(6), at(7))
      end
    end
    local img = canvas.image(40, 30)
    img:fill_path(p:close(), color.WHITE)
    local want = pixel.reader(img)
    local ink = 0
    for y = 0, 29 do
      for x = 0, 39 do
        local have, expected = got(x, y), select(4, want(x, y))
        ink = ink + have
        -- Glyphs and paths flatten curves to chords within 1/32 px of the
        -- curve, each on its own, which moves a pixel by at most 8 of 255.
        if math.abs(have - expected) > 8 then
          error(('pixel %d,%d: got %d, want %d'):format(x, y, have, expected), 2)
        end
      end
    end
    assert.ok(ink > 0, 'the glyph inks')
  end

  local BOX = { { 'move', 1, 1 }, { 'line', 6, 1 }, { 'line', 6, 6 }, { 'line', 1, 6 } }

  it('draws glyphs of moves and lines', function()
    local bytes = builder.build {
      cff = {},
      glyphs = { { cp = 66, advance = 30, contours = builder.box(1, 1, 6, 6) } },
    }
    assert_draws(bytes, BOX)
  end)

  --- @type {[1]: string, [2]: canvas.spec.Charstring, [3]: (string|number)[][]}[]
  local CASES = {
    { 'hlineto', { 1, 1, 'rmoveto', 5, 5, -5, 'hlineto', 'endchar' }, BOX },
    {
      'vlineto',
      { 1, 1, 'rmoveto', 5, 5, -5, 'vlineto', 'endchar' },
      { { 'move', 1, 1 }, { 'line', 1, 6 }, { 'line', 6, 6 }, { 'line', 6, 1 } },
    },
    {
      'rrcurveto',
      { 1, 1, 'rmoveto', 8, 0, 'rlineto', 0, 4, -2, 4, -6, 4, 'rrcurveto', 'endchar' },
      { { 'move', 1, 1 }, { 'line', 9, 1 }, { 'cubic', 9, 5, 7, 9, 1, 13 } },
    },
    {
      'hhcurveto',
      { 1, 2, 'rmoveto', 1, 3, 2, 2, 3, -1, -2, 4, -5, 'hhcurveto', 'endchar' },
      { { 'move', 1, 2 }, { 'cubic', 4, 3, 6, 5, 9, 5 }, { 'cubic', 8, 5, 6, 9, 1, 9 } },
    },
    {
      'vvcurveto',
      { 2, 1, 'rmoveto', 1, 3, 2, 2, 3, 'vvcurveto', 'endchar' },
      { { 'move', 2, 1 }, { 'cubic', 3, 4, 5, 6, 5, 9 } },
    },
    {
      'hvcurveto',
      { 1, 1, 'rmoveto', 4, 2, 3, 4, 2, -3, 2, -2, 1, 'hvcurveto', 'endchar' },
      { { 'move', 1, 1 }, { 'cubic', 5, 1, 7, 4, 7, 8 }, { 'cubic', 7, 10, 4, 12, 2, 13 } },
    },
    {
      'vhcurveto',
      { 1, 1, 'rmoveto', 4, 2, 3, 4, 2, -1, 3, 1, 1, 'vhcurveto', 'endchar' },
      { { 'move', 1, 1 }, { 'cubic', 1, 5, 3, 8, 7, 8 }, { 'cubic', 9, 8, 8, 11, 9, 12 } },
    },
    {
      'rcurveline',
      { 1, 1, 'rmoveto', 0, 4, 4, 4, 4, 0, 0, -8, 'rcurveline', 'endchar' },
      { { 'move', 1, 1 }, { 'cubic', 1, 5, 5, 9, 9, 9 }, { 'line', 9, 1 } },
    },
    {
      'rlinecurve',
      { 1, 1, 'rmoveto', 8, 0, 0, 4, -4, 4, -4, 0, 'rlinecurve', 'endchar' },
      { { 'move', 1, 1 }, { 'line', 9, 1 }, { 'cubic', 9, 5, 5, 9, 1, 9 } },
    },
    {
      'flex',
      { 1, 1, 'rmoveto', 2, 4, 2, 2, 2, 0, 2, 0, 2, -2, 2, -4, 50, 'flex', 'endchar' },
      { { 'move', 1, 1 }, { 'cubic', 3, 5, 5, 7, 7, 7 }, { 'cubic', 9, 7, 11, 5, 13, 1 } },
    },
    {
      'hflex',
      { 1, 1, 'rmoveto', 2, 2, 3, 2, 2, 2, 2, 'hflex', 'endchar' },
      { { 'move', 1, 1 }, { 'cubic', 3, 1, 5, 4, 7, 4 }, { 'cubic', 9, 4, 11, 1, 13, 1 } },
    },
    {
      'hflex1',
      { 1, 1, 'rmoveto', 2, 1, 2, 2, 2, 2, 2, -2, 2, 'hflex1', 'endchar' },
      { { 'move', 1, 1 }, { 'cubic', 3, 2, 5, 4, 7, 4 }, { 'cubic', 9, 4, 11, 2, 13, 1 } },
    },
    {
      'flex1',
      { 1, 1, 'rmoveto', 2, 1, 2, 2, 2, 1, 2, -1, 2, -2, 2, 'flex1', 'endchar' },
      { { 'move', 1, 1 }, { 'cubic', 3, 2, 5, 4, 7, 5 }, { 'cubic', 9, 4, 11, 2, 13, 1 } },
    },
    {
      'a width before rmoveto',
      { 7, 1, 1, 'rmoveto', 5, 5, -5, 'hlineto', 'endchar' },
      BOX,
    },
    {
      'a width before hmoveto',
      { 7, 1, 'hmoveto', 5, 5, -5, 'hlineto', 'endchar' },
      { { 'move', 1, 0 }, { 'line', 6, 0 }, { 'line', 6, 5 }, { 'line', 1, 5 } },
    },
    {
      'a width before vmoveto',
      { 7, 1, 'vmoveto', 5, 5, -5, 'vlineto', 'endchar' },
      { { 'move', 0, 1 }, { 'line', 0, 6 }, { 'line', 5, 6 }, { 'line', 5, 1 } },
    },
    {
      'a width before stem hints, and a hint mask after implied stems',
      {
        7,
        0,
        1,
        3,
        1,
        'hstem',
        0,
        1,
        'vstemhm',
        0,
        1,
        'hintmask',
        { raw = '\255' },
        1,
        1,
        'rmoveto',
        5,
        5,
        -5,
        'hlineto',
        'endchar',
      },
      BOX,
    },
    {
      'two mask bytes past eight stems',
      {
        0,
        1,
        2,
        1,
        4,
        1,
        6,
        1,
        8,
        1,
        'hstemhm',
        0,
        1,
        2,
        1,
        4,
        1,
        6,
        1,
        'vstemhm',
        'hintmask',
        { raw = '\255\255' },
        'cntrmask',
        { raw = '\255\255' },
        1,
        1,
        'rmoveto',
        5,
        5,
        -5,
        'hlineto',
        'endchar',
      },
      BOX,
    },
    {
      'fractional operands',
      { 1.5, 1, 'rmoveto', 4.5, 0, 'rlineto', 0, 5, 'rlineto', -4.5, 0, 'rlineto', 'endchar' },
      { { 'move', 1.5, 1 }, { 'line', 6, 1 }, { 'line', 6, 6 }, { 'line', 1.5, 6 } },
    },
    {
      'two-byte operands',
      { 1, 1, 'rmoveto', 200, 0, 'rlineto', -195, 5, 'rlineto', -5, 0, 'rlineto', 'endchar' },
      { { 'move', 1, 1 }, { 'line', 201, 1 }, { 'line', 6, 6 }, { 'line', 1, 6 } },
    },
    {
      'three-byte operands',
      { 1, 1, 'rmoveto', 1200, 0, 'rlineto', -1195, 5, 'rlineto', -5, 0, 'rlineto', 'endchar' },
      { { 'move', 1, 1 }, { 'line', 1201, 1 }, { 'line', 6, 6 }, { 'line', 1, 6 } },
    },
    {
      'two contours',
      { 1, 1, 'rmoveto', 2, 2, -2, 'hlineto', 5, -2, 'rmoveto', 2, 2, -2, 'vlineto', 'endchar' },
      {
        { 'move', 1, 1 },
        { 'line', 3, 1 },
        { 'line', 3, 3 },
        { 'line', 1, 3 },
        { 'move', 6, 1 },
        { 'line', 6, 3 },
        { 'line', 8, 3 },
        { 'line', 8, 1 },
      },
    },
  }

  for _, case in ipairs(CASES) do
    it('draws ' .. case[1], function() assert_draws(font_of(case[2]), case[3]) end)
  end

  it('calls local and global subroutines through their bias', function()
    local hline = { 5, 5, -5, 'hlineto', 'return' }
    local glyph = { 1, 1, 'rmoveto', -107, 'callsubr', 'endchar' }
    assert_draws(font_of(glyph, { subrs = { hline } }), BOX)
    glyph = { 1, 1, 'rmoveto', -107, 'callgsubr', 'endchar' }
    assert_draws(font_of(glyph, { gsubrs = { hline } }), BOX)
  end)

  it('biases subroutine numbers by 1131 from 1240 subroutines on', function()
    local subrs = { { 5, 5, -5, 'hlineto', 'return' } } --- @type canvas.spec.Charstring[]
    for i = 2, 1240 do
      subrs[i] = { 'return' }
    end
    assert_draws(font_of({ 1, 1, 'rmoveto', -1131, 'callsubr', 'endchar' }, { subrs = subrs }), BOX)
  end)

  it('ends the glyph at an endchar inside a subroutine', function()
    local cff = {
      gsubrs = { { -107, 'callsubr', 'return' } },
      subrs = { { 5, 5, -5, 'hlineto', 'endchar' } },
    }
    local glyph =
      { 1, 1, 'rmoveto', -107, 'callgsubr', 20, 20, 'rmoveto', 9, 9, 'hlineto', 'endchar' }
    assert_draws(font_of(glyph, cff), BOX)
  end)

  for _, format in ipairs { 0, 3 } do
    it(
      ("picks each glyph's local subroutines through FDSelect format %d"):format(format),
      function()
        local glyph = { 1, 1, 'rmoveto', -107, 'callsubr', 'endchar' }
        local bytes = builder.build {
          cff = {
            fd_format = format,
            fds = {
              { subrs = { { 5, 0, 'rlineto', 0, 5, 'rlineto', 'return' } } },
              { subrs = { { 0, 5, 'rlineto', 5, 0, 'rlineto', 'return' } } },
            },
          },
          glyphs = {
            { cp = 65, advance = 30, charstring = glyph, fd = 0 },
            { cp = 66, advance = 30, charstring = glyph, fd = 1 },
          },
        }
        assert_draws(bytes, { { 'move', 1, 1 }, { 'line', 6, 1 }, { 'line', 6, 6 } }, 'A')
        assert_draws(bytes, { { 'move', 1, 1 }, { 'line', 1, 6 }, { 'line', 6, 6 } }, 'B')
      end
    )
  end

  it('kerns and measures CFF glyphs from GPOS', function()
    local bytes = builder.build {
      cff = {},
      glyphs = {
        { cp = 65, advance = 10, contours = builder.box(0, 0, 5, 5) },
        { cp = 86, advance = 10, contours = builder.box(0, 0, 5, 5) },
      },
      gpos = {
        features = { { 0 } },
        lookups = { { subtables = { { format = 1, pairs = { [1] = { [2] = -3 } } } } } },
      },
    }
    assert.equal((canvas.font.truetype(bytes):measure('AV', { size = 10 })), 17)
  end)

  it('rejects CFF2 outlines by name', function()
    local cff2 = font_of({ 'endchar' }):gsub('CFF ', 'CFF2', 1)
    assert.raises(
      function() return canvas.font.truetype(cff2) end,
      'CFF2 outlines are not supported'
    )
  end)

  it('rejects accented glyphs built with seac by name', function()
    local bytes = font_of { 0, 0, 65, 66, 'endchar' }
    assert.raises(function() draw(bytes, 'B') end, 'seac')
  end)

  it('rejects an operator it does not interpret by name', function()
    local bytes = font_of { 1, 1, { raw = '\12\23' }, 'endchar' }
    assert.raises(function() draw(bytes, 'B') end, 'operator 12 23')
  end)

  it('rejects subroutines nested too deeply', function()
    local bytes = font_of(
      { -107, 'callsubr', 'endchar' },
      { subrs = { { -107, 'callsubr', 'return' } } }
    )
    assert.raises(function() draw(bytes, 'B') end, 'nested too deeply')
  end)
end)

describe('CFF system fonts', function()
  local stix = read_first {
    '/System/Library/Fonts/Supplemental/STIXTwoMath.otf',
    '/usr/share/fonts/opentype/stix/STIXTwoMath-Regular.otf',
    '/usr/share/fonts/OTF/STIXTwoMath-Regular.otf',
  }
  if not stix then
    pending 'needs STIX Two Math'
    return
  end

  it('draws text and math symbols from STIX Two Math', function()
    local font = canvas.font.truetype(stix, { size = 32 })
    for _, ch in ipairs { 'x', '\226\136\145', '\226\136\171' } do
      local img = canvas.image(64, 64)
      img:text(ch, 0, 0, color.WHITE, { font = font, size = 32 })
      local ink, get = 0, pixel.reader(img)
      for y = 0, img.h - 1 do
        for x = 0, img.w - 1 do
          if select(4, get(x, y)) > 0 then ink = ink + 1 end
        end
      end
      assert.ok(ink > 60, ('%s inks %d pixels'):format(ch, ink))
    end
  end)
end)
