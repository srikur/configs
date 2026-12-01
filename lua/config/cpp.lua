local M = {}
local projects, job, last_root = {}, nil, nil
local test_terminals = {}

local function notify(message, level)
  vim.notify(message, level or vim.log.levels.INFO)
end

function M.root()
  if vim.b.cpp_root then return vim.b.cpp_root end
  local file = vim.api.nvim_buf_get_name(0)
  if vim.bo.buftype ~= '' and last_root then return last_root end
  local start = file ~= '' and vim.fs.dirname(file) or vim.fn.getcwd()
  local git = vim.fs.root(start, '.git')
  local root = git and vim.fn.filereadable(git .. '/CMakeLists.txt') == 1 and git
    or vim.fs.root(start, 'CMakeLists.txt') or git or start
  last_root = root
  return root
end

local function read_json(path)
  local ok, data = pcall(function() return vim.json.decode(table.concat(vim.fn.readfile(path), '\n')) end)
  return ok and type(data) == 'table' and data or nil
end

local function state_path(root)
  return vim.fn.stdpath('state') .. '/cpp/' .. vim.fn.sha256(root) .. '.json'
end

local function settings(root)
  if not projects[root] then
    projects[root] = vim.tbl_extend('force', { build_dir = root .. '/build', args = {}, cwd = root },
      read_json(state_path(root)) or {})
  end
  return projects[root]
end

local function save(root)
  local ok, err = pcall(function()
    local path = state_path(root)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    vim.fn.writefile({ vim.json.encode(settings(root)) }, path)
  end)
  if not ok then notify('Could not save C++ launch settings: ' .. tostring(err), vim.log.levels.WARN) end
end

local function absolute(path, root)
  path = vim.fn.expand(path)
  return vim.fs.normalize(path:sub(1, 1) == '/' and path or root .. '/' .. path)
end

-- One build/configure/test at a time; a failed or cancelled build never launches.
local function task(argv, root, on_success)
  if job then return notify('A C++ task is running; use :CppStop first', vim.log.levels.WARN) end
  if vim.fn.executable(argv[1]) ~= 1 then
    return notify('Executable not found: ' .. argv[1], vim.log.levels.ERROR)
  end
  local saved, save_error = pcall(vim.cmd, 'wall')
  if not saved then return notify(tostring(save_error), vim.log.levels.ERROR) end
  local active = { stopped = false }
  local title, efm = table.concat(argv, ' '), vim.o.errorformat
  job = active
  notify('Started: ' .. title)
  local ok, process = pcall(vim.system, argv, { cwd = root, text = true }, function(result)
    vim.schedule(function()
      job = nil
      local lines = { 'Entering directory `' .. root .. "'" }
      vim.list_extend(lines, vim.split((result.stdout or '') .. '\n' .. (result.stderr or ''), '\n'))
      vim.fn.setqflist({}, ' ', { title = title, lines = lines, efm = "%DEntering directory `%f'," .. efm })
      if active.stopped then
        notify('C++ task stopped')
      elseif result.code ~= 0 then
        vim.cmd('botright copen')
        notify('C++ task failed (exit ' .. result.code .. ')', vim.log.levels.ERROR)
      else
        notify('Finished: ' .. title)
        if on_success then on_success() end
      end
    end)
  end)
  if ok then active.process = process else job = nil; notify(tostring(process), vim.log.levels.ERROR) end
end

