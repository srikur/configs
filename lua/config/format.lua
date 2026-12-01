local M = { running = false }

local cpp_extensions = {
  c = true, h = true, cc = true, hh = true, cpp = true, hpp = true,
  cxx = true, hxx = true, ['c++'] = true, ['h++'] = true,
  inl = true, ipp = true, tpp = true, ixx = true, cppm = true,
  cu = true, cuh = true, m = true, mm = true,
}
local excluded = {
  ['.git'] = true, ['.idea'] = true, build = true, out = true, dist = true,
  target = true, cmakefiles = true, _deps = true, vendor = true, third_party = true,
  ['third-party'] = true, external = true, node_modules = true, ['.venv'] = true,
  vcpkg_installed = true,
}

function M.is_cpp(path)
  return cpp_extensions[(path:match('%.([^./]+)$') or ''):lower()] == true
end

function M.executable()
  if vim.g.clang_format_path then
    assert(vim.fn.executable(vim.g.clang_format_path) == 1,
      'clang_format_path is not executable: ' .. vim.g.clang_format_path)
    return vim.g.clang_format_path
  end
  local arch = vim.uv.os_uname().machine == 'arm64' and 'macos-arm64' or 'macos-x64'
  for _, app in ipairs({ vim.fn.expand('~/Applications/CLion.app'), '/Applications/CLion.app' }) do
    local bin = app .. '/Contents/plugins/clion-radler/DotFiles/' .. arch .. '/clang-format'
    if vim.fn.executable(bin) == 1 then return bin end
  end
  for _, bin in ipairs({ vim.fn.exepath('clang-format'),
    vim.fn.stdpath('data') .. '/mason/bin/clang-format', '/opt/homebrew/opt/llvm/bin/clang-format' }) do
    if bin ~= '' and vim.fn.executable(bin) == 1 then return bin end
  end
  error('clang-format is missing. Install it or set vim.g.clang_format_path to its executable.')
end

function M.config(path)
  return vim.fs.find({ '.clang-format', '_clang-format' }, {
    path = vim.fs.dirname(path), upward = true, type = 'file',
  })[1]
end

local function run(argv, opts)
  local result = vim.system(argv, vim.tbl_extend('force', { text = true }, opts or {})):wait(10000)
  assert(result.code == 0, table.concat(argv, ' ') .. '\n' .. (result.stderr or 'Formatter failed'))
  return result.stdout or ''
end

function M.text(path, source)
  assert(M.config(path), 'No .clang-format or _clang-format found above ' .. path
    .. '\nExport the CLion style into the project root as .clang-format (with a hyphen).')
  -- clang-format can mistake C++26 annotations/splices in .h files for
  -- Objective-C messages. Use Neovim's C++ classification to bypass that
  -- heuristic, preserving config lookup and any explicit language directive.
  local assumed_path = path
  if path:match('%.h$') and not source:find('// clang-format Language:', 1, true) then
    local buf = vim.fn.bufnr(path)
    local ft = buf >= 0 and vim.bo[buf].filetype or ''
    if ft == '' then
      ft = vim.filetype.match({ filename = path, contents = vim.split(source, '\n', { plain = true }) })
    end
    if ft == 'cpp' then assumed_path = path:gsub('%.h$', '.hpp') end
  end
  local formatted = run({ M.executable(), '--style=file', '--fallback-style=none',
    '--assume-filename=' .. assumed_path }, { stdin = source, cwd = vim.fs.dirname(path), text = false })
  return require('config.annotation_spacing').normalize(formatted)
end

local function buffer_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
    .. (vim.bo[buf].endofline and '\n' or '')
end

local function source_text(buf)
  local source = buffer_text(buf)
  return vim.bo[buf].fileformat == 'dos' and source:gsub('\n', '\r\n') or source
end

