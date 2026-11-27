-- Stop language servers nothing uses any more. A client keeps its memory (100–500 MB for pyright,
-- lua_ls, tsserver, jdtls) until Neovim exits, even after its last buffer is closed. This stops
-- clients that have had no attached buffers for TIMEOUT_MS. Opening a matching file again
-- restarts them as usual (vim.lsp.enable / java.lua's FileType autocmd).
--
-- The check timer only runs while some client has lost a buffer (LspDetach), so an editing
-- session with every server in use costs nothing. `:LspIdle` lists clients and their idle time.
-- Wired up in init.lua.
local M = {}

M.TIMEOUT_MS = 5 * 60 * 1000
M.CHECK_MS = 60 * 1000

-- otter.nvim's in-process clients belong to a notebook buffer and go away with it.
local function exempt(client)
  return client.name:match '^otter%-ls' ~= nil
end

--- @type table<integer, integer> client id -> vim.uv.now() when it was first seen without buffers
local idle_since = {}
local timer

local function is_idle(client)
  return next(client.attached_buffers) == nil and not exempt(client)
end

--- One pass: stop clients idle for TIMEOUT_MS. Returns whether any client is still idle.
function M.check()
  local now = vim.uv.now()
  local pending = false
  local live = {}
  for _, client in ipairs(vim.lsp.get_clients()) do
    live[client.id] = true
    if is_idle(client) then
      idle_since[client.id] = idle_since[client.id] or now
      if now - idle_since[client.id] >= M.TIMEOUT_MS then
        client:stop()
        idle_since[client.id] = nil
      else
        pending = true
      end
    else
      idle_since[client.id] = nil
    end
  end
  for id in pairs(idle_since) do
    if not live[id] then
      idle_since[id] = nil
    end
  end
  return pending
end

local function tick()
  if not M.check() and timer then
    timer:stop()
  end
end

local function start()
  timer = timer or assert(vim.uv.new_timer())
  if not timer:is_active() then
    timer:start(M.CHECK_MS, M.CHECK_MS, vim.schedule_wrap(tick))
  end
end

function M.setup()
  local group = vim.api.nvim_create_augroup('custom-lsp-idle', { clear = true })
  vim.api.nvim_create_autocmd('LspDetach', { group = group, callback = start })
  vim.api.nvim_create_user_command('LspIdle', function()
    local now, out = vim.uv.now(), {}
    for _, client in ipairs(vim.lsp.get_clients()) do
      local since = idle_since[client.id]
      local state = not is_idle(client) and ('%d buffer(s)'):format(vim.tbl_count(client.attached_buffers))
        or since and ('idle %ds, stops at %ds'):format((now - since) / 1000, M.TIMEOUT_MS / 1000)
        or 'idle'
      table.insert(out, ('%s (id %d): %s'):format(client.name, client.id, state))
    end
    vim.notify(#out > 0 and table.concat(out, '\n') or 'No LSP clients', vim.log.levels.INFO)
  end, { desc = 'List LSP clients and how long each has been without buffers' })
end

return M
