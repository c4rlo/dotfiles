local M = {}

-- Format the current characterwise or linewise selection as a filepath suffix or GitHub fragment.
-- Characters on line 23: :23:5-10 or #L23C5-L23C11.
-- Whole lines 23 through 25: :23-25 or #L23-L25.
-- Return an empty string for other modes, including blockwise selections.
local function selection_suffix(format)
  local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
  local linewise = mode == 'V' or mode == 'S'
  if not linewise and mode ~= 'v' and mode ~= 's' then return '' end

  -- Get the outer bounds in document order, even for a backwards selection.
  local region = vim.fn.getregionpos(vim.fn.getpos('v'), vim.fn.getpos('.'), {
    type = linewise and 'V' or 'v',
    bounds = true,
    eol = true,
  })
  if #region == 0 then return '' end
  local first, last = unpack(region[1])
  local first_row, last_row = first[2], last[2]

  local github = format == 'github'
  local single_line = first_row == last_row
  if linewise then
    local start = (github and '#L' or ':') .. first_row
    if single_line then return start end
    return ('%s-%s%d'):format(start, github and 'L' or '', last_row)
  end

  -- GitHub counts UTF-16 code units. Copied paths count Unicode code points.
  local encoding = github and 'utf-16' or 'utf-32'
  local first_line = vim.fn.getline(first_row)
  local last_line = vim.fn.getline(last_row)
  -- Convert one-based byte columns to offsets. The last byte is included,
  -- so its column already gives the offset immediately after it.
  local first_col = vim.str_utfindex(first_line, encoding, math.min(first[3] - 1, #first_line)) + 1
  local last_col = vim.str_utfindex(last_line, encoding, math.min(last[3], #last_line))
  if github then
    -- Express the end offset as a one-based exclusive column.
    return ('#L%dC%d-L%dC%d'):format(first_row, first_col, last_row, last_col + 1)
  end

  local start = (':%d:%d'):format(first_row, first_col)
  -- Use column 1 when the selection ends on an empty line.
  last_col = math.max(1, last_col)
  if not single_line then
    return ('%s-%d:%d'):format(start, last_row, last_col)
  end
  if first_col == last_col then return start end
  return ('%s-%d'):format(start, last_col)
end

function M.visual_path_suffix()
  return selection_suffix('path')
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

  local fragment = selection_suffix('github')

  local branch = git('branch', '--show-current')
  local ref = branch
  if branch == '' or fragment ~= '' then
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

-- GitHub URL for current file / selection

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
