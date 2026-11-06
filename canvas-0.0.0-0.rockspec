rockspec_format = '3.0'
package = 'canvas'
version = '0.0.0-0'

source = {
  url = 'https://github.com/jrop/canvas.nvim',
}

-- Canvas uses LuaJIT's `bit` library. Install it with LuaJIT, which is also the
-- Lua that Neovim embeds.
dependencies = {
  'lua = 5.1',
}

test_dependencies = {
  'busted == 2.2.0-1',
  'luacov == 0.16.0-1',
}
