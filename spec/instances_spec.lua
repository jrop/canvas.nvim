--- Two plugins that vendor different commits of canvas run every canvas
--- module twice in one Lua state, because nvim-bundle shares a module only
--- between copies of the same commit. LuaJIT's C declarations are shared by
--- the whole state, so both copies must survive declaring the same names
--- again.

local Test = require 'canvas.vendor.test'
local describe, it = Test.describe, Test.it
local assert = Test.assert

--- Runs `fn` with a second copy of canvas, loaded fresh beside the first.
--- @param fn fun(second: table)
local function with_second_copy(fn)
  local first = {}
  for name, value in pairs(package.loaded) do
    if name == 'canvas' or name:match '^canvas%.' then first[name] = value end
  end
  for name in pairs(first) do
    if not name:match '^canvas%.vendor%.' then package.loaded[name] = nil end
  end
  local ok, err = pcall(function() fn(require 'canvas') end)
  for name in pairs(package.loaded) do
    if name == 'canvas' or name:match '^canvas%.' then package.loaded[name] = nil end
  end
  for name, value in pairs(first) do
    package.loaded[name] = value
  end
  if not ok then error(err, 0) end
end

describe('two copies of canvas in one Lua state', function()
  it('loads a second copy whose PNG round trip uses the system zlib', function()
    local canvas = require 'canvas'
    local zlib = require 'canvas.zlib'
    with_second_copy(function(second)
      local png = second.png.encode(second.image(3, 2, '#ff0000'))
      assert.equal(require('canvas.zlib').implementation, zlib.implementation)
      assert.equal(canvas.png.decode(png).w, 3)
    end)
  end)
end)
