local M = {}

function M.display_name(term)
  if type(term.display_name) == 'string' and term.display_name ~= '' then return term.display_name end
  local name = term.name or term.cmd
  if (type(name) ~= 'string' or name == '') and term.bufnr and vim.api.nvim_buf_is_valid(term.bufnr) then
    -- Restored terminal buffers retain their command in term://...//pid:cmd.
    name = vim.api.nvim_buf_get_name(term.bufnr):match('^term://.-//%d+:(.*)$')
  end
  return (type(name) == 'string' and name:match('^[^;]+')) or 'Terminal'
end

function M.toggle(id)
  local terms = require('toggleterm.terminal')
  local focused = terms.get_focused_id()
  id = id or focused or (terms.get_last_focused() or {}).id or 1
  local term = terms.get(id)
  if not term then
    term = terms.Terminal:new({ count = id, dir = require('config.project').root(),
      direction = 'horizontal', display_name = 'Shell' })
  end
  term:toggle()
end

function M.new()
  local term = require('toggleterm.terminal').Terminal:new({
    dir = require('config.project').root(), direction = 'horizontal', display_name = 'Shell',
  })
  term:open()
  return term
end

function M.restore_mode(term, mode)
  local modes = require('toggleterm.terminal').mode
  local command
  if mode == modes.INSERT or (mode == modes.UNSUPPORTED and require('toggleterm.config').get('start_in_insert')) then
    command = 'startinsert'
  elseif mode == modes.NORMAL then
    command = 'stopinsert'
  else
    return
  end
  local win, buf = term.window, term.bufnr
  vim.schedule(function()
    -- ToggleTerm restores modes after BufEnter. Focus can already be back in
    -- an editor or picker by then; never change that destination's input mode.
    if vim.api.nvim_get_current_win() == win and vim.api.nvim_get_current_buf() == buf then
      vim.cmd(command)
    end
  end)
end

function M.scroll_bottom(term)
  local win, buf = term.window, term.bufnr
  if not win or not buf or not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_loaded(buf)
      or vim.api.nvim_win_get_buf(win) ~= buf then return end
  local mode = vim.api.nvim_get_mode().mode
  if mode == 'n' or mode == 'nt' then
    -- Running :normal! G inside nvim_buf_call temporarily enters Terminal-Normal
    -- mode. Output arriving while which-key waits for input cancels its menu.
    -- Move this window's cursor directly without touching focus or input mode.
    vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
  end
end

function M.setup_tools()
  -- ToggleTerm's restored terminal objects can have neither name field. Its
  -- stock label method splits nil, crashing both TermSelect and the rename
  -- picker. Keep the compatibility fix here so plugin updates don't erase it.
  local Terminal = require('toggleterm.terminal').Terminal
  Terminal._display_name = M.display_name
  Terminal.set_mode = M.restore_mode
  Terminal.scroll_bottom = M.scroll_bottom
  vim.keymap.set({ 'n', 't', 'i' }, '<C-\\>', function() M.toggle() end, { desc = 'Toggle terminal tool window' })
  vim.keymap.set({ 'n', 't', 'i' }, '<M-F12>', function() M.toggle() end, { desc = 'Toggle terminal (CLion)' })
  for id = 1, 3 do
    vim.keymap.set('n', '<leader>t' .. id, function() M.toggle(id) end, { desc = 'Terminal ' .. id })
  end
  vim.keymap.set('n', '<leader>tn', M.new, { desc = 'New project terminal' })
  vim.keymap.set('n', '<leader>ts', '<cmd>TermSelect<CR>', { desc = 'Choose terminal' })
  vim.keymap.set('n', '<leader>tr', '<cmd>ToggleTermSetName<CR>', { desc = 'Rename terminal' })
end

function M.clear()
  local buf = vim.api.nvim_get_current_buf()
  if vim.bo[buf].buftype ~= 'terminal' then return end
  local channel = vim.bo[buf].channel
  local info = vim.api.nvim_get_chan_info(channel)
  -- Write to the PTY's output side, not the shell's input. ED(2) clears the
  -- screen, CUP homes the cursor, and ED(3) deletes *all* saved scrollback.
  local clear = '\27[2J\27[H\27[3J'
  if info.internal and info.mode == 'terminal' then
    vim.api.nvim_chan_send(channel, clear)
    return
  end
  if not info.pty or info.pty == '' or (info.exitcode and info.exitcode ~= -1) then
    vim.notify('This terminal no longer has a running PTY to clear.', vim.log.levels.WARN)
    return
  end
  local fd, err = vim.uv.fs_open(info.pty, 'r+', 0)
  if not fd then
    vim.notify('Could not clear terminal: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end
  local written
  written, err = vim.uv.fs_write(fd, clear, -1)
  vim.uv.fs_close(fd)
  if not written then
    vim.notify('Could not clear terminal: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end
  -- Ask the shell/application to redraw, retaining its current input line.
  -- No command is submitted and the shell's command history stays intact.
  vim.api.nvim_chan_send(channel, '\12')
end

function M.setup()
  vim.api.nvim_create_autocmd('TermOpen', {
    group = vim.api.nvim_create_augroup('terminal-shortcuts', { clear = true }),
    callback = function(event)
      vim.bo[event.buf].scrollback = 100000
      vim.wo.number = false
      vim.wo.relativenumber = false
      vim.wo.signcolumn = 'no'
      vim.wo.cursorline = false
      vim.wo.list = false
      vim.keymap.set('t', '<C-l>', M.clear, { buffer = event.buf, desc = 'Clear terminal screen and scrollback' })
      vim.keymap.set({ 'n', 't' }, '<D-k>', M.clear,
        { buffer = event.buf, desc = 'Clear terminal screen and scrollback' })
      vim.keymap.set('n', '<leader>tc', M.clear,
        { buffer = event.buf, desc = 'Clear terminal screen and scrollback' })
    end,
  })
end

return M
