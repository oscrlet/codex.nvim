local M = {}
local api, uv = vim.api, vim.uv
local max_blob_size = 8 * 1024 * 1024

local function git(root, args, input)
  if vim.fn.executable("git") == 0 then return nil end
  local cmd = vim.list_extend({ "git", "-C", root }, args)
  local ok, response = pcall(function()
    return vim.system(cmd, { stdin = input }):wait(1500)
  end)
  if ok and response.code == 0 then return response.stdout or "" end
end

local function read_local(root, relative, expected)
  if not relative then return nil end
  local path = uv.fs_realpath(vim.fs.joinpath(root, relative))
  if not path or not vim.fs.relpath(root, path) then return nil end
  local stat = uv.fs_stat(path)
  if not stat or stat.type ~= "file" or stat.size > max_blob_size then return nil end
  local fd = uv.fs_open(path, "r", 0)
  if not fd then return nil end
  local bytes = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  if not bytes then return nil end
  local hash = git(root, { "hash-object", "--stdin" }, bytes)
  if hash and vim.startswith(vim.trim(hash), expected) then return bytes end
end

local function read_side(root, expected, relative)
  if type(expected) ~= "string" or not expected:match("^%x+$") then return nil end
  if expected:match("^0+$") then return relative == nil and "" or nil end
  local object = git(root, { "rev-parse", "--verify", expected .. "^{blob}" })
  if object then
    object = vim.trim(object)
    local raw_size = git(root, { "cat-file", "-s", object })
    local size = tonumber(raw_size)
    if size and size <= max_blob_size then
      local bytes = git(root, { "cat-file", "blob", object })
      if bytes and #bytes == size then return bytes end
    end
  end
  return read_local(root, relative, expected)
end

function M.verified_sides(item)
  if not item.old_blob or not item.new_blob then return nil end
  local root = uv.fs_realpath(item.root) or item.root
  local old = read_side(root, item.old_blob, item.old_path)
  local new = read_side(root, item.new_blob, item.path)
  if not old or not new or old:find("\0", 1, true) or new:find("\0", 1, true) then return nil end
  return old, new
end

local function lines(bytes)
  if bytes == "" then return {} end
  local list = vim.split(bytes, "\n", { plain = true })
  if list[#list] == "" then table.remove(list) end
  return list
end

local function attach_comment(item, side, path, origin)
  if not path then return end
  local mode = api.nvim_get_mode().mode
  local visual = mode == "v" or mode == "V" or mode == "\22"
  local from, to = vim.fn.getpos("."), vim.fn.getpos(".")
  local text = vim.api.nvim_get_current_line()
  if visual then
    local anchor = vim.fn.getpos("v")
    local opts = { type = mode, exclusive = vim.o.selection == "exclusive" }
    local bounds = vim.fn.getregionpos(anchor, to, opts)
    text = table.concat(vim.fn.getregion(anchor, to, opts), "\n")
    if #bounds > 0 then from, to = bounds[1][1], bounds[#bounds][2] end
    api.nvim_feedkeys(api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  else
    from[3], to[3] = 1, math.max(#text, 1)
  end
  local ref = {
    kind = "hunk", root = item.root, thread_id = item.thread_id, turn_id = item.turn_id,
    path = path, side = side, text = text,
    range = { start = { line = from[2], col = from[3] }, finish = { line = to[2], col = to[3] } },
  }
  if require("codex_workbench.scope").session() ~= origin.session or not api.nvim_tabpage_is_valid(origin.tab)
      or not origin.win or not api.nvim_win_is_valid(origin.win) or api.nvim_win_get_tabpage(origin.win) ~= origin.tab then
    return vim.notify("The review workspace window is no longer available", vim.log.levels.WARN)
  end
  api.nvim_set_current_win(origin.win)
  local ok, err = require("codex_workbench").attach_context(ref)
  if ok == false and err then vim.notify(err, vim.log.levels.WARN) end
end

local function position(view, entry, item, origin)
  vim.schedule(function()
    if not view.tabpage or not api.nvim_tabpage_is_valid(view.tabpage) or view.tabpage == origin.tab then return end
    if view.cur_entry ~= entry then return end
    for _, win in ipairs(api.nvim_tabpage_list_wins(view.tabpage)) do
      vim.w[win].workspace_layout_transient = true
    end
    for _, side in ipairs({
      { slot = "a", name = "before", path = item.old_path, line = item.old_row },
      { slot = "b", name = "after", path = item.path, line = item.row },
    }) do
      local window = view.cur_layout[side.slot]
      local win = window and window.id
      if win and api.nvim_win_is_valid(win) and side.path then
        local buf = api.nvim_win_get_buf(win)
        local line = math.min(math.max(side.line, 1), api.nvim_buf_line_count(buf))
        api.nvim_win_set_cursor(win, { line, 0 })
        api.nvim_win_call(win, function() vim.cmd("normal! zvzz") end)
        vim.keymap.set({ "n", "x" }, "<leader>as", function()
          attach_comment(item, side.name, side.path, origin)
        end, { buffer = buf, desc = "Codex comment on this hunk" })
      end
    end
  end)
end

function M.open(item)
  local old, new = M.verified_sides(item)
  if not old then return false end
  local lib, view
  local caller = api.nvim_get_current_win()
  local caller_tab = api.nvim_get_current_tabpage()
  local ok, opened = pcall(function()
    lib = require("diffview.lib")
    local GitRev = require("diffview.vcs.adapters.git.rev").GitRev
    local commit = require("diffview.vcs.rev").RevType.COMMIT
    local CDiffView = require("diffview.api.views.diff.diff_view").CDiffView
    local origin = {
      tab = caller_tab,
      win = require("codex_workbench.ui").canvas(),
      session = require("codex_workbench.scope").session(),
    }
    local identity = item.root .. ":" .. item.id .. ":" .. (item.path or item.old_path)
    local files = {
      working = { {
        path = item.path or item.old_path, oldpath = item.old_path,
        status = not item.old_path and "A" or not item.path and "D" or item.path ~= item.old_path and "R" or "M",
        selected = true,
      } },
    }
    local before, after = lines(old), lines(new)
    view = CDiffView({
      git_root = item.root,
      left = GitRev(commit, vim.fn.sha256(identity .. ":before:" .. item.old_blob)),
      right = GitRev(commit, vim.fn.sha256(identity .. ":after:" .. item.new_blob)),
      update_files = function() return files end,
      get_file_data = function(_, _, side) return side == "left" and before or after end,
    })
    if not view.valid then return false end
    -- The adapter instance belongs to this view. Contents were verified above,
    -- while the revision names are buffer identities rather than Git commits.
    view.adapter.is_binary = function() return false end
    view.emitter:on("file_open_post", function(_, entry) position(view, entry, item, origin) end)
    lib.add_view(view)
    view:open()
    vim.t[view.tabpage].workspace_layout_transient = true
    return true
  end)
  if not ok and view then
    local tab = view.tabpage
    if tab and api.nvim_tabpage_is_valid(tab) and tab ~= caller_tab then
      pcall(view.close, view)
      if api.nvim_tabpage_is_valid(tab) then
        pcall(vim.cmd.tabclose, tostring(api.nvim_tabpage_get_number(tab)))
      end
    end
    lib.dispose_view(view)
    if api.nvim_win_is_valid(caller) then api.nvim_set_current_win(caller) end
  end
  return ok and opened == true
end

return M
