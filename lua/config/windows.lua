local M = {}
local editors = {}

local function is_editor(win)
  return win and vim.api.nvim_win_is_valid(win)
    and vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage()
    and vim.api.nvim_win_get_config(win).relative == ''
    and vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ''
    and not vim.wo[win].previewwindow and not vim.wo[win].winfixbuf
end

-- Keep a separate editing destination in each tab page. Tool windows never
-- replace it, and an explicitly focused code split takes precedence.
function M.editor()
  local current = vim.api.nvim_get_current_win()
  if is_editor(current) then return current end
  for _, previous in ipairs(editors[vim.api.nvim_get_current_tabpage()] or {}) do
    if is_editor(previous) then return previous end
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if is_editor(win) then return win end
  end
  -- The user may have closed every code window while leaving tools open.
  vim.cmd('aboveleft new')
  return vim.api.nvim_get_current_win()
end

function M.focus_editor()
  vim.cmd.stopinsert()
  vim.api.nvim_set_current_win(M.editor())
end

function M.open_buffer(buf)
  M.focus_editor()
  vim.api.nvim_set_current_buf(buf)
end

function M.protect_terminal(win)
  if vim.api.nvim_win_is_valid(win)
    and vim.bo[vim.api.nvim_win_get_buf(win)].buftype == 'terminal' then
    vim.wo[win].winfixbuf = true
  end
end

function M.setup()
  local function remember(win)
    if not is_editor(win) then return end
    local tab = vim.api.nvim_get_current_tabpage()
    -- New tool splits briefly contain a copy of a file buffer. Keep the older
    -- destinations too, so that transition cannot erase the real editor.
    local recent = { win }
    for _, previous in ipairs(editors[tab] or {}) do
      if previous ~= win and vim.api.nvim_win_is_valid(previous) then
        recent[#recent + 1] = previous
      end
    end
    editors[tab] = recent
  end
  local group = vim.api.nvim_create_augroup('editing-windows', { clear = true })
  vim.api.nvim_create_autocmd({ 'WinEnter', 'BufWinEnter', 'TermOpen' }, {
    group = group,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      remember(win)
      -- Splitting a terminal briefly duplicates its buffer before the plugin
      -- assigns the new window's buffer. Protect it after that has finished.
      vim.schedule(function() M.protect_terminal(win) end)
    end,
  })
  vim.api.nvim_create_autocmd('TabClosed', {
    group = group,
    callback = function()
      for tab in pairs(editors) do
        if not vim.api.nvim_tabpage_is_valid(tab) then editors[tab] = nil end
      end
    end,
  })
  local current = vim.api.nvim_get_current_win()
  remember(current)
end

return M
