local M = {}

-- Normalize C++26 annotation lists after clang-format, including its spelling
-- [[ = A, = B ]]. Track nested expressions so their assignments keep normal
-- spacing, and skip literal/comment contents entirely.
function M.normalize(source)
  local pieces, start, i = {}, 1, 1
  local scopes = {}
  local closing = { ['('] = ')', ['['] = ']', ['{'] = '}' }
  local enabled = true
  local function remove(first, last)
    if first <= last then
      pieces[#pieces + 1] = source:sub(start, first - 1)
      start = last + 1
    end
  end
  local function comment(last)
    local text = vim.trim(source:sub(i + 2, last):gsub('%*/$', ''))
    if text == 'clang-format off' or text:match('^clang%-format off:') then enabled = false end
    if text == 'clang-format on' or text:match('^clang%-format on:') then enabled = true end
    i = last + 1
  end
  while i <= #source do
    local c, pair = source:sub(i, i), source:sub(i, i + 1)
    local scope = scopes[#scopes]
    local annotation_entry = scope and scope.close == ']]' and scope.entry
    if scope and scope.close == ']]' and not c:match('%s') and pair ~= '//' and pair ~= '/*' then
      -- Only an '=' at the beginning of a list entry introduces an annotation.
      scope.entry = c == ','
    end
    if pair == '//' then
      local newline = source:find('\n', i + 2, true)
      -- A backslash-newline continues a C++ line comment.
      while newline and source:sub(i, newline - 1):match('\\[ \t]*\r?$') do
        newline = source:find('\n', newline + 1, true)
      end
      comment(newline and newline - 1 or #source)
    elseif pair == '/*' then
      local close = source:find('*/', i + 2, true)
      comment(close and close + 1 or #source)
    elseif c:match('[%a_]') then
      local _, last = source:find('[%w_]+', i)
      local word = source:sub(i, last)
      i = last + 1
      if (word == 'R' or word == 'u8R' or word == 'uR' or word == 'UR' or word == 'LR')
        and source:sub(i, i) == '"' then
        local first, opening, delimiter = source:find('"([^%s%(%)\\]*)%(', i)
        if first == i and #delimiter <= 16 then
          local _, close = source:find(')' .. delimiter .. '"', opening + 1, true)
          i = close and close + 1 or #source + 1
        end
      end
    elseif c:match('%d') or (c == '.' and source:sub(i + 1, i + 1):match('%d')) then
      -- Apostrophes in numeric literals are digit separators, not quotes.
      local _, last = source:find("[%w_%.']+", i)
      i = last + 1
    elseif c == '"' or c == "'" then
      local quote = c
      i = i + 1
      while i <= #source do
        c = source:sub(i, i)
        if c == '\\' then
          i = i + (source:sub(i + 1, i + 2) == '\r\n' and 3 or 2)
        elseif c == quote then
          i = i + 1
          break
        else
          i = i + 1
        end
      end
    elseif pair == '[[' then
      scopes[#scopes + 1] = { close = ']]', entry = true, after_open = i + 2 }
      i = i + 2
    elseif pair == ']]' and scope and scope.close == ']]' then
      if enabled and scope.annotated then
        local first = i
        while first > start and source:sub(first - 1, first - 1):match('[ \t]') do first = first - 1 end
        -- Keep indentation when the closing brackets are on their own line.
        if not source:sub(first - 1, first - 1):match('[\r\n]') then remove(first, i - 1) end
      end
      scopes[#scopes] = nil
      i = i + 2
    elseif c == '=' and annotation_entry then
      scope.annotated = true
      if enabled then
        if source:sub(scope.after_open, i - 1):match('^[ \t]+$') then remove(scope.after_open, i - 1) end
        local first, last = source:find('[ \t]+', i + 1)
        if first == i + 1 then remove(first, last); i = last end
      end
      i = i + 1
    elseif closing[c] and scope then
      scopes[#scopes + 1] = { close = closing[c] }
      i = i + 1
    elseif scope and scope.close == c then
      scopes[#scopes] = nil
      i = i + 1
    else
      i = i + 1
    end
  end
  if #pieces == 0 then return source end
  pieces[#pieces + 1] = source:sub(start)
  return table.concat(pieces)
end

return M