local function apply(buf, formatted)
  local old = buffer_text(buf)
  local fileformat = vim.bo[buf].fileformat
  if formatted:find('\n', 1, true) then
    fileformat = formatted:find('\r\n', 1, true) and 'dos' or 'unix'
  end
  formatted = formatted:gsub('\r\n', '\n')
  if old == formatted and vim.bo[buf].fileformat == fileformat then return false end
  local views = {}
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    views[win] = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  end
  local lines = vim.split(formatted, '\n', { plain = true })
  if lines[#lines] == '' then table.remove(lines) end
  -- Apply only changed lines to preserve marks and keep a single undo step.
  local hunks = vim.diff(old, formatted, { result_type = 'indices' })
  for i = #hunks, 1, -1 do
    local h = hunks[i]
    local start = h[2] == 0 and h[1] or h[1] - 1
    local replacement = {}
    for j = h[3], h[3] + h[4] - 1 do replacement[#replacement + 1] = lines[j] end
    if i < #hunks then vim.api.nvim_buf_call(buf, function() vim.cmd('undojoin') end) end
    vim.api.nvim_buf_set_lines(buf, start, start + h[2], false, replacement)
  end
  vim.bo[buf].endofline = formatted:sub(-1) == '\n'
  vim.bo[buf].fileformat = fileformat
  for win, view in pairs(views) do
    if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_call(win, function() vim.fn.winrestview(view) end) end
  end
  return true
end

function M.buffer(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if buf == 0 then buf = vim.api.nvim_get_current_buf() end
  local path = vim.api.nvim_buf_get_name(buf)
  if M.is_cpp(path) then
    assert(vim.bo[buf].modifiable, 'Buffer is not modifiable: ' .. path)
    apply(buf, M.text(path, source_text(buf)))
  else
    vim.lsp.buf.format({ bufnr = buf, async = false, timeout_ms = 5000 })
  end
end

local function eligible(relative)
  for part in relative:gmatch('[^/]+') do
    part = part:lower()
    if excluded[part] or part:match('^build%-') or part:match('^cmake%-build') then return false end
  end
  return M.is_cpp(relative)
end

function M.files(root)
  local git = vim.system({ 'git', '-C', root, 'ls-files', '-z', '--cached', '--others',
    '--exclude-standard' }, { text = false }):wait(10000)
  local output
  if git.code == 0 then output = git.stdout else
    local rg = vim.system({ 'rg', '--files', '--hidden', '-0', '--glob', '!.git/**', root },
      { text = false }):wait(10000)
    assert(rg.code == 0 or rg.code == 1, rg.stderr or 'File discovery failed')
    output = rg.stdout
  end
  local paths, seen = {}, {}
  for _, relative in ipairs(vim.split(output or '', '\0', { plain = true, trimempty = true })) do
    local path = relative:sub(1, 1) == '/' and relative or root .. '/' .. relative
    local real = vim.uv.fs_realpath(path)
    local rel = vim.fs.relpath(root, path)
    local stat = vim.uv.fs_lstat(path)
    -- Don't traverse submodules or symlinks into another project.
    if rel and eligible(rel) and stat and stat.type == 'file' and real
      and vim.fs.relpath(root, real) and not seen[real] then
      seen[real] = true
      paths[#paths + 1] = path
    end
  end
  table.sort(paths)
  return paths
end

function M.write_all(opts)
  opts = opts or {}
  assert(not M.running, 'Project formatting is already running')
  -- Build commands can retain a project root while a terminal has focus.
  local root = opts.root or require('config.project').root()
  root = vim.uv.fs_realpath(root) or root
  assert(root ~= '/' and root ~= vim.uv.os_homedir(), 'Open a project before formatting all files')
  M.running = true
  local ok, result = xpcall(function()
    -- Save edits first, including any edits to .clang-format. C/C++ save hooks
    -- are suppressed below so each file sees exactly the same formatter.
    vim.api.nvim_cmd({ cmd = 'wall', bang = opts.bang or false }, {})
    local changes, files = {}, M.files(root)
    for _, path in ipairs(files) do
      local buf = vim.fn.bufnr(path)
      local loaded = buf >= 0 and vim.api.nvim_buf_is_loaded(buf)
      local source
      if loaded then source = source_text(buf) else
        local f = assert(io.open(path, 'rb'))
        source = f:read('*a')
        f:close()
      end
      -- clang-format handles CRLF itself. Neovim buffers contain LF internally.
      local formatted = M.text(path, source)
      if formatted ~= source then
        assert(not loaded or (vim.bo[buf].modifiable and not vim.bo[buf].readonly),
          'Cannot format read-only buffer: ' .. path)
        assert(vim.fn.filewritable(path) == 1, 'Cannot write: ' .. path)
        changes[#changes + 1] = { path = path, buf = buf, loaded = loaded, source = source, text = formatted }
      end
    end
    -- Validate every formatter result before changing any formatted file.
    for _, change in ipairs(changes) do
      local buf = change.buf
      if not change.loaded then
        buf = vim.fn.bufadd(change.path)
        vim.api.nvim_cmd({ cmd = 'call', args = { 'bufload(' .. buf .. ')' }, mods = { noautocmd = true } }, {})
      end
      local current = source_text(buf)
      assert(current == change.source, 'File changed during formatting: ' .. change.path)
      apply(buf, change.text)
      vim.api.nvim_buf_call(buf, function()
        vim.api.nvim_cmd({ cmd = 'write', mods = { noautocmd = true, silent = true } }, {})
      end)
      if not change.loaded then
        vim.api.nvim_buf_delete(buf, { unload = change.buf >= 0 })
      end
    end
    vim.notify(('Formatted %d of %d C/C++ project files: %s'):format(#changes, #files, root))
    return #changes
  end, debug.traceback)
  M.running = false
  if not ok then error(result, 0) end
  return result
end

-- Built-in lowercase Ex commands cannot be replaced with user commands.
-- Rewrite submitted :wa[l[l]] commands, including history and command chains.
function M.rewrite(line)
  local ok, parsed = pcall(vim.api.nvim_parse_cmd, line, {})
  if not ok then return line end
  local head, tail = line, ''
  if parsed.nextcmd and parsed.nextcmd ~= '' then
    head = line:sub(1, #line - #parsed.nextcmd)
    tail = M.rewrite(parsed.nextcmd)
  end
  if parsed.cmd == 'wall' then
    head = head:gsub('wa[l]*(!?)(%s*|?%s*)$', 'FormatProject%1%2')
  end
  return head .. tail
end

function M.setup()
  vim.keymap.set('n', '<leader>cf', function() M.buffer() end, { desc = 'Format file' })
  vim.keymap.set('n', '<leader>cF', function()
    vim.b.cpp_format_on_save = not vim.b.cpp_format_on_save
    vim.notify('C/C++ format on save: ' .. tostring(vim.b.cpp_format_on_save))
  end, { desc = 'Toggle C/C++ format on save (buffer)' })
  vim.api.nvim_create_user_command('FormatProject', M.write_all,
    { bang = true, bar = true, desc = 'Save all buffers and format all project C/C++ files' })
  vim.api.nvim_create_user_command('FormatInfo', function()
    local path = vim.api.nvim_buf_get_name(0)
    vim.notify('Formatter: ' .. M.executable() .. '\n' .. run({ M.executable(), '--version' })
      .. 'Config: ' .. (M.config(path) or 'NONE') .. '\nProject: ' .. require('config.project').root())
  end, { desc = 'Show the C/C++ formatter, version, style file and project root' })
  local group = vim.api.nvim_create_augroup('project-formatting', { clear = true })
  vim.api.nvim_create_autocmd('CmdlineLeavePre', {
    group = group, pattern = ':', callback = function()
      if vim.v.char ~= vim.keycode('<CR>') and vim.v.char ~= vim.keycode('<C-j>') then return end
      local line = vim.fn.getcmdline()
      local rewritten = M.rewrite(line)
      if rewritten ~= line then vim.fn.setcmdline(rewritten) end
    end,
  })
  vim.api.nvim_create_autocmd('CmdwinEnter', {
    group = group, pattern = ':', callback = function(ev)
      vim.keymap.set('n', '<CR>', function()
        vim.api.nvim_set_current_line(M.rewrite(vim.api.nvim_get_current_line()))
        vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'n', false)
      end, { buffer = ev.buf, desc = 'Execute command with project formatting for :wa' })
    end,
  })
  vim.api.nvim_create_autocmd('BufWritePre', {
    group = group, callback = function(ev)
      if not M.running and vim.b[ev.buf].cpp_format_on_save
        and M.is_cpp(vim.api.nvim_buf_get_name(ev.buf)) then M.buffer(ev.buf) end
    end,
  })
end

return M
