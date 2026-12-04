-- IntelliJ-style usage counts: a dim "3 usages" line above every function, method and
-- constructor, for any language server that answers documentSymbol + references (jdtls, pyright,
-- ts_ls, lua_ls, gopls, clangd, ...). Neovim's built-in code lens only shows this where the
-- server itself sends reference lenses, and each one words it differently.
--
-- How: documentSymbol lists the functions in the buffer; for those near the visible part of a
-- window, a textDocument/references request (declaration excluded) gives the count, drawn as a
-- virtual line above the signature (above its annotations/decorators). Counts for symbols you
-- scroll to are fetched then; everything is fetched again after edits, saves and buffer
-- switches (usages in other files change too). Old counts stay on screen until new ones arrive.
--
-- Opening the usages (the "click"): `gru` anywhere on a signature line, or inside a function
-- body, lists that function's usages in Telescope (jumps straight there when there's one);
-- clicking the "N usages" line with the mouse does the same. `<leader>tu` toggles the lens.
-- Wired up in init.lua.
local M = {}

M.enabled = true

-- lsp.SymbolKind: Method, Constructor, Function.
M.KINDS = { [6] = true, [9] = true, [12] = true }
-- Lines above/below each window's visible range whose counts are fetched ahead of scrolling.
M.MARGIN = 20
-- Reference requests in flight per buffer (each is a workspace-wide search on the server).
M.MAX_INFLIGHT = 8
-- Debounce delays.
M.EDIT_MS = 500
M.SCROLL_MS = 150

M.ns = vim.api.nvim_create_namespace 'custom.usage_lens'
local ns = M.ns

--- @class custom.UsageSym
--- @field name string
--- @field line integer 0-based line of the symbol's name
--- @field character integer position of the name, in the client's offset encoding
--- @field anchor integer 0-based line the lens sits above (signature, or its first annotation)
--- @field range_start integer
--- @field range_end integer
--- @field count? integer last known count (may be from an earlier fetch)
--- @field fresh? boolean counted in the current generation
--- @field pending? boolean a references request is in flight
--- @field mark? integer extmark id

--- @class custom.UsageState
--- @field client_id integer
--- @field gen integer bumped on every symbol fetch; older replies are dropped
--- @field tick integer changedtick the symbols belong to
--- @field symbols custom.UsageSym[]
--- @field inflight integer
--- @field requests table<integer, true> in-flight request ids (to cancel)
--- @field timer? uv.uv_timer_t
--- @field full boolean the pending timer run refetches symbols (not just counts)

--- @type table<integer, custom.UsageState>
local state = {}

local function exempt(client)
  -- otter.nvim's in-process clients forward to hidden buffers of a notebook.
  return client.name:match '^otter%-ls' ~= nil
end

--- First client on `buf` that can both list symbols and find references.
local function pick_client(buf)
  for _, client in ipairs(vim.lsp.get_clients { bufnr = buf }) do
    if not exempt(client) and client:supports_method('textDocument/documentSymbol', buf) and client:supports_method('textDocument/references', buf) then
      return client
    end
  end
end

local function label(n)
  if n == 0 then
    return 'no usages'
  end
  return n == 1 and '1 usage' or (n .. ' usages')
end

--- Current 0-based row of a symbol's lens mark, or its anchor when it has no mark yet.
local function mark_row(buf, sym)
  if sym.mark then
    local pos = vim.api.nvim_buf_get_extmark_by_id(buf, ns, sym.mark, {})
    if pos[1] then
      return pos[1]
    end
  end
  return sym.anchor
end

--- Display width of a line's leading whitespace (vim.fn.indent() only reads the current buffer).
local function indent_of(buf, row)
  local lead = (vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ''):match '^%s*'
  local ts, width = vim.bo[buf].tabstop, 0
  for c in lead:gmatch '.' do
    width = c == '\t' and (math.floor(width / ts) + 1) * ts or width + 1
  end
  return width
end

-- Space between the code and an end-of-line count (line 1 only, see draw()).
local EOL_PAD = '  '

