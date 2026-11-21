--- The wgpu-native fetcher's offline parts: the pinned asset table, and where
--- a library is kept. Nothing here touches the network.

local Test = require 'canvas.vendor.test'
local wgpu = require 'canvas.wgpu'
local describe, it = Test.describe, Test.it
local assert = Test.assert

describe('wgpu', function()
  it('pins a well-formed asset for each supported platform', function()
    for key, asset in pairs(wgpu.ASSETS) do
      assert.ok(asset.name:match '^wgpu%-[%w_]+%-[%w_%-]+%-release$', key)
      assert.ok(asset.member:match '^lib/[%w_]+%.%a+$', key)
      assert.ok(asset.sha256:match('^' .. ('%x'):rep(64) .. '$'), key)
    end
  end)

  it('keeps each version and asset in a directory of its own', function()
    local asset = wgpu.asset()
    if not asset then return end
    local path = assert.ok(wgpu.path { dir = '/tmp/wgpu-spec' })
    assert.equal(
      path,
      ('/tmp/wgpu-spec/%s/%s/%s'):format(wgpu.VERSION, asset.name, vim.fs.basename(asset.member))
    )
  end)

  it('rejects an option it does not know', function()
    assert.raises(function() wgpu.path { directory = '/tmp' } end, 'wgpu.path')
  end)
end)
