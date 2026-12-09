-- Suppress only Neovim's warning for a missing language-server executable.
--
-- nvim-lspconfig defines some servers (for example biome, eslint and oxlint)
-- with a function `cmd` that calls `vim.lsp.rpc.start`. Neovim cannot
-- pre-validate an executable behind a function, so a missing tool reaches
-- `vim.notify` with this exact transport warning. Every other notification,
-- including other spawn failures, must pass through unchanged.
local M = {}

local warning_body =
  'Spawning language server with cmd: `.*` failed%. The language server is either not installed, missing from PATH, or not executable%.$'

-- Lua prefixes `error()` messages with the chunk source location. Neovim's
-- transport file normally appears as an absolute path, or as a truncated
-- `...`-prefixed path when Lua shortens the chunk id.
local source_prefixes = {
  '^/.-/runtime/lua/vim/lsp/_transport%.lua:%d+: ',
  '^%.%.%..-/runtime/lua/vim/lsp/_transport%.lua:%d+: ',
  '^runtime/lua/vim/lsp/_transport%.lua:%d+: ',
}

local function is_missing_executable_warning(message)
  if type(message) ~= 'string' then
    return false
  end

  if message:match('^' .. warning_body) then
    return true
  end

  for _, prefix in ipairs(source_prefixes) do
    if message:match(prefix .. warning_body) then
      return true
    end
  end

  return false
end

local installed = false

function M.setup()
  if installed then
    return
  end
  installed = true

  local notify = vim.notify
  vim.notify = function(message, level, ...)
    if level == vim.log.levels.WARN and is_missing_executable_warning(message) then
      return
    end
    return notify(message, level, ...)
  end
end

return M
