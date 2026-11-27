-- Big-file guard: treesitter highlighting, regex syntax and indent guides are what make a large
-- or minified file (multi-MB JSON, logs, bundled JS) slow and memory-hungry. A buffer counts as
-- big when its file is over MAX_BYTES or one of its first lines is over MAX_LINE chars; such
-- buffers open as plain text. Checked from init.lua's treesitter FileType autocmd and the ibl
-- hook in lua/kickstart/plugins/indent_line.lua. The result is cached in `b:bigfile`.
local M = {}

M.MAX_BYTES = 1024 * 1024
M.MAX_LINE = 5000
local SCAN_LINES = 50

--- Whether `buf` is a big file (see the header). Cached per buffer.
function M.is_big(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  local cached = vim.b[buf].bigfile
  if cached ~= nil then
    return cached
  end
  local big = false
  local name = vim.api.nvim_buf_get_name(buf)
  local stat = name ~= '' and vim.uv.fs_stat(name)
  if stat and stat.size > M.MAX_BYTES then
    big = true
  else
    for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, SCAN_LINES, false)) do
      if #line > M.MAX_LINE then
        big = true
        break
      end
    end
  end
  vim.b[buf].bigfile = big
  return big
end

return M
