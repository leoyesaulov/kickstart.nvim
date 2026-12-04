-- Startup smoke test: start the config headless, open one file per lazy-loaded filetype, then
-- force-load every remaining plugin, and fail on any error raised along the way.
--
-- Run via `make smoke`. Loaded with `--cmd` so the vim.notify hook is in place before init.lua.
local h = dofile((vim.env.KICKSTART_REPO or vim.fn.getcwd()) .. '/tests/helpers.lua')
h.disable_mason_installs()

-- Messages that are expected in a headless sandbox without the external tools install.sh
-- provides. Keep each one specific and explained; never add a catch-all pattern.
-- (Mason's background installs are switched off up front instead; see helpers.lua.)
local allowed = {}

local function is_allowed(msg)
  for _, pat in ipairs(allowed) do
    if msg:find(pat) then
      return true
    end
  end
  return false
end

local notified = {}
local orig_notify = vim.notify
vim.notify = function(msg, level, opts)
  if level and level >= vim.log.levels.ERROR then
    table.insert(notified, tostring(msg))
  end
  return orig_notify(msg, level, opts)
end

local function check_messages(stage)
  for _, msg in ipairs(notified) do
    if not is_allowed(msg) then
      h.fail(('[%s] vim.notify ERROR: %s'):format(stage, msg))
    end
  end
  notified = {}

  local messages = vim.api.nvim_exec2('messages', { output = true }).output
  for line in vim.gsplit(messages, '\n', { plain = true }) do
    if (line:find '^E%d+:' or line:find 'Error detected while processing' or line:find '^Error') and not is_allowed(line) then
      h.fail(('[%s] message: %s'):format(stage, line))
    end
  end
  vim.cmd 'messages clear'
end

local function run()
  local lazy_config = require 'lazy.core.config'

  for name, plugin in pairs(lazy_config.plugins) do
    if not plugin._.installed then
      h.fail(('plugin %s is not installed (run `make deps`)'):format(name))
    end
  end
  check_messages 'startup'

  h.trigger_very_lazy()
  vim.wait(200)
  check_messages 'VeryLazy'

  h.open_fixtures()
  check_messages 'filetypes'

  -- Plugins that the fixtures above must have loaded via their `ft` trigger.
  for _, name in ipairs { 'nvim-jdtls', 'vimtex', 'venv-selector.nvim', 'nvim-dap-python', 'neotest' } do
    local plugin = lazy_config.plugins[name]
    if not plugin then
      h.fail(('plugin %s is missing from the lazy spec'):format(name))
    elseif not plugin._.loaded then
      h.fail(('plugin %s was not loaded by its filetype trigger'):format(name))
    end
  end

  for _, cmd in ipairs { 'JdtTrustGradleWrapper', 'VenvSelect', 'LazyGit', 'Trouble', 'ConformInfo' } do
    if vim.fn.exists(':' .. cmd) ~= 2 then
      h.fail(('user command :%s is not defined'):format(cmd))
    end
  end

  -- java.lua's config (run by the Sample.java fixture) swaps in the checkbox field picker and
  -- registers the getter/setter and override prompt commands.
  if type(vim.lsp.commands['java.action.generateAccessorsPrompt']) ~= 'function' then
    h.fail 'java.action.generateAccessorsPrompt is not registered in vim.lsp.commands'
  end
  if vim.lsp.commands['java.action.overrideMethodsPrompt'] ~= require('custom.jdtls_picker').override_methods then
    h.fail "java.action.overrideMethodsPrompt is still nvim-jdtls's handler, not custom.jdtls_picker's"
  end
  if require('jdtls.ui').pick_many ~= require('custom.jdtls_picker').pick_many then
    h.fail 'jdtls.ui.pick_many was not replaced by custom.jdtls_picker'
  end

  -- Package inference for Java files under src/ (custom.java_package).
  local java_package = require 'custom.java_package'
  for path, want in pairs {
    ['/r/src/de/tum/cit/aet/pse/Class.java'] = 'de.tum.cit.aet.pse',
    ['/r/src/main/java/com/x/Foo.java'] = 'com.x',
    ['/r/src/test/java/com/x/FooTest.java'] = 'com.x',
    ['/home/src/proj/src/de/x/Foo.java'] = 'de.x',
    ['/r/src/Foo.java'] = false,
    ['/r/src/main/java/Foo.java'] = false,
    ['/r/lib/Foo.java'] = false,
    ['/r/src/my-mod/Foo.java'] = false,
  } do
    local got = java_package.infer(path)
    if (got or false) ~= want then
      h.fail(('java_package.infer(%q) = %s, want %s'):format(path, tostring(got), tostring(want)))
    end
  end
  local tmp = vim.fn.tempname()
  for _, case in ipairs {
    { tmp .. '/src/de/x/A.java', { 'System.out.println(1);' }, { 'package de.x;', '', 'System.out.println(1);' } },
    { tmp .. '/src/de/x/B.java', { '' }, { 'package de.x;', '' } },
    { tmp .. '/src/de/x/C.java', { '', 'class C {}' }, { 'package de.x;', '', 'class C {}' } },
    { tmp .. '/src/de/x/D.java', { 'package a.b;', '', 'class D {}' }, { 'package a.b;', '', 'class D {}' } },
    { tmp .. '/lib/E.java', { 'class E {}' }, { 'class E {}' } },
  } do
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, case[1])
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, case[2])
    java_package.ensure(buf)
    local got = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    if not vim.deep_equal(got, case[3]) then
      h.fail(('java_package.ensure on %s gave %s, want %s'):format(vim.fs.basename(case[1]), vim.inspect(got), vim.inspect(case[3])))
    end
    vim.api.nvim_buf_delete(buf, { force = true })
  end

  -- Per-project completion usage ranking (custom.completion_usage).
  local usage = require 'custom.completion_usage'
  for count, want in pairs { [0] = 0, [1] = 3, [3] = 6, [7] = 9, [100] = 12 } do
    if usage.bonus(count) ~= want then
      h.fail(('completion_usage.bonus(%d) = %d, want %d'):format(count, usage.bonus(count), want))
    end
  end
  local real_state_dir = usage.state_dir
  usage.state_dir = tmp .. '/usage-state'
  local function usage_buf(path, ft)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, path)
    -- completion_usage only reads 'filetype'. Skip the FileType autocmd: it would schedule an
    -- LSP start (lua_ls resolves root_dir asynchronously) that runs after the buffer is deleted
    -- below and errors with "Invalid buffer id" from vim.fs.root.
    vim.api.nvim_buf_call(buf, function()
      vim.cmd('noautocmd setlocal filetype=' .. ft)
    end)
    return buf
  end
  local function boosted(buf)
    local item = { label = 'foo(int) : void', filterText = 'foo', kind = 2 }
    usage.boost({ bufnr = buf }, { item })
    return item.score_offset or 0
  end
  vim.fn.mkdir(tmp .. '/projA/.git', 'p')
  vim.fn.mkdir(tmp .. '/projB/.git', 'p')
  local java_buf = usage_buf(tmp .. '/projA/src/A.java', 'java')
  local py_buf = usage_buf(tmp .. '/projB/b.py', 'python')
  local lua_buf = usage_buf(tmp .. '/projA/c.lua', 'lua')
  usage.record(java_buf, { label = 'foo(String s) : void', filterText = 'foo', kind = 2 })
  usage.record(java_buf, { label = 'foo(int) : void', filterText = 'foo', kind = 2 })
  usage.record(lua_buf, { label = 'foo', kind = 2 })
  if boosted(java_buf) ~= 4 then
    h.fail(('completion_usage: java item boosted by %d after 2 uses, want 4'):format(boosted(java_buf)))
  end
  if boosted(py_buf) ~= 0 then
    h.fail 'completion_usage: usage in projA leaked into projB'
  end
  if boosted(lua_buf) ~= 0 then
    h.fail 'completion_usage: lua buffers should not be tracked'
  end
  usage.flush()
  local db_files = vim.fn.glob(usage.state_dir .. '/projA-*.json', false, true)
  local db = #db_files == 1 and vim.json.decode(table.concat(vim.fn.readfile(db_files[1]), '\n')) or {}
  if db['java\t2\tfoo'] ~= 2 or vim.tbl_count(db) ~= 1 then
    h.fail(('completion_usage: projA db is %s, want { "java\\t2\\tfoo": 2 }'):format(vim.inspect(db)))
  end
  for _, buf in ipairs { java_buf, py_buf, lua_buf } do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  usage.state_dir = real_state_dir
  local pruned = usage.prune({ a = 5, b = 1, c = 9, d = 3 }, 2)
  if not vim.deep_equal(pruned, { a = 5, c = 9 }) then
    h.fail(('completion_usage.prune kept %s, want { a = 5, c = 9 }'):format(vim.inspect(pruned)))
  end

  -- Big-file guard (custom.bigfile): huge or minified files open without treesitter/syntax.
  local bigfile = require 'custom.bigfile'
  local long_path = vim.fn.tempname() .. '.json'
  vim.fn.writefile({ '{"k": "' .. ('x'):rep(bigfile.MAX_LINE + 1) .. '"}' }, long_path)
  vim.cmd.edit(long_path)
  local long_buf = vim.api.nvim_get_current_buf()
  if not bigfile.is_big(long_buf) then
    h.fail 'bigfile: a minified one-line JSON file is not detected as big'
  elseif vim.treesitter.highlighter.active[long_buf] then
    h.fail 'bigfile: treesitter highlighting started on a big file'
  end
  vim.cmd 'bwipeout!'
  local small = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(small, 0, -1, false, { 'local x = 1' })
  if bigfile.is_big(small) then
    h.fail 'bigfile: a one-line scratch buffer is detected as big'
  end
  vim.api.nvim_buf_delete(small, { force = true })

  -- Idle LSP reaper (custom.lsp_idle): a client without buffers is stopped after the timeout.
  local lsp_idle = require 'custom.lsp_idle'
  if vim.fn.exists ':LspIdle' ~= 2 then
    h.fail 'user command :LspIdle is not defined'
  end
  -- Minimal in-process server: answers initialize/shutdown, exits on `exit`.
  local function fake_server(dispatchers)
    local closing = false
    return {
      request = function(method, _, callback)
        if method == 'initialize' then
          callback(nil, { capabilities = {} })
        elseif method == 'shutdown' then
          callback(nil, vim.NIL)
        end
        return true, 1
      end,
      notify = function(method)
        if method == 'exit' and not closing then
          closing = true
          dispatchers.on_exit(0, 15)
        end
        return true
      end,
      is_closing = function()
        return closing
      end,
      terminate = function()
        if not closing then
          closing = true
          dispatchers.on_exit(0, 15)
        end
      end,
    }
  end
  local idle_client = vim.lsp.start({ name = 'idle-test', cmd = fake_server, root_dir = vim.fn.getcwd() }, { attach = false })
  if idle_client then
    local real_timeout = lsp_idle.TIMEOUT_MS
    lsp_idle.TIMEOUT_MS = 0
    lsp_idle.check() -- first sighting starts the idle clock
    lsp_idle.check() -- timeout 0: stop it
    vim.wait(1000, function()
      return vim.lsp.get_client_by_id(idle_client) == nil
    end)
    if vim.lsp.get_client_by_id(idle_client) then
      h.fail 'lsp_idle: a client with no buffers was not stopped'
    end
    lsp_idle.TIMEOUT_MS = real_timeout
  else
    h.fail 'lsp_idle: could not start the in-process test client'
  end

  -- Usage lens (custom.usage_lens): "N usages" above functions, from documentSymbol + references.
  local usage_lens = require 'custom.usage_lens'
  local ul_file = vim.fn.tempname() .. '.txt'
  vim.fn.writefile({
    'function top() end', -- 1: count goes at the end of line 1
    'local function foo()', -- 2
    'end',
    '@decor', -- 4: lens goes above the decorator, not between it and the signature
    'function bar()', -- 5
    'end',
    'vim.cb(function() end)', -- 7: anonymous callback lua_ls names after the call: no lens
  }, ul_file)
  vim.cmd.edit(ul_file)
  local ul_buf = vim.api.nvim_get_current_buf()
  local ul_uri = vim.uri_from_fname(ul_file)
  local function fn_sym(name, line, char, last)
    local pos = { line = line, character = char }
    return {
      name = name,
      kind = 12,
      range = { start = { line = line, character = 0 }, ['end'] = { line = last, character = 3 } },
      selectionRange = { start = pos, ['end'] = pos },
    }
  end
  local function loc(line, char)
    return { uri = ul_uri, range = { start = { line = line, character = char }, ['end'] = { line = line, character = char + 3 } } }
  end
  -- References per name line; foo's list also has its own declaration, which must not count.
  local refs = { [0] = {}, [1] = { loc(1, 15), loc(5, 2), loc(6, 2) }, [4] = { loc(2, 0) } }
  local function lens_server(dispatchers)
    local closing = false
    return {
      request = function(method, params, callback)
        if method == 'initialize' then
          callback(nil, { capabilities = { documentSymbolProvider = true, referencesProvider = true } })
        elseif method == 'textDocument/documentSymbol' then
          callback(nil, { fn_sym('top', 0, 9, 0), fn_sym('foo', 1, 15, 2), fn_sym('bar', 4, 9, 5), fn_sym('vim.cb', 6, 7, 6) })
        elseif method == 'textDocument/references' then
          callback(nil, refs[params.position.line] or { loc(0, 0), loc(0, 1), loc(0, 2), loc(0, 3), loc(0, 4) })
        elseif method == 'shutdown' then
          callback(nil, vim.NIL)
        end
        return true, 1
      end,
      notify = function(method)
        if method == 'exit' and not closing then
          closing = true
          dispatchers.on_exit(0, 15)
        end
        return true
      end,
      is_closing = function()
        return closing
      end,
      terminate = function()
        closing = true
      end,
    }
  end
  local lens_client = vim.lsp.start { name = 'usage-lens-test', cmd = lens_server, root_dir = vim.fn.fnamemodify(ul_file, ':h') }
  local function lenses()
    local found = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(ul_buf, usage_lens.ns, 0, -1, { details = true })) do
      local d = m[4]
      found[m[2] + 1] = d.virt_text and ('eol:' .. vim.trim(d.virt_text[1][1])) or d.virt_lines[1][2][1]
    end
    return found
  end
  local want = { [1] = 'eol:no usages', [2] = '2 usages', [4] = '1 usage' }
  vim.wait(3000, function()
    return vim.deep_equal(lenses(), want)
  end, 50)
  if not vim.deep_equal(lenses(), want) then
    h.fail('usage_lens: expected lenses ' .. vim.inspect(want) .. ', got ' .. vim.inspect(lenses()))
  end
  if vim.fn.maparg('gru', 'n') == '' then
    h.fail 'usage_lens: gru is not mapped in an LSP buffer'
  end
  -- gru on the decorator line asks for bar's references from its name, then puts the cursor back.
  local builtin = require 'telescope.builtin'
  local real_refs, asked_at = builtin.lsp_references, nil
  builtin.lsp_references = function()
    asked_at = vim.api.nvim_win_get_cursor(0)
  end
  vim.api.nvim_win_set_cursor(0, { 4, 2 })
  usage_lens.open(ul_buf, 4)
  builtin.lsp_references = real_refs
  if not vim.deep_equal(asked_at, { 5, 9 }) or not vim.deep_equal(vim.api.nvim_win_get_cursor(0), { 4, 2 }) then
    h.fail(('usage_lens: open() asked at %s (want {5, 9}), cursor left at %s'):format(vim.inspect(asked_at), vim.inspect(vim.api.nvim_win_get_cursor(0))))
  end
  if lens_client then
    vim.lsp.get_client_by_id(lens_client):stop(true)
  end
  vim.api.nvim_buf_delete(ul_buf, { force = true })
  vim.fn.delete(ul_file)

  -- Accepting mid-word swallows a matching tail after the cursor (custom.completion_suffix).
  local suffix = require 'custom.completion_suffix'
  local function edit(s, e, text)
    return { range = { start = { line = 0, character = s }, ['end'] = { line = 0, character = e } }, newText = text }
  end
  -- { name, line, edit, want end column }
  for _, case in ipairs {
    { 'matching tail', 'new UnknownBlueprintException();', edit(4, 20, 'UnknownBlueprintException'), 29 },
    { 'non-matching tail', 'new UnknownFoo();', edit(4, 11, 'UnknownError'), 11 },
    { 'method snippet', 'obj.getFooBar();', edit(4, 9, 'getFooBar(${1})'), 13 },
    { 'nothing after', 'new Unknown', edit(4, 11, 'UnknownError'), 11 },
    { 'tail longer than item', 'new FooBarBaz', edit(4, 5, 'Foo'), 5 },
    { 'case mismatch', 'new UnknownBlueprintexception', edit(4, 20, 'UnknownBlueprintException'), 20 },
    { 'empty newText', 'new Foo', edit(4, 5, ''), 5 },
  } do
    local got = suffix.extend(case[3], case[2]).range['end'].character
    if got ~= case[4] then
      h.fail(('completion_suffix %s: end column %d, want %d'):format(case[1], got, case[4]))
    end
  end
  local multi = edit(4, 5, 'FooBar')
  multi.range['end'].line = 1
  if suffix.extend(multi, 'Bar').range['end'].character ~= 5 then
    h.fail 'completion_suffix: multi-line edit should be left alone'
  end
  -- End to end through blink's own get_from_item (wrapped in init.lua's blink config).
  require('lazy').load { plugins = { 'blink.cmp' } }
  local sfx_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(sfx_buf)
  vim.api.nvim_buf_set_lines(sfx_buf, 0, -1, false, { 'throw new UnknownBlueprintException();' })
  vim.api.nvim_win_set_cursor(0, { 1, 26 })
  local te = require('blink.cmp.lib.text_edits').get_from_item {
    label = 'UnknownBlueprintException',
    cursor_column = 26,
    textEdit = edit(10, 26, 'UnknownBlueprintException'),
  }
  if te.range['end'].character ~= 35 then
    h.fail(('completion_suffix: blink get_from_item end column %d, want 35 (not wrapped?)'):format(te.range['end'].character))
  end
  vim.api.nvim_buf_delete(sfx_buf, { force = true })

  -- custom.ts_stale_highlight: while an async re-parse runs, the highlighter must not query the
  -- pre-edit tree (Index out of bounds once lines were deleted, e.g. undoing a snippet).
  local tsh_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(tsh_buf)
  local tsh_lines = { 'class A {' }
  for n = 1, 30 do
    vim.list_extend(tsh_lines, { '    /**', '     * Doc ' .. n .. '.', '     */', '    int m' .. n .. '() { return ' .. n .. '; } // c', '' })
  end
  table.insert(tsh_lines, '}')
  vim.api.nvim_buf_set_lines(tsh_buf, 0, -1, false, tsh_lines)
  vim.bo[tsh_buf].filetype = 'java'
  local tsh_hl = vim.treesitter.highlighter.active[tsh_buf]
  if not tsh_hl then
    vim.treesitter.start(tsh_buf, 'java')
    tsh_hl = vim.treesitter.highlighter.active[tsh_buf]
  end
  tsh_hl.tree:parse(true)
  tsh_hl:prepare_highlight_states(0, #tsh_lines)
  -- Delete the last 20 lines (as undoing a snippet would) without re-parsing, mid "async parse".
  vim.api.nvim_buf_set_lines(tsh_buf, #tsh_lines - 21, #tsh_lines - 1, false, {})
  tsh_hl.parsing = true
  local tsh_visited = 0
  tsh_hl:for_each_highlight_state(function(state)
    tsh_visited = tsh_visited + 1
    local ok, err = pcall(function()
      for _ in state.highlighter_query:query():iter_captures(state.tstree:root(), tsh_buf, 0, -1) do
      end
    end)
    if not ok then
      h.fail('ts_stale_highlight: highlighter read a stale tree: ' .. tostring(err))
    end
  end)
  tsh_hl.parsing = false
  if tsh_visited == 0 then
    h.fail 'ts_stale_highlight: no highlight state was used while parsing (should swap in the edited tree)'
  end
  vim.api.nvim_buf_delete(tsh_buf, { force = true })

  -- Typing on an empty line indents it first (custom.blank_line_indent).
  local bli = require 'custom.blank_line_indent'
  local bli_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(bli_buf)
  vim.bo[bli_buf].expandtab, vim.bo[bli_buf].tabstop, vim.bo[bli_buf].shiftwidth = false, 8, 8
  -- { line, desired cols, want prefix }
  for _, case in ipairs {
    { '', 16, '\t\t' },
    { '\t', 16, '\t' },
    { '', 12, '\t    ' },
    { '\t\t', 16, nil },
    { '\t\t\t', 16, nil },
    { '    ', 16, nil },
    { 'x', 16, nil },
    { '', nil, nil },
  } do
    local got = bli.prefix_for(case[1], case[2], bli_buf)
    if got ~= case[3] then
      h.fail(('blank_line_indent.prefix_for(%q, %s) = %q, want %q'):format(case[1], tostring(case[2]), tostring(got), tostring(case[3])))
    end
  end
  vim.bo[bli_buf].expandtab, vim.bo[bli_buf].shiftwidth = true, 4
  if bli.prefix_for('', 8, bli_buf) ~= '        ' then
    h.fail 'blank_line_indent.prefix_for with expandtab should give 8 spaces'
  end
  vim.bo[bli_buf].expandtab, vim.bo[bli_buf].shiftwidth = false, 8

  -- End to end in a Java buffer with treesitter's indentexpr. Filetype set without autocmds so
  -- jdtls doesn't try to attach to this unnamed buffer.
  local java_lines = { 'class Foo {', '\tvoid m() {', '\t\tint x = 1;', '', '\t}', '}' }
  local function blank_line_buf(ft, lines)
    vim.api.nvim_buf_set_lines(bli_buf, 0, -1, false, lines)
    vim.cmd('noautocmd setlocal filetype=' .. ft)
    vim.treesitter.start(bli_buf, ft)
    vim.bo[bli_buf].indentexpr = "v:lua.require'nvim-treesitter'.indentexpr()"
  end
  blank_line_buf('java', java_lines)
  vim.api.nvim_win_set_cursor(0, { 4, 0 })
  vim.api.nvim_feedkeys('iObj\27', 'xt', false)
  if vim.fn.getline(4) ~= '\t\tObj' then
    h.fail(('blank_line_indent: typing on the empty line gave %q, want "\\t\\tObj"'):format(vim.fn.getline(4)))
  end

  -- A multi-line LuaSnip snippet expanded there is indented on every line.
  local ls = require 'luasnip'
  if #ls.get_snippets 'java' == 0 then
    require('luasnip.loaders.from_lua').load { paths = { vim.fn.stdpath 'config' .. '/lua/custom/snippets' }, include = { 'java' } }
  end
  local fori
  for _, snippet in ipairs(ls.get_snippets 'java') do
    if snippet.trigger == 'fori' then
      fori = snippet
    end
  end
  blank_line_buf('java', java_lines)
  vim.api.nvim_win_set_cursor(0, { 4, 0 })
  vim.api.nvim_feedkeys('ifori\27', 'xt', false)
  if not fori then
    h.fail 'blank_line_indent: fori snippet not found'
  else
    vim.api.nvim_win_set_cursor(0, { 4, 6 })
    ls.snip_expand(fori, { clear_region = { from = { 3, 2 }, to = { 3, 6 } } })
    local got = vim.api.nvim_buf_get_lines(bli_buf, 3, 6, false)
    if not (got[1]:match '^\t\tfor %(' and got[2]:match '^\t\t\t' and got[3] == '\t\t}') then
      h.fail('blank_line_indent: fori on the empty line expanded to ' .. vim.inspect(got))
    end
    ls.unlink_current()
    -- Flush the keys LuaSnip queued to select the first placeholder, and leave Select mode.
    vim.api.nvim_feedkeys(vim.keycode '<Esc>', 'xt', false)
  end

  -- Python is excluded: a col-0 line stays at col 0.
  blank_line_buf('python', { 'def f():', '    x = 1', '', '' })
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.api.nvim_feedkeys('iy\27', 'xt', false)
  if vim.fn.getline(3) ~= 'y' then
    h.fail(('blank_line_indent: python line got indented: %q'):format(vim.fn.getline(3)))
  end
  vim.api.nvim_buf_delete(bli_buf, { force = true })

  -- Browser-style tab close/reopen (custom.tabs, <leader>w / <leader>W).
  local tabs = require 'custom.tabs'
  local function tab_file(name, lines)
    local path = tmp .. '/tabs/' .. name
    vim.fn.mkdir(tmp .. '/tabs', 'p')
    vim.fn.writefile(lines or { name .. ' 1', name .. ' 2', name .. ' 3' }, path)
    vim.cmd.edit(vim.fn.fnameescape(path))
    return vim.api.nvim_get_current_buf()
  end
  local function current_name()
    return vim.fs.basename(vim.api.nvim_buf_get_name(0))
  end
  vim.cmd 'silent! only'
  tab_file 'a.txt'
  tab_file 'b.txt'
  tab_file 'c.txt'
  tab_file 'b.txt'
  vim.api.nvim_win_set_cursor(0, { 2, 1 })
  tab_file 'c.txt' -- MRU now c, b, a; bufferline order is a, b, c
  tabs.close()
  if current_name() ~= 'b.txt' then
    h.fail(('tabs.close from c.txt went to %s, want b.txt'):format(current_name()))
  end
  tabs.close()
  if current_name() ~= 'a.txt' then
    h.fail(('tabs.close from b.txt went to %s, want a.txt'):format(current_name()))
  end
  tabs.reopen()
  if current_name() ~= 'b.txt' or vim.api.nvim_win_get_cursor(0)[1] ~= 2 then
    h.fail(('tabs.reopen gave %s at line %d, want b.txt at line 2'):format(current_name(), vim.api.nvim_win_get_cursor(0)[1]))
  end
  tabs.reopen()
  if current_name() ~= 'c.txt' then
    h.fail(('second tabs.reopen gave %s, want c.txt'):format(current_name()))
  end
  vim.cmd.vsplit()
  tabs.close()
  if #vim.api.nvim_tabpage_list_wins(0) ~= 2 then
    h.fail(('tabs.close in a split left %d windows, want 2'):format(#vim.api.nvim_tabpage_list_wins(0)))
  end
  vim.cmd 'silent! only'
  local autosave = require 'custom.autosave'
  local real_confirm = vim.fn.confirm
  local prompted = false
  vim.fn.confirm = function()
    prompted = true
    return 3 -- Cancel
  end
  -- Autosave on (the default): closing a modified tab saves it without asking.
  local saved = tab_file 'e.txt'
  vim.api.nvim_buf_set_lines(saved, 0, 1, false, { 'autosaved' })
  tabs.close()
  if prompted or vim.api.nvim_buf_is_valid(saved) or vim.fn.readfile(tmp .. '/tabs/e.txt')[1] ~= 'autosaved' then
    h.fail 'tabs.close with autosave on did not save the modified buffer without prompting'
  end
  -- Autosave off: the save prompt comes back, and Cancel keeps the tab open.
  autosave.enabled = false
  local dirty = tab_file 'd.txt'
  vim.api.nvim_buf_set_lines(dirty, 0, 1, false, { 'changed' })
  tabs.close()
  autosave.enabled = true
  vim.fn.confirm = real_confirm
  if not prompted or not vim.api.nvim_buf_is_valid(dirty) or vim.api.nvim_get_current_buf() ~= dirty then
    h.fail 'tabs.close on a modified buffer did not stop when the save prompt was cancelled'
  end
  vim.bo[dirty].modified = false -- or leaving it during cleanup would autosave it
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf):find(tmp .. '/tabs/', 1, true) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end

  -- jdtls indentation follows the buffer (custom.jdtls_indent).
  local jdtls_indent = require 'custom.jdtls_indent'
  local ind_buf = vim.api.nvim_create_buf(true, false)
  vim.bo[ind_buf].expandtab = false
  vim.bo[ind_buf].tabstop = 8
  vim.bo[ind_buf].shiftwidth = 0
  local fmt = jdtls_indent.format_settings(ind_buf)
  if fmt.insertSpaces ~= false or fmt.tabSize ~= 8 then
    h.fail(('jdtls_indent: noexpandtab ts=8 sw=0 gave %s'):format(vim.inspect(fmt)))
  end
  vim.bo[ind_buf].expandtab = true
  vim.bo[ind_buf].shiftwidth = 2
  fmt = jdtls_indent.format_settings(ind_buf)
  if fmt.insertSpaces ~= true or fmt.tabSize ~= 2 then
    h.fail(('jdtls_indent: expandtab sw=2 gave %s'):format(vim.inspect(fmt)))
  end
  local notifications = {}
  local fake_client = {
    id = 99,
    name = 'jdtls',
    settings = { java = { imports = { x = 1 } } },
    notify = function(_, method, params)
      table.insert(notifications, { method = method, params = vim.deepcopy(params) })
    end,
  }
  local real_get_clients = vim.lsp.get_clients
  vim.lsp.get_clients = function()
    return { fake_client }
  end
  jdtls_indent.sync(ind_buf)
  jdtls_indent.sync(ind_buf)
  vim.lsp.get_clients = real_get_clients
  local sent_settings = notifications[1] and notifications[1].params.settings or {}
  if
    #notifications ~= 1
    or notifications[1].method ~= 'workspace/didChangeConfiguration'
    or vim.tbl_get(sent_settings, 'java', 'imports', 'x') ~= 1
    or not vim.deep_equal(vim.tbl_get(sent_settings, 'java', 'format'), { insertSpaces = true, tabSize = 2 })
  then
    h.fail(('jdtls_indent.sync sent %s, want one full didChangeConfiguration'):format(vim.inspect(notifications)))
  end
  vim.api.nvim_buf_delete(ind_buf, { force = true })

  -- `new` snippet: declaration at statement start, bare expression inside arguments etc.
  local new_decl, new_expr
  for _, sn in ipairs(dofile((vim.env.KICKSTART_REPO or vim.fn.getcwd()) .. '/lua/custom/snippets/java.lua')) do
    if sn.trigger == 'new' then
      if table.concat(sn.dscr or {}):find 'expression' then
        new_expr = sn
      else
        new_decl = sn
      end
    end
  end
  local snip_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(snip_buf)
  local function new_kind(lines)
    vim.api.nvim_buf_set_lines(snip_buf, 0, -1, false, lines)
    vim.api.nvim_win_set_cursor(0, { #lines, #lines[#lines] })
    local prefix = lines[#lines]
    local d, e = new_decl.show_condition(prefix), new_expr.show_condition(prefix)
    return d ~= e and (e and 'expression' or 'statement') or ('both=' .. tostring(d))
  end
  if not (new_decl and new_expr) then
    h.fail 'java snippets: expected two `new` snippets (declaration + expression)'
  else
    for _, case in ipairs {
      { { 'foo(ne' }, 'expression' },
      { { 'foo(a, ne' }, 'expression' },
      { { 'x = ne' }, 'expression' },
      { { 'return ne' }, 'expression' },
      { { 'run(() -> ne' }, 'expression' },
      { { 'var y = cond ? ne' }, 'expression' },
      { { 'method(', '    ne' }, 'expression' },
      { { 'ne' }, 'statement' },
      { { 'int a = 1;', '    ne' }, 'statement' },
      { { 'if (x) ne' }, 'statement' },
      { { 'case A: ne' }, 'statement' },
      { { 'void f() {', '    ne' }, 'statement' },
    } do
      local got = new_kind(case[1])
      if got ~= case[2] then
        h.fail(('java `new` snippet after %s: %s, want %s'):format(vim.inspect(case[1]), got, case[2]))
      end
    end
  end
  vim.api.nvim_buf_delete(snip_buf, { force = true })

  -- Context-aware snippets: in each container only the valid snippets are listed, at most one per
  -- trigger, and member snippets take the container's shape (no body in interfaces, ...).
  local java_snippets = dofile((vim.env.KICKSTART_REPO or vim.fn.getcwd()) .. '/lua/custom/snippets/java.lua')
  local by_trig, all_trigs = {}, {}
  for _, sn in ipairs(java_snippets) do
    if not by_trig[sn.trigger] then
      by_trig[sn.trigger] = sn
      table.insert(all_trigs, sn.trigger)
    end
  end
  for _, trig in ipairs { 'mpa', 'prv', 'psf' } do
    if by_trig[trig] then
      h.fail('java snippets: unexpected trigger ' .. trig)
    end
  end
  local ctx_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(ctx_buf)
  -- The listed snippet per trigger with the cursor at the end of `X` in `lines`; fails on two.
  local function listed(name, lines, filetype)
    vim.cmd('noautocmd setlocal filetype=' .. (filetype or 'java'))
    vim.api.nvim_buf_set_lines(ctx_buf, 0, -1, false, lines)
    local row
    for idx, line in ipairs(lines) do
      row = row or (line:find 'X$' and idx)
    end
    vim.api.nvim_win_set_cursor(0, { row, #lines[row] })
    local out = {}
    for _, sn in ipairs(java_snippets) do
      if sn.show_condition(lines[row]) then
        if out[sn.trigger] then
          h.fail(('java snippets (%s): two snippets listed for %s'):format(name, sn.trigger))
        end
        out[sn.trigger] = sn
      end
    end
    return out
  end
  -- The snippet's text with placeholders filled by their defaults; `doc` = keep the m... snippets'
  -- leading Javadoc skeleton (dropped by default so the patterns below check the declaration).
  local function body_of(sn, doc)
    local text = table.concat(sn:get_docstring(), '\n'):gsub('%$%{%d+:([^}]*)%}', '%1'):gsub('%$%d+', '')
    return doc and text or (text:gsub('^/%*%*\n.-%*/\n', ''))
  end
  -- `want`: trigger -> body pattern (listed with that body), true (listed) or false (hidden).
  for _, case in ipairs {
    {
      'interface',
      { 'interface I {', '    X', '}' },
      {
        m = '^void name%(.*%);$',
        ma = '^void name%(.*%);$',
        md = '^default void name%(.*%) {',
        ms = '^static void name%(.*%) {',
        f = '^Type NAME = .*;$',
        get = '^Type getName%(%);$',
        set = '^void setName%(Type name%);$',
        test = '^@Test\ndefault void',
        mt = false,
        mf = false,
        fp = false,
        ctor = false,
        fgs = false,
        sout = false,
        intf = true,
      },
    },
    {
      'class',
      { 'class A {', '    X', '}' },
      { m = '^public void name%(.*%) {\n', fp = '^private Type name;$', ctor = '^public ', ma = false, md = false, sout = false, fin = false, cls = true },
    },
    {
      'abstract class',
      { 'public abstract class A {', '    X', '}' },
      {
        mta = '^protected abstract void name%(.*%);$',
        mps = '^private static void name%(',
        fp = '^private Type name;$',
        ftsf = '^protected static final Type NAME = .*;$',
      },
    },
    { 'enum', { 'enum E {', '    A, B;', '    X', '}' }, { ma = true, ctor = '^%(%) {', f = true } },
    { 'record', { 'record R(int a) {', '    X', '}' }, { f = false, fp = false, fs = true, set = false, fgs = false, ma = false, m = true } },
    { 'annotation', { '@interface An {', '    X', '}' }, { m = '^String name%(%);$', f = '^Type NAME', ms = false, get = false, cls = false } },
    {
      'method body',
      { 'class A {', '    void f() {', '        X', '    }', '}' },
      { sout = true, fori = true, new = '^Object obj = new', m = false, f = false, cls = false, ctor = false, al = true },
    },
    {
      'anonymous class',
      { 'class A {', '    void f() {', '        run(new Runnable() {', '            X', '        });', '    }', '}' },
      { m = '^public void name%(.*%) {', sout = false },
    },
    { 'field initialiser', { 'class A {', '    Object o = X', '}' }, { new = '^new Object%(%)$', sout = false } },
    {
      'top level',
      { 'package a;', '', 'X' },
      { clsaei = '^public abstract class .* extends Parent implements Interface {', intf = true, sout = false, m = false },
    },
    { 'top level, empty file', { 'X' }, { cls = true, sout = false, m = false } },
    { 'unknown (no java parser)', { 'X' }, { m = '^public void name%(.*%) {', sout = true, ma = true, md = false }, 'text' },
  } do
    local got = listed(case[1], case[2], case[4])
    for trig, want in pairs(case[3]) do
      if not by_trig[trig] then
        h.fail('java snippets: missing trigger ' .. trig)
      elseif want == false and got[trig] then
        h.fail(('java snippets (%s): %s listed, want hidden'):format(case[1], trig))
      elseif want ~= false and not got[trig] then
        h.fail(('java snippets (%s): %s hidden, want listed'):format(case[1], trig))
      elseif type(want) == 'string' and not body_of(got[trig]):match(want) then
        h.fail(('java snippet %s (%s) expands to %q, want %s'):format(trig, case[1], body_of(got[trig]), want))
      end
    end
  end
  -- Every trigger is listed somewhere.
  local seen = {}
  for _, lines in ipairs {
    { 'interface I {', '    X', '}' },
    { 'abstract class A {', '    X', '}' },
    { 'enum E {', '    A;', '    X', '}' },
    { '@interface An {', '    X', '}' },
    { 'class A {', '    void f() {', '        X', '    }', '}' },
    { 'class A {', '    Object o = X', '}' },
  } do
    for trig in pairs(listed('coverage', lines)) do
      seen[trig] = true
    end
  end
  for _, trig in ipairs(all_trigs) do
    if not seen[trig] and trig ~= 'fin' and trig ~= 'fina' then -- fin/fina: constructor only, tested below
      h.fail('java snippets: ' .. trig .. ' is listed in no context')
    end
  end
  -- Javadoc is off by default (vim.g.java_javadoc unset): no snippet starts with one.
  if vim.g.java_javadoc then
    h.fail 'vim.g.java_javadoc should default to off'
  end
  for _, case in ipairs {
    { 'class', { 'class A {', '    X', '}' }, { 'm', 'mps', 'mta', 'get', 'gs', 'ctor', 'psvm', 'test', 'fp' } },
    { 'interface', { 'interface I {', '    X', '}' }, { 'm', 'md', 'ms' } },
    { 'annotation', { '@interface An {', '    X', '}' }, { 'm' } },
  } do
    local got = listed(case[1], case[2])
    for _, trig in ipairs(case[3]) do
      if got[trig] and body_of(got[trig], true):match '^/%*%*' then
        h.fail(('java snippet %s (%s) has a Javadoc with it off: %q'):format(trig, case[1], body_of(got[trig], true)))
      end
    end
  end
  vim.api.nvim_buf_delete(ctx_buf, { force = true })

  -- With vim.g.java_javadoc on, m... snippets get a Javadoc that follows the method head: typing
  -- into the placeholders and tabbing on redraws it. Off, the declaration is all there is.
  local doc_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(doc_buf)
  vim.cmd 'noautocmd setlocal filetype=java'
  vim.bo[doc_buf].expandtab, vim.bo[doc_buf].shiftwidth = true, 4
  local ls = require 'luasnip'
  local function variant(desc)
    for _, sn in ipairs(java_snippets) do
      if sn.trigger == 'm' and table.concat(sn.dscr, ' ') == desc then
        return sn
      end
    end
    error('no m snippet ' .. desc)
  end
  local function doc_expand(head, sn, container)
    vim.api.nvim_buf_set_lines(doc_buf, 0, -1, false, { container or 'class A {', '    ', '}' })
    ls.snip_expand(sn or by_trig.m, { pos = { 1, 4 } })
    for _, text in ipairs(head) do
      ls.session.current_nodes[doc_buf]:set_text { text }
      ls.jump(1)
    end
    if ls.get_active_snip() then -- a snippet with no $0 is already left after its last field
      ls.unlink_current()
    end
    return vim.api.nvim_buf_get_lines(doc_buf, 1, -2, false)
  end
  vim.g.java_javadoc = true
  for _, case in ipairs {
    { {}, { '    /**', '     *', '     */', '    public void name() {' } },
    {
      { '<T extends Comparable<T>, U> List<T>', 'find', 'long id, Map<K, V> m, @Size(min = 1, max = 2) String... rest, int[] xs' },
      {
        '    /**',
        '     *',
        '     * @param <T>',
        '     * @param <U>',
        '     * @param id',
        '     * @param m',
        '     * @param rest',
        '     * @param xs',
        '     * @return',
        '     */',
        '    public <T extends Comparable<T>, U> List<T> find(long id, Map<K, V> m, @Size(min = 1, max = 2) String... rest, int[] xs) {',
      },
    },
    { { 'void', 'run', 'int a' }, { '    /**', '     *', '     * @param a', '     */', '    public void run(int a) {' } },
  } do
    local got = vim.list_slice(doc_expand(case[1]), 1, #case[2])
    if not vim.deep_equal(got, case[2]) then
      h.fail(('java m snippet with head %s gave %s, want %s'):format(vim.inspect(case[1]), vim.inspect(got), vim.inspect(case[2])))
    end
  end
  for _, case in ipairs {
    {
      'interface I {',
      'interface method (no body)',
      { 'void', 'run', 'int a' },
      { '    /**', '     *', '     * @param a', '     */', '    void run(int a);' },
    },
    { '@interface An {', 'annotation element', {}, { '    /**', '     *', '     */', '    String name();' } },
  } do
    local got = doc_expand(case[3], variant(case[2]), case[1])
    if not vim.deep_equal(got, case[4]) then
      h.fail(('java %s with Javadoc on gave %s, want %s'):format(case[2], vim.inspect(got), vim.inspect(case[4])))
    end
  end
  vim.g.java_javadoc = nil
  for _, case in ipairs {
    { by_trig.m, 'class A {', { 'void', 'run', 'int a' }, { '    public void run(int a) {', '        ', '    }' } },
    { variant 'interface method (no body)', 'interface I {', { 'void', 'run', 'int a' }, { '    void run(int a);' } },
    { variant 'annotation element', '@interface An {', {}, { '    String name();' } },
  } do
    local got = doc_expand(case[3], case[1], case[2])
    if not vim.deep_equal(got, case[4]) then
      h.fail(('java m snippet with Javadoc off gave %s, want %s'):format(vim.inspect(got), vim.inspect(case[4])))
    end
  end
  vim.api.nvim_buf_delete(doc_buf, { force = true })

  -- fin / fina: initialise the constructor's remaining fields (`new` or a default value).
  local fin_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(fin_buf)
  vim.cmd 'noautocmd setlocal filetype=java'
  local fin_class = {
    'class Foo {',
    '    private static int COUNT;',
    '    private final List<String> items;',
    '    private Map<String, Integer> counts;',
    '    private int n;',
    '    private boolean done;',
    '    private String label;',
    '    private int[] data;',
    '    private int x;',
    '    private int y = 3;',
    '    private Repo repo;',
    '    public Foo(int x) {',
    '        this.x = x;',
    '        this.label = "a";',
    '        TRIGGER',
    '    }',
    '    void m() {',
    '        TRIGGER',
    '    }',
    '}',
  }
  local function fin_setup(trigger, line)
    local lines = vim.deepcopy(fin_class)
    lines[15] = lines[15]:gsub('TRIGGER', trigger)
    lines[18] = lines[18]:gsub('TRIGGER', trigger)
    vim.api.nvim_buf_set_lines(fin_buf, 0, -1, false, lines)
    vim.api.nvim_win_set_cursor(0, { line, #lines[line] })
    return lines[line]
  end
  for _, case in ipairs {
    { 'fin', 15, true },
    { 'fina', 15, true },
    { 'fin', 18, false }, -- in a method, not a constructor
    { 'foo(fin', 15, false }, -- expression position
  } do
    local trig = case[1]:match '%w+$'
    if not by_trig[trig] then
      h.fail('java snippets: missing trigger ' .. trig)
    elseif by_trig[trig].show_condition(fin_setup(case[1], case[2])) ~= case[3] then
      h.fail(('java %s snippet listed=%s on %q, want %s'):format(trig, not case[3], case[1], case[3]))
    end
  end
  local function fin_expand(trig)
    fin_setup('', 15)
    require('luasnip').snip_expand(by_trig[trig], { pos = { 14, 8 } })
    require('luasnip').unlink_current()
    return vim.api.nvim_buf_get_lines(fin_buf, 14, -1, false)
  end
  local got = fin_expand 'fina'
  local want = {
    '        this.items = new ArrayList<>();',
    '        this.counts = new HashMap<>();',
    '        this.n = 0;',
    '        this.done = false;',
    '        this.data = new int[0];',
    '        this.repo = new Repo();',
    '    }',
  }
  if not vim.deep_equal(vim.list_slice(got, 1, #want), want) then
    h.fail(('java fina expanded to %s, want %s'):format(vim.inspect(got), vim.inspect(want)))
  end
  got = fin_expand('fin')[1]
  if got ~= '        this.items = new ArrayList<>();' then
    h.fail(('java fin expanded to %q'):format(got))
  end
  -- Nothing left to initialise once fina has run: neither snippet is listed.
  fin_setup('', 15)
  vim.api.nvim_buf_set_lines(fin_buf, 14, 15, false, vim.list_extend(vim.list_slice(want, 1, 6), { '        fin' }))
  vim.api.nvim_win_set_cursor(0, { 21, 11 })
  if by_trig.fin.show_condition '        fin' then
    h.fail 'java fin snippet listed although every field is initialised'
  end
  vim.api.nvim_buf_delete(fin_buf, { force = true })

  -- /* */ block comments for gc / gcc in Java (custom.block_comment). noautocmd keeps jdtls from
  -- trying to attach to the scratch buffer; the maps are attached by hand instead.
  local bc_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(bc_buf)
  vim.cmd 'noautocmd setlocal filetype=java'
  require('custom.block_comment').attach(bc_buf)
  local function comment_case(name, lines, cursor, keys, want)
    vim.api.nvim_buf_set_lines(bc_buf, 0, -1, false, lines)
    vim.bo[bc_buf].undolevels = vim.bo[bc_buf].undolevels -- undo break, so `u` stops here
    vim.api.nvim_win_set_cursor(0, { cursor, 0 })
    vim.cmd('normal ' .. keys)
    local got = vim.api.nvim_buf_get_lines(bc_buf, 0, -1, false)
    if not vim.deep_equal(got, want) then
      h.fail(('block_comment %s: `%s` gave %s, want %s'):format(name, keys, vim.inspect(got), vim.inspect(want)))
    end
  end
  local code = { 'class A {', '    int a = 1;', '', '    int b = 2;', '}' }
  local wrapped = { 'class A {', '    /*', '    int a = 1;', '', '    int b = 2;', '    */', '}' }
  comment_case('wrap', code, 2, 'Vjjgc', wrapped)
  comment_case('wrap via motion', code, 2, 'gc2j', wrapped)
  comment_case('unwrap with gcc', wrapped, 4, 'gcc', code)
  comment_case('unwrap with gcgc', wrapped, 3, 'gcgc', code)
  comment_case('unwrap from the */ line', wrapped, 6, 'gcc', code)
  comment_case('dgc deletes the block', wrapped, 3, 'dgc', { 'class A {', '}' })
  comment_case('single line uses //', code, 2, 'gcc', { 'class A {', '    // int a = 1;', '', '    int b = 2;', '}' })
  comment_case('3gcc wraps', code, 2, '3gcc', wrapped)
  comment_case('// lines uncomment', { '    // int a = 1;', '    // int b = 2;' }, 1, 'Vjgc', { '    int a = 1;', '    int b = 2;' })
  comment_case('inline delimiters', { '    /* int a = 1;', '    int b = 2; */' }, 1, 'gcc', { '    int a = 1;', '    int b = 2;' })
  comment_case('one-line block', { '    /* int a = 1; */' }, 1, 'gcc', { '    int a = 1;' })
  comment_case(
    'decorated block',
    { '    /*', '     * int a = 1;', '     *', '     * int b = 2;', '     */' },
    2,
    'gcc',
    { '    int a = 1;', '', '    int b = 2;' }
  )
  comment_case('javadoc is left to the built-in', { '    /** Doc. */' }, 1, 'gcc', { '    // /** Doc. */' })
  comment_case('trailing comment is left to the built-in', { '    f(); /* x */' }, 1, 'gcc', { '    // f(); /* x */' })
  comment_case('range containing */ falls back to //', { 'f(); /* x */', 'g();' }, 1, 'Vjgc', { '// f(); /* x */', '// g();' })
  comment_case('one undo step', code, 2, 'Vjjgcu', code)
  comment_case('dot repeats a wrap', { 'a();', 'b();', '', 'c();', 'd();' }, 1, 'Vjgc5j.', { '/*', 'a();', 'b();', '*/', '', '/*', 'c();', 'd();', '*/' })
  vim.api.nvim_buf_delete(bc_buf, { force = true })

  -- DevOps filetype detection (custom.filetypes) and the LSP/lint setup that depends on it.
  for path, want in pairs {
    ['/r/compose.yaml'] = 'yaml.docker-compose',
    ['/r/docker-compose.yml'] = 'yaml.docker-compose',
    ['/r/docker-compose.override.yml'] = 'yaml.docker-compose',
    ['/r/compose.prod.yaml'] = 'yaml.docker-compose',
    ['/r/.github/workflows/ci.yml'] = 'yaml.github',
    ['/r/site.nginx'] = 'nginx',
    ['/r/nginx/templates/default.conf.template'] = 'nginx',
    ['/r/nginx/sites-enabled/app'] = 'nginx',
    ['/etc/apache2/sites-available/app.conf'] = 'apache',
    ['/r/config.yaml'] = 'yaml',
    ['/r/mycompose.yaml'] = 'yaml',
  } do
    local got = vim.filetype.match { filename = path }
    if got ~= want then
      h.fail(('filetype of %s is %s, want %s'):format(path, tostring(got), want))
    end
  end
  local yamlls = vim.lsp.config.yamlls or {}
  if not vim.tbl_contains(yamlls.filetypes or {}, 'yaml.github') then
    h.fail(('yamlls filetypes %s lack yaml.github'):format(vim.inspect(yamlls.filetypes)))
  end
  -- SchemaStore catalogs are filled in by before_init, when the server starts (init.lua).
  local function started_config(name)
    local cfg = vim.deepcopy(vim.lsp.config[name] or {})
    if type(cfg.before_init) == 'function' then
      cfg.before_init({}, cfg)
    end
    return cfg
  end
  if next(vim.tbl_get(started_config 'yamlls', 'settings', 'yaml', 'schemas') or {}) == nil then
    h.fail 'yamlls has no SchemaStore schemas'
  end
  if #(vim.tbl_get(started_config 'jsonls', 'settings', 'json', 'schemas') or {}) == 0 then
    h.fail 'jsonls has no SchemaStore schemas'
  end
  if vim.tbl_get(vim.lsp.config.yamlls or {}, 'settings', 'yaml', 'schemas') then
    h.fail 'yamlls schemas are built at startup; they belong in before_init'
  end

  -- RAM: servers scoped to the files that need them (init.lua `servers`).
  local tailwind = vim.lsp.config.tailwindcss or {}
  if vim.tbl_contains(tailwind.filetypes or {}, 'markdown') or not vim.tbl_contains(tailwind.filetypes or {}, 'html') then
    h.fail(('tailwindcss filetypes %s: want web files only, no markdown'):format(vim.inspect(tailwind.filetypes)))
  end
  local tw_root = 'unset'
  local tw_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(tw_buf, vim.fn.tempname() .. '/index.html')
  tailwind.root_dir(tw_buf, function(dir)
    tw_root = dir
  end)
  vim.api.nvim_buf_delete(tw_buf, { force = true })
  if tw_root ~= 'unset' then
    h.fail(('tailwindcss attached outside a Tailwind project (root %s)'):format(tostring(tw_root)))
  end
  local ts_init = (vim.lsp.config.ts_ls or {}).init_options or {}
  if vim.tbl_get(ts_init, 'tsserver', 'useSyntaxServer') ~= 'never' or not ts_init.disableAutomaticTypingAcquisition then
    h.fail(('ts_ls init_options %s: want one tsserver (no syntax server, no typings installer)'):format(vim.inspect(ts_init)))
  end
  if ts_init.hostInfo ~= 'neovim' then
    h.fail "ts_ls init_options lost lspconfig's hostInfo"
  end
  if vim.tbl_contains((vim.lsp.config.emmet_language_server or {}).filetypes or {}, 'eruby') then
    h.fail 'emmet_language_server still has lspconfig default filetypes'
  end
  if not vim.lsp.is_enabled 'nginx_language_server' then
    h.fail 'nginx_language_server is not enabled (it is not Mason-installed, so init.lua must enable it)'
  end
  if not vim.deep_equal(require('lint').linters_by_ft['yaml.github'], { 'actionlint' }) then
    h.fail 'nvim-lint does not run actionlint on yaml.github'
  end

  -- Everything still lazy (cmd/keys-triggered: trouble, lazygit, toggleterm, ...) gets its
  -- config run now, so a broken config can't hide behind a trigger nobody exercised.
  local pending = {}
  for name, plugin in pairs(lazy_config.plugins) do
    if plugin._.installed and not plugin._.loaded then
      table.insert(pending, name)
    end
  end
  if #pending > 0 then
    require('lazy').load { plugins = pending }
    vim.wait(200)
  end
  check_messages 'force-load'

  -- Cursor-line diagnostics are shown in full below the code, word-wrapped to the window
  -- (custom.diagnostic_wrap); other lines keep end-of-line virtual text. Runs after the
  -- force-load so init.lua's vim.diagnostic.config (nvim-lspconfig's config) is in effect.
  do
    local wrap = require 'custom.diagnostic_wrap'
    local cfg = vim.diagnostic.config() or {}
    if not (type(cfg.virtual_lines) == 'table' and cfg.virtual_lines.current_line == true and cfg.virtual_lines.format == wrap.format) then
      h.fail 'vim.diagnostic.config().virtual_lines is not { current_line = true, format = custom.diagnostic_wrap.format }'
    end
    if not (type(cfg.virtual_text) == 'table' and cfg.virtual_text.current_line == false) then
      h.fail 'vim.diagnostic.config().virtual_text.current_line is not false'
    end

    local msg = (
      'Expected 2 arguments but got 3; the extra argument will be ignored at runtime and '
      .. 'this sentence keeps going so that it cannot possibly fit on one line of a narrow window.'
    )
    local want = 'diag-code: ' .. msg
    local ns = vim.api.nvim_create_namespace 'smoke_diagnostic_wrap'
    vim.cmd 'vnew'
    local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
    vim.bo[buf].buftype = 'nofile'
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'local value = call(argument_one, argument_two)', 'local other = 1' })
    vim.api.nvim_win_set_width(win, 60)
    vim.cmd 'redraw'
    vim.api.nvim_win_set_cursor(win, { 1, 0 })
    vim.diagnostic.set(ns, buf, {
      { lnum = 0, col = 14, message = msg, code = 'diag-code', severity = vim.diagnostic.severity.WARN },
      { lnum = 1, col = 6, message = 'other line', severity = vim.diagnostic.severity.WARN },
    })

    local function check(width)
      local textwidth = width - vim.fn.getwininfo(win)[1].textoff
      local texts, eol_rows = {}, {}
      for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
        local d = mark[4]
        for _, vline in ipairs(d.virt_lines or {}) do
          local w = 0
          for _, chunk in ipairs(vline) do
            w = w + vim.fn.strdisplaywidth(chunk[1])
          end
          if w > textwidth then
            h.fail(('diagnostic virtual line is %d cells wide in a %d-cell text area: %s'):format(w, textwidth, vim.inspect(vline)))
          end
          table.insert(texts, vline[#vline][1])
        end
        if d.virt_text then
          eol_rows[mark[2]] = true
        end
      end
      local got = table.concat(texts, ' ')
      if got ~= want then
        h.fail(('cursor-line diagnostic at width %d is not the whole message:\n got: %s\nwant: %s'):format(width, got, want))
      end
      if eol_rows[0] or not eol_rows[1] then
        h.fail(('end-of-line diagnostic text should be on line 2 only, got rows %s'):format(vim.inspect(vim.tbl_keys(eol_rows))))
      end
    end
    check(60)
    -- Narrower window: WinResized redraws and re-wraps. Headless Neovim has no UI, so it never
    -- fires WinResized itself; fire it by hand.
    vim.api.nvim_win_set_width(win, 50)
    vim.api.nvim_exec_autocmds('WinResized', {})
    check(50)

    if wrap.wrap('aaaa bbbb cccccccccc', 4) ~= 'aaaa\nbbbb\ncccc\ncccc\ncc' then
      h.fail(('diagnostic_wrap.wrap long-word split: %q'):format(wrap.wrap('aaaa bbbb cccccccccc', 4)))
    end
    if wrap.wrap('mismatch:\n  expected `i32`, found `u8` here', 17) ~= 'mismatch:\n  expected `i32`,\n  found `u8` here' then
      h.fail(('diagnostic_wrap.wrap indent: %q'):format(wrap.wrap('mismatch:\n  expected `i32`, found `u8` here', 17)))
    end
    vim.api.nvim_buf_delete(buf, { force = true })
    check_messages 'diagnostic-wrap'
  end

  -- <leader>r (custom/plugins/run.lua): each file gets its own run terminal, side by side along
  -- the bottom, so running B doesn't kill A's still-running program; running A again replaces
  -- only A's terminal, in place.
  do
    local leader_r = vim.fn.maparg('<leader>r', 'n', false, true).callback
    if not leader_r then
      h.fail '<leader>r has no Lua callback'
    else
      vim.cmd 'tabnew'
      local code_win = vim.api.nvim_get_current_win()
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      local bufs = {}
      for _, name in ipairs { 'run_a.py', 'run_b.py' } do
        local path = dir .. '/' .. name
        vim.fn.writefile({ 'print(input())' }, path) -- waits on stdin, so the program keeps running
        local buf = vim.api.nvim_create_buf(true, false)
        vim.api.nvim_buf_set_name(buf, path)
        -- Skip the FileType autocmd: an LSP start scheduled now would error after the delete below.
        vim.api.nvim_buf_call(buf, function()
          vim.cmd 'noautocmd setlocal filetype=python'
        end)
        bufs[name] = buf
      end
      local function run_file(name)
        vim.api.nvim_set_current_win(code_win)
        vim.api.nvim_win_set_buf(code_win, bufs[name])
        leader_r()
      end
      -- Run terminals in this tab, left to right, as { win, buf, name } (name: which file it runs).
      local function terms()
        local found = {}
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
          local buf = vim.api.nvim_win_get_buf(win)
          if vim.b[buf].toggle_number then
            local bufname = vim.api.nvim_buf_get_name(buf)
            table.insert(found, { win = win, buf = buf, name = bufname:match 'run_[ab]%.py' })
          end
        end
        table.sort(found, function(x, y)
          return vim.fn.win_screenpos(x.win)[2] < vim.fn.win_screenpos(y.win)[2]
        end)
        return found
      end
      local function running(t)
        return vim.fn.jobwait({ vim.b[t.buf].terminal_job_id }, 0)[1] == -1
      end
      local function check_side_by_side(stage)
        local t = terms()
        if #t ~= 2 or t[1].name ~= 'run_a.py' or t[2].name ~= 'run_b.py' then
          h.fail(('[run %s] want run terminals A | B, got %s'):format(stage, vim.inspect(t)))
          return
        end
        if vim.fn.win_screenpos(t[1].win)[1] ~= vim.fn.win_screenpos(t[2].win)[1] then
          h.fail(('[run %s] run terminals are stacked, not side by side'):format(stage))
        end
        for _, term in ipairs(t) do
          if not running(term) then
            h.fail(('[run %s] %s is no longer running'):format(stage, term.name))
          end
        end
        return t
      end

      run_file 'run_a.py'
      vim.wait(5000, function()
        return #terms() == 1
      end)
      run_file 'run_b.py'
      vim.wait(5000, function()
        return #terms() == 2
      end)
      local before = check_side_by_side 'A then B'
      if before then
        run_file 'run_a.py'
        vim.wait(5000, function()
          local t = terms()
          return #t >= 2 and t[1].buf ~= before[1].buf
        end)
        local after = check_side_by_side 'A again'
        if after then
          if vim.api.nvim_buf_is_valid(before[1].buf) then
            h.fail "[run A again] A's previous terminal buffer was not wiped"
          end
          if after[2].buf ~= before[2].buf then
            h.fail "[run A again] B's terminal was replaced too"
          end
        end
      end

      for _, term in ipairs(require('toggleterm.terminal').get_all(true)) do
        term:shutdown()
      end
      vim.cmd 'tabclose'
      for _, buf in pairs(bufs) do
        vim.api.nvim_buf_delete(buf, { force = true })
      end
      vim.fn.delete(dir, 'rf')
      check_messages 'run'
    end
  end

  return ('startup clean, %d plugins loaded'):format(vim.tbl_count(lazy_config.plugins))
end

h.run_on_vim_enter(run)
