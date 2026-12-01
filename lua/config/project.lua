local M = {}

-- Prefer the repository so searches include sibling crates/packages.
-- Tool windows use cwd instead of treating their buffer names as file paths.
function M.root()
  local file = vim.api.nvim_buf_get_name(0)
  local start = vim.bo.buftype == '' and file ~= '' and vim.fs.dirname(file) or vim.fn.getcwd()
  return vim.fs.root(start, '.git')
    or vim.fs.root(start, { 'CMakeLists.txt', 'Cargo.toml', 'pyproject.toml', 'package.json', '.clang-format', '_clang-format' })
    or start
end

-- Grug-far's Paths field separates paths with spaces and accepts backslash escapes.
function M.search_path()
  return (M.root():gsub(' ', '\\ '))
end

return M