local function draw(buf, sym)
  if not M.enabled or sym.count == nil or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local row = math.min(mark_row(buf, sym), vim.api.nvim_buf_line_count(buf) - 1)
  local opts = { id = sym.mark }
  if row == 0 then
    -- Neovim hides virtual lines above line 1 until you scroll up past it (<C-y>), so the first
    -- line gets its count at the end of the line instead.
    opts.virt_text = { { EOL_PAD .. label(sym.count), 'UsageLens' } }
    opts.virt_text_pos = 'eol'
  else
    opts.virt_lines = { { { string.rep(' ', indent_of(buf, row)), '' }, { label(sym.count), 'UsageLens' } } }
    opts.virt_lines_above = true
  end
  local ok, id = pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, 0, opts)
  if ok then
    sym.mark = id
  end
end

local function cancel_all(st)
  local client = vim.lsp.get_client_by_id(st.client_id)
  for id in pairs(st.requests) do
    if client then
      pcall(client.cancel_request, client, id)
    end
  end
  st.requests = {}
  st.inflight = 0
end

--- Lines (0-based, inclusive) near the visible part of any window showing `buf`.
local function visible_ranges(buf)
  local ranges = {}
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local top = vim.fn.line('w0', win) - 1
    local bot = vim.fn.line('w$', win) - 1
    table.insert(ranges, { top - M.MARGIN, bot + M.MARGIN })
  end
  return ranges
end

local function is_visible(ranges, sym)
  for _, r in ipairs(ranges) do
    if sym.anchor <= r[2] and sym.line >= r[1] then
      return true
    end
  end
  return false
end

