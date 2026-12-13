local M = {}

-- GitHb URL for current file / selection

local function selection_type()
  local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
  if mode == 'v' or mode == 's' then return 'character' end
  if mode == 'V' or mode == 'S' then return 'line' end
end

local function visual_line_suffix(prefix, end_prefix)
  local range = { vim.fn.line('.'), vim.fn.line('v') }
  table.sort(range)

  if range[1] == range[2] then
    return ('%s%d'):format(prefix, range[1])
  else
    return ('%s%d-%s%d'):format(prefix, range[1], end_prefix, range[2])
  end
end

local function visual_character_range(encoding)
  local region = vim.fn.getregionpos(vim.fn.getpos('v'), vim.fn.getpos('.'), {
    bounds = true,
    eol = true,
  })
  if #region == 0 then return end
  local first, last = unpack(region[1])
  local first_line, last_line = vim.fn.getline(first[2]), vim.fn.getline(last[2])
  return {
    first_line = first[2],
    first_col = vim.str_utfindex(first_line, encoding, math.min(first[3] - 1, #first_line)) + 1,
    last_line = last[2],
    last_col = vim.str_utfindex(last_line, encoding, math.min(last[3], #last_line)),
  }
end

function M.visual_path_suffix()
  local selection = selection_type()
  if selection == 'line' then return visual_line_suffix(':', '') end
  if selection ~= 'character' then return '' end

  local range = visual_character_range('utf-32')
  if not range then return '' end
  local start = (':%d:%d'):format(range.first_line, range.first_col)
  local last_col = math.max(1, range.last_col)
  if range.first_line ~= range.last_line then
    return ('%s-%d:%d'):format(start, range.last_line, last_col)
  end
  if range.first_col == last_col then return start end
  return ('%s-%d'):format(start, last_col)
end

local function github_character_suffix()
  local range = visual_character_range('utf-16')
  if not range then return '' end
  -- GitHub uses one-based UTF-16 columns and an exclusive end.
  return ('#L%dC%d-L%dC%d'):format(range.first_line, range.first_col, range.last_line, range.last_col + 1)
end

local function github_url_impl()
  local file = vim.api.nvim_buf_get_name(0)
  if file == '' then error('Current buffer has no file path') end
  local git_root = vim.fs.root(0, '.git')
  if not git_root then error('Not in a Git repository') end
  local path = vim.fs.relpath(git_root, file)
  if not path then error('Current file is outside the Git repository') end

  local function git(...)
    local args = {...}
    local result = vim.system(vim.list_extend({ 'git', '-C', git_root }, args), { text = true }):wait()
    if result.code ~= 0 then
      error(('Git: %s: %s'):format(args[1], result.stderr))
    end
    return (result.stdout:gsub('%s+$', ''))
  end

  local selection = selection_type()
  local fragment = ''
  if selection == 'line' then
    fragment = visual_line_suffix('#L', 'L')
  elseif selection == 'character' then
    fragment = github_character_suffix()
  end

  local branch = git('branch', '--show-current')
  local ref = branch
  if branch == '' or selection then
    ref = git('rev-parse', 'HEAD')
  end

  local remote = ''
  if branch ~= '' then
    remote = git('config', '--default', '', '--get', ('branch.%s.remote'):format(branch))
  end
  if remote == '' or remote == '.' then
    local remotes = vim.split(git('remote'), '\n', { trimempty = true })
    if vim.list_contains(remotes, 'origin') then
      remote = 'origin'
    elseif #remotes == 1 then
      remote = remotes[1]
    else
      error('Could not determine which Git remote to use')
    end
  end

  local base_url = git('remote', 'get-url', remote)
    :gsub('^git@github%.com:', 'https://github.com/')
    :gsub('^ssh://git@github%.com/', 'https://github.com/')
    :gsub('%.git$', '')

  return ('%s/blob/%s/%s%s'):format(base_url, vim.uri.encode(ref), vim.uri.encode(path), fragment)
end

function M.github_url()
  local ok, result = pcall(github_url_impl)
  if ok then
    return result
  else
    vim.notify(result, vim.log.levels.WARN)
  end
end

-- Switch between related source / header / test files.

function M.switch_related_file()
  local file = vim.api.nvim_buf_get_name(0)
  local basename = vim.fs.basename(file)
  local function warn_no_alternate()
    local name = basename ~= '' and basename or 'unnamed buffer'
    vim.notify(('No alternate file found for %s'):format(name), vim.log.levels.WARN)
  end

  local stem, ext = basename:match('(.+)%.(%w+)$')
  if not stem then return warn_no_alternate() end

  local c_source_exts = { 'c', 'cc', 'cpp', 'cxx' }
  local c_header_exts = { 'h', 'hpp' }
  local candidates
  if ext == 'go' then
    if stem:sub(-5) == '_test' then
      candidates = { stem:sub(1, -6) .. '.go' }
    else
      candidates = { stem .. '_test.go' }
    end
  elseif vim.list_contains(c_header_exts, ext) then
    candidates = { stem .. '.cpp', stem .. '.cxx', stem .. '.cc', stem .. '.c' }
  elseif vim.list_contains(c_source_exts, ext) then
    candidates = { stem .. '.h', stem .. '.hpp' }
  else
    return warn_no_alternate()
  end

  local basenames = {}
  for _, candidate in ipairs(candidates) do basenames[candidate] = true end

  local loaded = {}
  for _, buf in ipairs(vim.fn.getbufinfo({ bufloaded = 1 })) do
    if basenames[vim.fs.basename(buf.name)] then
      loaded[buf.name] = buf.bufnr
    end
  end

  local dir = vim.fs.dirname(file)
  for _, candidate in ipairs(candidates) do
    local path = vim.fs.joinpath(dir, candidate)
    if loaded[path] then
      vim.api.nvim_set_current_buf(loaded[path])
      return
    end
    local stat = vim.uv.fs_stat(path)
    if stat and stat.type == 'file' then
      vim.cmd.edit { args = { path }, magic = { file = false } }
      return
    end
  end

  -- C and C++ projects may keep headers and sources in separate directories.
  if ext == 'go' then return warn_no_alternate() end
  local root = vim.fs.root(file, '.git')
  if not root then return warn_no_alternate() end

  local related_buf
  for path, bufnr in pairs(loaded) do
    if vim.fs.root(path, '.git') == root then
      if related_buf then
        vim.notify(('Multiple alternate files found for %s'):format(basename), vim.log.levels.WARN)
        return
      end
      related_buf = bufnr
    end
  end
  if related_buf then
    vim.api.nvim_set_current_buf(related_buf)
  else
    warn_no_alternate()
  end
end

-- Detect if cursor is outside a comment

function M.is_cursor_outside_comment()
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  row = row - 1      -- convert row from 1-based to 0-based; column is already 0-based
  if vim.api.nvim_get_mode().mode:sub(1, 1) == 'i' then
    col = col - 1    -- adjust column in insert mode
  end
  local ok, node = pcall(vim.treesitter.get_node, { pos = { row, col } })
  return not (ok and node and
    vim.list_contains(
      { 'comment', 'line_comment', 'block_comment', 'comment_content' }, node:type()))
end

return M

-- vim: ts=2 sts=2 sw=2 et tw=100