-- Compile the project's scratch file, including when invoked from a header or
-- its previous build terminal. Never send compiler commands into a user's shell.
function M.build_test()
  if job then return notify('A C++ task is running; use :CppStop first', vim.log.levels.WARN) end
  local root = M.root()
  root = vim.uv.fs_realpath(root) or root
  local file = root .. '/test.cpp'
  if vim.fn.filereadable(file) == 0 and vim.fn.bufnr(file) < 0 then
    return notify('No test.cpp in project root: ' .. root, vim.log.levels.WARN)
  end
  local compiler = vim.fn.exepath('g++-16')
  if compiler == '' then return notify('Executable not found: g++-16', vim.log.levels.ERROR) end
  local saved, save_error = pcall(require('config.format').write_all, { root = root })
  if not saved then return notify(tostring(save_error), vim.log.levels.ERROR) end
  if vim.fn.filereadable(file) == 0 then
    return notify('Save test.cpp before compiling: ' .. file, vim.log.levels.ERROR)
  end

  local argv = { compiler, '-std=c++26', '-freflection', '-fmodules', '-Iinclude',
    '-Wall', '-Werror', '-Wextra', '-Wpedantic', 'test.cpp', '-o', 'test.out' }
  local active = { stopped = false }
  job = active
  local ok, err = pcall(function()
    local terms = require('toggleterm.terminal')
    local previous = test_terminals[root]
    local id
    if previous then
      -- ToggleTerm unregisters exited jobs; another shell may now own that ID.
      local registered = terms.get(previous.id, true)
      if not registered or registered == previous then id = previous.id end
      if previous:is_open() then previous:close() end
      if registered == previous then previous:shutdown()
      elseif previous.bufnr and vim.api.nvim_buf_is_valid(previous.bufnr) then
        vim.api.nvim_buf_delete(previous.bufnr, { force = true })
      end
    end
    local term = terms.Terminal:new({
      count = id, dir = root, direction = 'horizontal', close_on_exit = false,
      display_name = vim.fs.basename(root) .. ' test',
      cmd = 'exec ' .. table.concat(vim.tbl_map(vim.fn.shellescape, argv), ' '),
      on_create = function(t) vim.b[t.bufnr].cpp_root = root end,
      on_exit = function(_, _, code)
        vim.schedule(function()
          if job ~= active then return end
          job = nil
          if active.stopped then notify('C++ task stopped')
          elseif code == 0 then notify('Compiled: ' .. root .. '/test.out')
          else notify('test.cpp compile failed (exit ' .. tostring(code) .. ')', vim.log.levels.ERROR) end
        end)
      end,
    })
    test_terminals[root] = term
    term:open()
    assert(term.job_id and term.job_id > 0, 'Could not start the test.cpp compiler terminal')
    active.stop = function() vim.fn.jobstop(term.job_id) end
  end)
  if not ok then job = nil; notify(tostring(err), vim.log.levels.ERROR) end
end

local function request_model(build)
  local dir = build .. '/.cmake/api/v1/query/client-nvim'
  local ok, err = pcall(function()
    vim.fn.mkdir(dir, 'p')
    if vim.fn.filereadable(dir .. '/codemodel-v2') == 0 then vim.fn.writefile({}, dir .. '/codemodel-v2') end
  end)
  if not ok then notify('Cannot request CMake targets: ' .. tostring(err), vim.log.levels.ERROR) end
  return ok
end