--- Canonical path of a file URI (URIs of one file can differ in encoding or via symlinks, e.g.
--- macOS's /var -> /private/var), for comparing locations.
local function uri_path(uri)
  local ok, fname = pcall(vim.uri_to_fname, uri)
  if not ok then
    return uri
  end
  return vim.uv.fs_realpath(fname) or vim.fs.normalize(fname)
end

--- Number of reference locations, minus the declaration itself if the server included it anyway.
local function count_refs(result, buf, sym)
  local n, own = 0, nil
  for _, loc in ipairs(result or {}) do
    local luri = loc.uri or loc.targetUri
    local range = loc.range or loc.targetSelectionRange or loc.targetRange
    local is_decl = false
    if luri and range and range.start.line == sym.line and range.start.character == sym.character then
      own = own or uri_path(vim.uri_from_bufnr(buf))
      is_decl = uri_path(luri) == own
    end
    if not is_decl then
      n = n + 1
    end
  end
  return n
end

local pump

local function request_count(buf, st, client, sym)
  local gen, uri = st.gen, vim.uri_from_bufnr(buf)
  sym.pending = true
  st.inflight = st.inflight + 1
  local params = {
    textDocument = { uri = uri },
    position = { line = sym.line, character = sym.character },
    context = { includeDeclaration = false },
  }
  local req_id
  local ok, id = client:request('textDocument/references', params, function(err, result)
    if state[buf] ~= st or st.gen ~= gen then
      return
    end
    if req_id then
      st.requests[req_id] = nil
    end
    st.inflight = math.max(st.inflight - 1, 0)
    sym.pending = false
    if not err and vim.api.nvim_buf_is_valid(buf) and vim.b[buf].changedtick == st.tick then
      sym.count = count_refs(result, buf, sym)
      sym.fresh = true
      draw(buf, sym)
    end
    pump(buf, st)
  end, buf)
  if ok and id then
    req_id = id
    st.requests[id] = true
  else
    st.inflight = math.max(st.inflight - 1, 0)
    sym.pending = false
  end
end

--- Send reference requests for visible symbols that have no up-to-date count, up to MAX_INFLIGHT.
pump = function(buf, st)
  if not M.enabled or vim.b[buf].changedtick ~= st.tick then
    return
  end
  local client = vim.lsp.get_client_by_id(st.client_id)
  if not client then
    return
  end
  local ranges = visible_ranges(buf)
  for _, sym in ipairs(st.symbols) do
    if st.inflight >= M.MAX_INFLIGHT then
      return
    end
    if not sym.fresh and not sym.pending and is_visible(ranges, sym) then
      request_count(buf, st, client, sym)
    end
  end
end

--- The bare identifier of a symbol name as servers report it: `foo(int, String)` (jdtls),
--- `M.check` / `M:foo` (lua_ls), `Class::method` (clangd), `(*T).Method` (gopls) -> the last
--- identifier. nil for names like `<function>` or `operator==`.
local function identifier(name)
  name = name:gsub('%s*<[^>]*>$', ''):gsub('%b()$', '')
  return name:match '([%w_$]+)$'
end

--- Flatten DocumentSymbol[] (nested) or SymbolInformation[] (flat) into functions only.
--- Anonymous functions are skipped: some servers (lua_ls) list a callback argument under the
--- name of the call it is passed to, at the `function` keyword, and references from there would
--- count the wrong thing. A symbol is kept only if its identifier is written at its position.
local function collect(buf, result, out, encoding)
  for _, s in ipairs(result or {}) do
    local ident = M.KINDS[s.kind] and identifier(s.name)
    if ident then
      local range = s.range or (s.location and s.location.range)
      local sel = s.selectionRange
      local line, character
      if sel then
        local text = vim.api.nvim_buf_get_lines(buf, sel.start.line, sel.start.line + 1, false)[1] or ''
        local ok, col = pcall(vim.str_byteindex, text, encoding, sel.start.character, false)
        if ok and text:sub(col + 1, col + #ident) == ident then
          line, character = sel.start.line, sel.start.character
        end
      elseif range then
        -- SymbolInformation has no name position: find the name in the declaration's lines.
        -- (Byte column; the same as UTF-16 for ASCII names, which covers practically all.)
        for l = range.start.line, math.min(range['end'].line, range.start.line + 5) do
          local text = vim.api.nvim_buf_get_lines(buf, l, l + 1, false)[1] or ''
          local col = text:find(ident, 1, true)
          if col then
            line, character = l, col - 1
            break
          end
        end
      end
      if line and range then
        -- Lens above the annotations/decorators directly on top of the signature, not between.
        local anchor = line
        while anchor > 0 and anchor > range.start.line - 20 do
          local above = vim.api.nvim_buf_get_lines(buf, anchor - 1, anchor, false)[1] or ''
          if not above:match '^%s*@' then
            break
          end
          anchor = anchor - 1
        end
        table.insert(out, {
          name = s.name,
          line = line,
          character = character,
          anchor = anchor,
          range_start = math.min(range.start.line, anchor),
          range_end = range['end'].line,
        })
      end
    end
    if s.children then
      collect(buf, s.children, out, encoding)
    end
  end
  return out
end

--- Replace the symbol list, keeping old counts and marks for symbols still in the same place
--- (the extmark moved with the text) so the lens doesn't flicker while counts are refetched.
local function apply_symbols(buf, st, syms)
  local old = {}
  for _, sym in ipairs(st.symbols) do
    if sym.mark then
      old[sym.name .. '\0' .. mark_row(buf, sym)] = sym
    end
  end
  local used, seen_anchor, list = {}, {}, {}
  table.sort(syms, function(a, b)
    return a.anchor < b.anchor or (a.anchor == b.anchor and a.range_end > b.range_end)
  end)
  for _, sym in ipairs(syms) do
    -- One lens per line: several functions starting on one line keep the outermost.
    if not seen_anchor[sym.anchor] then
      seen_anchor[sym.anchor] = true
      local prev = old[sym.name .. '\0' .. sym.anchor]
      if prev then
        sym.count, sym.mark = prev.count, prev.mark
        used[prev.mark] = true
      end
      table.insert(list, sym)
    end
  end
  for _, sym in ipairs(st.symbols) do
    if sym.mark and not used[sym.mark] then
      pcall(vim.api.nvim_buf_del_extmark, buf, ns, sym.mark)
    end
  end
  st.symbols = list
end

local function fetch_symbols(buf, st)
  local client = vim.lsp.get_client_by_id(st.client_id)
  if not client then
    return
  end
  cancel_all(st)
  st.gen = st.gen + 1
  local gen, tick = st.gen, vim.b[buf].changedtick
  client:request('textDocument/documentSymbol', { textDocument = { uri = vim.uri_from_bufnr(buf) } }, function(err, result)
    if state[buf] ~= st or st.gen ~= gen or err or not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    if vim.b[buf].changedtick ~= tick then
      return M.schedule(buf, true) -- edited meanwhile; the positions are stale
    end
    st.tick = tick
    apply_symbols(buf, st, collect(buf, result, {}, client.offset_encoding))
    pump(buf, st)
  end, buf)
end

--- Run a refresh after `delay`: `full` refetches symbols and all counts, otherwise only counts
--- for symbols that came into view.
function M.schedule(buf, full, delay)
  local st = state[buf]
  if not st or not M.enabled then
    return
  end
  st.full = st.full or full
  st.timer = st.timer or vim.uv.new_timer()
  st.timer:stop()
  st.timer:start(
    delay or (full and M.EDIT_MS or M.SCROLL_MS),
    0,
    vim.schedule_wrap(function()
      if state[buf] ~= st or not vim.api.nvim_buf_is_valid(buf) then
        return
      end
      local was_full = st.full
      st.full = false
      if was_full or vim.b[buf].changedtick ~= st.tick then
        fetch_symbols(buf, st)
      else
        pump(buf, st)
      end
    end)
  )
end

local function detach(buf)
  local st = state[buf]
  if not st then
    return
  end
  cancel_all(st)
  if st.timer then
    st.timer:stop()
    st.timer:close()
  end
  state[buf] = nil
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  end
end

--- The function whose signature (annotations through name line) contains 0-based `row`, else
--- the innermost function whose body contains it.
local function symbol_at(buf, st, row)
  local best
  for _, sym in ipairs(st.symbols) do
    local shift = mark_row(buf, sym) - sym.anchor -- lines added/removed above since the fetch
    local anchor, line = sym.anchor + shift, sym.line + shift
    if row >= anchor and row <= line then
      return sym, line
    end
    if row >= sym.range_start + shift and row <= sym.range_end + shift then
      if not best or sym.range_start >= best[1].range_start then
        best = { sym, line }
      end
    end
  end
  if best then
    return best[1], best[2]
  end
end

--- List the usages of the function at line `lnum` (1-based) of `buf` shown in `win`.
function M.open(buf, lnum, win)
  buf = buf or vim.api.nvim_get_current_buf()
  win = win or vim.api.nvim_get_current_win()
  lnum = lnum or vim.api.nvim_win_get_cursor(win)[1]
  local st = state[buf]
  local sym, line
  if st then
    sym, line = symbol_at(buf, st, lnum - 1)
  end
  local builtin = require 'telescope.builtin'
  local opts = { include_declaration = false, include_current_line = true }
  if not sym then
    return builtin.lsp_references(opts) -- not in a function: references of the word under the cursor
  end
  local client = vim.lsp.get_client_by_id(st.client_id)
  local text = vim.api.nvim_buf_get_lines(buf, line, line + 1, false)[1] or ''
  local ok, col = pcall(vim.str_byteindex, text, client and client.offset_encoding or 'utf-16', sym.character, false)
  if not ok then
    col = sym.character
  end
  -- Telescope builds the request from the cursor position synchronously, so the cursor only
  -- visits the name for the duration of the call.
  local saved = vim.api.nvim_win_get_cursor(win)
  vim.api.nvim_win_set_cursor(win, { line + 1, math.min(col, #text) })
  local call_ok, err = pcall(builtin.lsp_references, opts)
  if vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_set_cursor, win, saved)
  end
  if not call_ok then
    error(err)
  end
end

--- Whether line `l` (1-based) of `buf` has a lens.
local function has_lens(buf, l)
  return l >= 1 and l <= vim.api.nvim_buf_line_count(buf) and #vim.api.nvim_buf_get_extmarks(buf, ns, { l - 1, 0 }, { l - 1, 0 }, {}) > 0
end

--- Line whose lens the mouse position `m` (getmousepos()) is on, or nil.
local function lens_under_mouse(buf, m)
  -- A virtual line above line L may be reported as L or as the line before it, so check both.
  for _, l in ipairs { m.line, m.line + 1 } do
    if has_lens(buf, l) then
      local row = vim.fn.screenpos(m.winid, l, 1).row
      if l > 1 and row > 0 and m.screenrow == row - 1 then
        return l
      end
      if l == 1 and m.line == 1 and m.screenrow == row then
        -- Line 1: the count is end-of-line text; only a click on the text itself counts.
        local textoff = vim.fn.getwininfo(m.winid)[1].textoff
        local width = vim.fn.strdisplaywidth(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or '')
        if m.wincol > textoff + width + #EOL_PAD then
          return l
        end
      end
    end
  end
end

--- `<LeftMouse>` expr map: a click on an "N usages" line opens those usages; any other click is
--- the normal click.
local function on_click()
  local m = vim.fn.getmousepos()
  if not M.enabled or m.winid == 0 or m.line == 0 then
    return '<LeftMouse>'
  end
  local buf = vim.api.nvim_win_get_buf(m.winid)
  local l = state[buf] and lens_under_mouse(buf, m)
  if not l then
    return '<LeftMouse>'
  end
  vim.schedule(function()
    if vim.api.nvim_win_is_valid(m.winid) then
      vim.api.nvim_set_current_win(m.winid)
      M.open(buf, l, m.winid)
    end
  end)
  return ''
end

local function attach(buf)
  if state[buf] or not M.enabled or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if require('custom.bigfile').is_big(buf) then
    return
  end
  local client = pick_client(buf)
  if not client then
    return
  end
  state[buf] = { client_id = client.id, gen = 0, tick = -1, symbols = {}, inflight = 0, requests = {}, full = false }

  if not vim.b[buf].usage_lens_maps then
    vim.b[buf].usage_lens_maps = true
    vim.keymap.set('n', 'gru', function()
      M.open()
    end, { buffer = buf, desc = 'LSP: [G]oto [U]sages of this function (usage lens)' })
    vim.keymap.set('n', '<LeftMouse>', on_click, { buffer = buf, expr = true, desc = 'Click an "N usages" line to list the usages' })
  end
  M.schedule(buf, true, 100)
end

--- Turn the lens on or off in every buffer.
function M.toggle()
  M.enabled = not M.enabled
  if M.enabled then
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(buf) then
        attach(buf)
      end
    end
  else
    for buf in pairs(state) do
      detach(buf)
    end
  end
  vim.notify('Usage lens ' .. (M.enabled and 'on' or 'off'), vim.log.levels.INFO)
end

--- Symbols and counts of a buffer, for tests and :lua inspection.
function M.get(buf)
  local st = state[buf or vim.api.nvim_get_current_buf()]
  return st and st.symbols
end

function M.setup()
  vim.api.nvim_set_hl(0, 'UsageLens', { link = 'LspCodeLens', default = true })
  local group = vim.api.nvim_create_augroup('custom-usage-lens', { clear = true })

  vim.api.nvim_create_autocmd('LspAttach', {
    group = group,
    callback = function(ev)
      attach(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd('LspDetach', {
    group = group,
    callback = function(ev)
      local st = state[ev.buf]
      if st and st.client_id == ev.data.client_id then
        detach(ev.buf)
        -- Another attached client may still qualify (after the detach has finished).
        vim.schedule(function()
          attach(ev.buf)
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ 'BufWipeout', 'BufDelete' }, {
    group = group,
    callback = function(ev)
      detach(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd('BufEnter', {
    group = group,
    callback = function(ev)
      M.schedule(ev.buf, true, 100)
    end,
  })
  vim.api.nvim_create_autocmd({ 'BufWritePost', 'InsertLeave', 'TextChanged' }, {
    group = group,
    callback = function(ev)
      M.schedule(ev.buf, true)
    end,
  })
  vim.api.nvim_create_autocmd({ 'WinScrolled', 'WinResized' }, {
    group = group,
    callback = function()
      local wins = vim.v.event.windows or {}
      if vim.tbl_isempty(wins) then
        for key in pairs(vim.v.event) do
          if key ~= 'all' then
            table.insert(wins, tonumber(key))
          end
        end
      end
      for _, win in ipairs(wins) do
        if win and vim.api.nvim_win_is_valid(win) then
          M.schedule(vim.api.nvim_win_get_buf(win), false)
        end
      end
    end,
  })
end

return M