-- CMake's File API handles subdirectories, custom output names, and multi-config
-- generators without guessing which files in the build directory are programs.
local function targets(root)
  local build = settings(root).build_dir
  local reply = build .. '/.cmake/api/v1/reply/'
  local indexes = vim.fn.glob(reply .. 'index-*.json', false, true)
  table.sort(indexes)
  local index = indexes[#indexes] and read_json(indexes[#indexes])
  local ref = index and index.reply and index.reply['client-nvim']
  ref = ref and ref['codemodel-v2']
  local model = ref and ref.jsonFile and read_json(reply .. ref.jsonFile)
  if not model then return nil end
  local found = {}
  for _, config in ipairs(model.configurations or {}) do
    for _, entry in ipairs(config.targets or {}) do
      local target = read_json(reply .. entry.jsonFile)
      if target and target.type == 'EXECUTABLE' and target.artifacts and target.artifacts[1] then
        found[#found + 1] = {
          name = target.name, config = config.name,
          program = absolute(target.artifacts[1].path, model.paths.build),
        }
      end
    end
  end
  table.sort(found, function(a, b)
    if a.config ~= b.config then
      if a.config == 'Debug' then return true end
      if b.config == 'Debug' then return false end
      return a.config < b.config
    end
    return a.name < b.name
  end)
  return found
end

local function with_targets(root, callback)
  local build = settings(root).build_dir
  if vim.fn.filereadable(build .. '/CMakeCache.txt') == 0 then
    return notify('Run :CppConfigure first, or select an existing build with :CppBuildDir', vim.log.levels.WARN)
  end
  if not request_model(build) then return end
  local function finish()
    local items = targets(root)
    if not items then return notify('CMake did not provide target metadata; run :CppConfigure', vim.log.levels.ERROR) end
    if #items == 0 then return notify('No executable CMake targets found', vim.log.levels.WARN) end
    callback(items)
  end
  if targets(root) then finish()
  else task({ 'cmake', '-S', root, '-B', build }, root, finish) end
end

local function choose(root, reuse, callback)
  with_targets(root, function(items)
    local state = settings(root)
    if reuse then
      for _, item in ipairs(items) do
        if item.name == state.target and item.config == state.config then return callback(item) end
      end
    end
    vim.ui.select(items, {
      prompt = 'CMake executable target:',
      format_item = function(item)
        return item.name .. (item.config ~= '' and (' [' .. item.config .. ']') or '')
          .. (item.name == state.target and item.config == state.config and ' (selected)' or '')
      end,
    }, function(item)
      if not item then return end
      state.target, state.config = item.name, item.config
      save(root)
      callback(item)
    end)
  end)
end

local function build_command(root, names, config)
  local state = settings(root)
  local argv = { 'cmake', '--build', state.build_dir, '--parallel' }
  config = config or state.config or 'Debug'
  if config ~= '' then vim.list_extend(argv, { '--config', config }) end
  if names and #names > 0 then
    table.insert(argv, '--target')
    vim.list_extend(argv, names)
  end
  return argv
end

-- Manual fallback remains available for standalone files and non-CMake projects.
function M.program()
  local root = M.root()
  local state = settings(root)
  local path = vim.fn.input({ prompt = 'Executable: ', default = state.program or state.build_dir .. '/', completion = 'file' })
  if path == '' then return end
  path = absolute(path, root)
  if vim.fn.isdirectory(path) == 1 or vim.fn.executable(path) ~= 1 then
    return notify('Not an executable file: ' .. path, vim.log.levels.ERROR)
  end
  state.program = path
  save(root)
  return path
end

local function start(action, root, program)
  local state = settings(root)
  if vim.fn.isdirectory(state.cwd) ~= 1 then return notify('Launch directory does not exist: ' .. state.cwd, vim.log.levels.ERROR) end
  if vim.fn.isdirectory(program) == 1 or vim.fn.executable(program) ~= 1 then
    return notify('Built executable not found: ' .. program, vim.log.levels.ERROR)
  end
  state.last_action = action
  save(root)
  if action == 'debug' then
    require('dap').run({ name = 'C++: ' .. (state.target or vim.fs.basename(program)),
      type = 'codelldb', request = 'launch', program = program,
      cwd = state.cwd, args = vim.deepcopy(state.args), stopOnEntry = false })
  else
    vim.cmd('botright 15new')
    vim.b.cpp_root = root
    local argv = { program }
    vim.list_extend(argv, state.args)
    vim.fn.jobstart(argv, { term = true, cwd = state.cwd })
    vim.cmd('startinsert')
  end
end

function M.launch(action, reuse)
  if job then return notify('A C++ task is running; use :CppStop first', vim.log.levels.WARN) end
  local root = M.root()
  if vim.fn.filereadable(root .. '/CMakeLists.txt') == 0 then
    local program = reuse and settings(root).program or M.program()
    if program then start(action, root, program) end
    return
  end
  choose(root, reuse, function(item)
    task(build_command(root, { item.name }, item.config), root, function()
      -- Building can regenerate CMake files and change the executable's path.
      for _, current in ipairs(targets(root) or {}) do
        if current.name == item.name and current.config == item.config then
          return start(action, root, current.program)
        end
      end
      notify('Selected target disappeared; select another with :CppTarget', vim.log.levels.WARN)
    end)
  end)
end

local function input(opts, prompt, default, complete, callback)
  if opts.args ~= '' then return callback(opts.args) end
  vim.ui.input({ prompt = prompt, default = default, completion = complete }, function(value)
    if value and value ~= '' then callback(value) end
  end)
end

function M.setup()
  local command = vim.api.nvim_create_user_command
  command('CppConfigure', function(opts)
    local root = M.root()
    if vim.fn.filereadable(root .. '/CMakeLists.txt') == 0 then
      return notify('No CMakeLists.txt found', vim.log.levels.WARN)
    end
    for _, arg in ipairs(opts.fargs) do
      if arg:match('^%-[BS]') or arg:match('^%-%-preset') then
        return notify('Use :CppBuildDir to select the build directory; configure from the source project', vim.log.levels.WARN)
      end
    end
    local build = settings(root).build_dir
    if not request_model(build) then return end
    local argv = { 'cmake', '-S', root, '-B', build, '-DCMAKE_EXPORT_COMPILE_COMMANDS=ON' }
    -- Preserve the compiler, toolchain, and build type of existing configurations.
    if vim.fn.filereadable(build .. '/CMakeCache.txt') == 0 then table.insert(argv, '-DCMAKE_BUILD_TYPE=Debug') end
    vim.list_extend(argv, opts.fargs)
    task(argv, root)
  end, { nargs = '*', desc = 'Configure CMake and discover targets' })

  command('CppBuild', function(opts)
    local root = M.root()
    if vim.fn.filereadable(settings(root).build_dir .. '/CMakeCache.txt') == 0 then
      return notify('Run :CppConfigure first, or use :CppBuildFile', vim.log.levels.WARN)
    end
    task(build_command(root, opts.fargs), root)
  end, { nargs = '*', desc = 'Build CMake project (optional target names)' })

  command('CppBuildFile', function()
    local file, root = vim.api.nvim_buf_get_name(0), M.root()
    if vim.bo.filetype ~= 'cpp' or file == '' then return notify('Open a named C++ source file first', vim.log.levels.WARN) end
    local dir = vim.fn.stdpath('cache') .. '/cpp/' .. vim.fn.sha256(file):sub(1, 16)
    vim.fn.mkdir(dir, 'p')
    local program = dir .. '/' .. vim.fn.fnamemodify(file, ':t:r')
    local compiler = vim.fn.executable('g++-16') == 1 and 'g++-16' or 'clang++'
    task({ compiler, '-std=c++26', '-g', '-O0', '-Wall', '-Wextra', '-fdiagnostics-color=never', file, '-o', program }, root, function()
      settings(root).program = program
      save(root)
    end)
  end, { desc = 'Build current standalone C++ file' })

  command('CppTest', function(opts)
    local root = M.root()
    local state = settings(root)
    local argv = { 'ctest', '--test-dir', state.build_dir, '--output-on-failure', '--no-tests=error' }
    if state.config and state.config ~= '' then vim.list_extend(argv, { '-C', state.config })
    else vim.list_extend(argv, { '-C', 'Debug' }) end
    vim.list_extend(argv, opts.fargs)
    task(argv, root)
  end, { nargs = '*', desc = 'Run CTest (extra arguments allowed)' })

  command('CppBuildTest', M.build_test, { desc = 'Save/format project and compile root test.cpp in a terminal' })
  command('CppStop', function()
    if job then
      job.stopped = true
      if job.stop then job.stop() else job.process:kill(15) end
    end
  end, { desc = 'Stop the active C++ task' })
  command('CppTarget', function()
    local root = M.root()
    choose(root, false, function(item) notify('Selected CMake target: ' .. item.name) end)
  end, { desc = 'Select CMake executable and configuration' })
  command('CppRun', function(opts) M.launch('run', opts.bang) end, { bang = true, desc = 'Build and run target (! repeats selection)' })
  command('CppDebug', function(opts) M.launch('debug', opts.bang) end, { bang = true, desc = 'Build and debug target (! repeats selection)' })
  command('CppRepeat', function()
    local action = settings(M.root()).last_action
    if not action then return notify('Run :CppRun or :CppDebug first', vim.log.levels.WARN) end
    M.launch(action, true)
  end, { desc = 'Rebuild and repeat last run/debug action' })

  command('CppArgs', function(opts)
    local root = M.root()
    local state = settings(root)
    input(opts, 'Program arguments (JSON array): ', vim.json.encode(state.args), nil, function(value)
      local ok, args = pcall(vim.json.decode, value)
      if not ok or type(args) ~= 'table' or not vim.islist(args) then
        return notify('Arguments must be a JSON array, e.g. ["--flag", "two words"]', vim.log.levels.ERROR)
      end
      for _, arg in ipairs(args) do
        if type(arg) ~= 'string' then return notify('Every argument must be a string', vim.log.levels.ERROR) end
      end
      state.args = args
      save(root)
    end)
  end, { nargs = '*', desc = 'Set remembered program arguments as a JSON array ([] clears)' })

  for name, field in pairs({ CppCwd = 'cwd', CppBuildDir = 'build_dir' }) do
    command(name, function(opts)
      if job then return notify('Stop the active C++ task before changing directories', vim.log.levels.WARN) end
      local root = M.root()
      local state = settings(root)
      input(opts, name .. ': ', state[field], 'dir', function(value)
        local path = absolute(value, root)
        if field == 'cwd' and vim.fn.isdirectory(path) == 0 then
          return notify('Directory does not exist: ' .. path, vim.log.levels.ERROR)
        end
        state[field] = path
        if field == 'build_dir' then state.target, state.config = nil, nil end
        save(root)
      end)
    end, { nargs = '*', complete = 'dir', desc = 'Set project ' .. field })
  end

  for key, cmd in pairs({ c = 'CppConfigure', b = 'CppBuild', f = 'CppBuildFile', t = 'CppTest', x = 'CppBuildTest',
    r = 'CppRun', R = 'CppRun!', d = 'CppDebug', D = 'CppDebug!', p = 'CppTarget',
    a = 'CppArgs', w = 'CppCwd', B = 'CppBuildDir', ['.'] = 'CppRepeat', s = 'CppStop' }) do
    vim.keymap.set('n', '<leader>m' .. key, '<cmd>' .. cmd .. '<CR>', { desc = cmd })
  end
  vim.keymap.set('n', '<leader>mq', '<cmd>copen<CR>', { desc = 'Build output / quickfix' })
  vim.keymap.set('n', ']q', '<cmd>cnext<CR>', { desc = 'Next quickfix item' })
  vim.keymap.set('n', '[q', '<cmd>cprevious<CR>', { desc = 'Previous quickfix item' })
end

return M
