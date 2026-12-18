local M = {}
local progress = require("codex_workbench.progress")
local origin = require("codex_workbench.origin")
local requests = require("codex_workbench.requests")
M.pending = requests.open
local api = vim.api
local scope = require("codex_workbench.scope")
local threads = require("codex_workbench.threads")
local chat = require("codex_workbench.chat")
local changes = require("codex_workbench.changes")
local ui = require("codex_workbench.ui")
local attachments = require("codex_workbench.attachments")
local document = require("codex_workbench.document")
local archive = require("codex_workbench.archive")
local catalog = require("codex_workbench.catalog")
M.decorate = catalog.decorate
M.statusline = progress.snapshot

local drafts, opens, restores = {}, {}, {}
local draft_documents, restored_drafts = {}, {}
local session_generation = 0
local drop_documents, drop_snapshot

local function project(canvas)
  if chat.is_transcript(canvas) then return chat.current(api.nvim_win_get_buf(canvas)).root end
  return scope.project(canvas)
end

local function context(canvas)
  canvas = canvas or ui.canvas()
  return { tab = api.nvim_get_current_tabpage(), root = project(canvas), session = scope.session(),
    canvas = canvas, generation = session_generation }
end

local function action_context()
  local workbench = package.loaded.workbench
  if workbench and workbench.close_home then workbench.close_home() end
  return context()
end

local function key(ctx)
  return (ctx.session or "") .. "\0" .. ctx.root
end

local function current(ctx, check_project)
  return ctx.generation == session_generation and ctx.tab == api.nvim_get_current_tabpage()
    and ctx.session == scope.session() and (not check_project or ctx.root == project(ui.canvas()))
end

local function draft(ctx, restored_key)
  local id = key(ctx)
  if not restored_key and drafts[id] and not drafts[id].id then return drafts[id] end
  local draft_key = restored_key or archive.draft(ctx.session, ctx.root) or ("draft-" .. vim.fn.sha256(id))
  local document_key = ctx.root .. "\0" .. draft_key
  local t = draft_documents[document_key]
  if not t then
    t = { root = ctx.root, draft_key = draft_key, meta = {}, messages = {}, by_item = {}, contexts = {} }
    draft_documents[document_key] = t
  end
  if not restored_key then
    drafts[id] = t
    archive.track(ctx.session, t)
  end
  return t
end

local function remember(ctx, t)
  if t.retired then return end
  archive.track(ctx.session, t)
  scope.bind(ctx.session, ctx.root, t.id)
  progress.refresh()
  chat.changed(t)
end

local function hydrate(t)
  if t.retired or not t.id or t.loaded or t.loading or t.hydration_error then return end
  threads.attach(t.root, t.id, function(_, err)
    if not err then return end
    t.hydration_error, t.error = true, err
    chat.changed(t)
  end)
end

local function show(t, canvas, compose)
  if t.retired then return ui.notify("Thread archived or deleted") end
  local win = chat.open(t, canvas)
  if not win then return end
  t.hydration_error = nil
  hydrate(t)
  threads.reconcile(t)
  if compose then chat.focus_draft(t, win) end
  return win
end

local function attach(ctx, id, root)
  if not current(ctx) or not id or (root and root ~= ctx.root) then return false end
  local thread = threads.get(ctx.root, id)
  local win = show(thread, ctx.canvas)
  if win then
    remember(ctx, thread)
    return thread.transcript
  end
  return false
end

function M.open()
  local ctx = action_context()
  local displayed = chat.current() or origin.thread(ctx.canvas, ctx.root)
  local id = displayed and displayed.id or scope.binding(ctx.session, ctx.root)
  if displayed and displayed.root == ctx.root then return show(displayed, ctx.canvas) end
  if id then return attach(ctx, id) end
  return show(draft(ctx), ctx.canvas)
end

-- Compatibility for callers of the first prototype. The action now opens the native document.
M.toggle_chat = M.open

function M.new()
  local ctx = action_context()
  return show(draft(ctx), ctx.canvas, true)
end

local function ensure(t, callback)
  if t.retired then return callback(nil, "Thread archived or deleted") end
  local ctx = context()
  if ctx.root ~= t.root then return callback(nil, "This chat belongs to another project") end
  if t.loaded then return callback(t) end
  local is_new = t.id == nil
  threads.attach(t.root, t.id, function(active, err)
    if err then
      local _, hint = ui.history_status(t, err)
      return callback(nil, hint or err)
    end
    if is_new then
      -- Release the draft URI before another :CodexNew can claim it.
      chat.flush(active)
      if drafts[key(ctx)] == t then drafts[key(ctx)] = nil end
      draft_documents[t.root .. "\0" .. t.draft_key] = nil
      if not chat.save_document(active) then return callback(nil, "Could not save the new thread") end
    end
    if not current(ctx, true) then return callback(nil, "Project or workspace changed") end
    remember(ctx, active)
    callback(active)
  end, t)
end

function M.discover(canvas)
  catalog.discover(context(canvas))
end

local function document_items(view)
  local ctx = context(view.canvas)
  ctx.has_document = view.has_document
  if view.open_only then return catalog.open_items(ctx, archive.each_open) end
  return catalog.items(ctx, archive.known, archive.draft)
end

local function activate_document(item, view)
  local ctx = context(view.canvas)
  if item.pending_only then return M.pending(item.root, item.thread_id) end
  if item.root ~= ctx.root then
    if not catalog.includes(ctx, item.root) then return false end
    local project = require("workspace.project").find_by_root(item.root)
    if not project then return false end
    require("workspace.session").focus_project(project.id)
    ctx = context()
    if ctx.root ~= item.root then
      -- A tab may show another project's buffer. Honor an explicit selection
      -- only after verifying the active Workspace project.
      local tab = require("workspace.tab").current()
      if not tab or tab.active_project_id ~= project.id then return false end
      ctx.root = item.root
    end
  end
  if item.draft_key then
    -- Empty documents can be open in another project without a saved draft.
    local draft_key, open = archive.draft(ctx.session, ctx.root, true)
    if item.draft_key ~= draft_key then return false end
    return show(open or draft(ctx), ctx.canvas) ~= nil
  end
  return attach(ctx, item.thread_id, item.root)
end

local function include_document(t, view)
  local ctx = context(view.canvas)
  if t.retired or t.root ~= ctx.root or not t.transcript or not api.nvim_buf_is_loaded(t.transcript) then return false end
  if archive.contains(ctx.session, t) then return true end
  if not view.open_only and t.id and t.id == scope.binding(ctx.session, ctx.root) then return true end
  local tab = view.tab or ctx.tab
  for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
    if chat.is_transcript(win, t) then return true end
  end
  return false
end

local function picker(node, data)
  if api.nvim_get_mode().mode:sub(1, 1) == "i" then vim.cmd.stopinsert() end
  local ok, err = pcall(require("router").open, node, { codex_workbench = { data } })
  if not ok then ui.notify(err) end
end

local function history(ctx, cursor)
  local request = {}
  opens[ctx.tab] = request
  threads.list(ctx.root, cursor, function(list, err, next_cursor)
    if opens[ctx.tab] ~= request then return end
    opens[ctx.tab] = nil
    if not current(ctx, true) then return end
    if err then return ui.notify(err) end
    local rows = {}
    for _, meta in ipairs(list) do
      if scope.root(meta.cwd) == ctx.root then
        local label = threads.label(meta)
        rows[#rows + 1] = { id = meta.id, label = label, text = label .. " " .. meta.id }
      end
    end
    if next_cursor then rows[#rows + 1] = { label = "Next page", text = "Next page", next_cursor = next_cursor } end
    if #rows == 0 then return vim.notify("No Codex threads to resume in this project", vim.log.levels.INFO) end
    picker("codex_threads", { ctx = ctx, rows = rows })
  end)
end

function M.history()
  history(action_context())
end

function M.current_thread(canvas)
  local ctx = context(canvas)
  local displayed
  if canvas then
    if ui.valid(ctx.canvas) then displayed = chat.current(api.nvim_win_get_buf(ctx.canvas)) end
  else
    displayed = chat.current()
  end
  if displayed and displayed.root == ctx.root then return displayed end
  return origin.thread(ctx.canvas, ctx.root) or threads.get(ctx.root, scope.binding(ctx.session, ctx.root))
end

-- Host integrations receive projections and scoped actions, never a live
-- thread. The drawer and Router share the parsed patch and source locations.
M.workbench = {
  kind = "codex", event = "CodexWorkbenchChanged",
  title = catalog.title, document = catalog.project, discover = M.discover,
  statusline = M.statusline, markdown = document.markdown_stream,
  pending = function(item) return M.pending(item and item.root, item and item.thread_id) end,
  hunks = function(canvas)
    local t = M.current_thread(canvas)
    local snapshot = t and t.changes
    local key = snapshot and table.concat({ t.root, t.id, snapshot.turn_id }, "\0")
    return changes.files(t), key, t and t.root
  end,
  hunk_title = function(item) return item.patch[1] end,
  open_hunk = function(canvas, item)
    if not ui.valid(canvas) then return end
    local t = M.current_thread(canvas)
    local snapshot = t and not t.retired and t.changes
    if snapshot and snapshot.items and vim.list_contains(snapshot.items, item) then changes.open(item) end
  end,
}

function M.search()
  local router = require("router")
  if router.active_session() then router.abort() end
  local ctx = action_context()
  local buf = api.nvim_win_get_buf(ctx.canvas)
  local original = M.current_thread(ctx.canvas)
  local search = require("codex_workbench.search")
  local function valid()
    return current(ctx) and ui.valid(ctx.canvas) and api.nvim_win_get_buf(ctx.canvas) == buf
      and M.current_thread(ctx.canvas) == original
  end
  search.open(ctx, original, function(row)
    if not valid() then return end
    if row.resume then return M.history() end
    if row.archived then return ui.notify("Archived thread · Read only") end
    if original and row.local_buf == buf and original.id == row.thread_id then
      ui.focus(ctx.canvas)
      return search.jump(original, row)
    end
    require("codex_workbench.search.project").enter(ctx, row.root, valid, function()
      local owner = context()
      if owner.root ~= row.root and not catalog.includes(owner, row.root) then
        return ui.notify("Project changed. Search again.")
      end
      local t = threads.lookup(row.root, row.thread_id)
      local source = api.nvim_win_get_buf(owner.canvas)
      local function jump(active, err)
        if not current(owner) or not ui.valid(owner.canvas) or api.nvim_win_get_buf(owner.canvas) ~= source
            or ui.canvas() ~= owner.canvas or router.active_session() then return end
        if err then
          local status, hint = ui.history_status(t or {}, err)
          if status == "In use" then return search.in_use(owner, row) end
          return ui.notify(hint or err)
        end
        if not active or active.retired or row.local_buf and active.transcript ~= row.local_buf then return end
        local target = activate_document({ root = row.root, thread_id = row.thread_id }, { canvas = owner.canvas })
        if target and chat.is_transcript(api.nvim_get_current_win(), active) then
          chat.flush(active)
          search.jump(active, row)
        end
      end
      if t and t.loaded then return jump(t) end
      t = threads.get(row.root, row.thread_id)
      threads.attach(row.root, row.thread_id, jump)
    end)
  end)
end

function M.hunks()
  local ctx = context()
  local rows = changes.items(M.current_thread())
  if #rows == 0 then return vim.notify("No patch to review for this turn", vim.log.levels.INFO) end
  picker("codex_hunks", { ctx = ctx, rows = rows })
end

function M.add_context(ref, thread)
  local ctx = context()
  if type(ref) ~= "table" or scope.root(ref.root) ~= ctx.root
      or type(ref.path) ~= "string" or type(ref.row) ~= "number" then
    return ui.notify("Source location belongs to another project")
  end
  local t = thread or M.current_thread() or draft(ctx)
  if t.root ~= ctx.root then return ui.notify("This chat belongs to another project") end
  local win = show(t, ctx.canvas)
  if not win then return end
  t.contexts[#t.contexts + 1] = ref
  vim.bo[t.transcript].modified = true
  chat.changed(t)
  chat.focus_draft(t, win)
  return win
end

function M.attach_context(ref)
  local ctx = context()
  local range = type(ref) == "table" and ref.range
  local start, finish
  if type(range) == "table" then start, finish = range.start, range.finish end
  if type(start) ~= "table" or type(finish) ~= "table"
      or ref.kind ~= "hunk" or scope.root(ref.root) ~= ctx.root or type(ref.thread_id) ~= "string"
      or type(ref.turn_id) ~= "string" or type(ref.path) ~= "string" or type(ref.side) ~= "string"
      or type(start.line) ~= "number" or type(finish.line) ~= "number" then
    return ui.notify("Patch location belongs to another project")
  end
  local t = threads.lookup(ctx.root, ref.thread_id)
  if not t or scope.root(t.meta.cwd) ~= ctx.root then
    return ui.notify("Could not find the Codex thread for this patch")
  end
  local path = vim.fs.normalize(ref.path:sub(1, 1) == "/" and ref.path or vim.fs.joinpath(t.root, ref.path))
  if not vim.fs.relpath(t.root, scope.root(path)) then return ui.notify("Patch path is outside this project") end
  local win = M.add_context({
    root = t.root, kind = ref.kind, path = path, side = ref.side, turn_id = ref.turn_id,
    row = start.line, col = start.col or 1, end_row = finish.line, end_col = finish.col or 1, excerpt = ref.text,
  }, t)
  if win then remember(ctx, t) end
  return win
end

local function insert_source(visual)
  local ctx = context()
  local ref, err = attachments.capture(api.nvim_get_current_buf(), visual, ctx.root)
  if not ref then return ui.notify(err or "Add a location from a source buffer") end
  if visual then
    api.nvim_feedkeys(api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  end
  M.add_context(ref)
end

local function router_setup()
  local router = require("router")
  router.register_source({
    id = "codex_turn_search", label = "CodexTurns · Search conversation turns",
    key = "<leader>at", run = M.search,
  })
  router.register_source({
    id = "codex_pending",
    label = "CodexPending · Questions and approvals",
    key = "<leader>ap",
    run = function()
      -- Everything keeps its navigation stack for a replacement Router view.
      -- Pending hands off to vim.ui.select, which owns a separate Volt session.
      if router.active_session() then router.abort() end
      M.pending()
    end,
  })

  local function list_node(title, open)
    return {
      title = title,
      items = function(ctx) return ctx.codex_workbench and ctx.codex_workbench[1].rows or {} end,
      on_confirm = function(item, ctx)
        local data = ctx.codex_workbench and ctx.codex_workbench[1]
        if item and data then
          vim.schedule(function() if current(data.ctx, true) then open(item, data.ctx) end end)
        end
      end,
    }
  end
  router.register_subtree("codex_workbench", {
    parent = "root",
    entry = { id = "codex", label = "Codex" },
    nodes = {
      codex = {
        title = "Codex",
        items = {
          { label = "Pending", text = "Pending questions approvals", action = M.pending },
          { label = "Chat", text = "Chat conversation", action = M.open },
          { label = "Thread history", text = "Thread history resume", action = M.history },
          { label = "Search turns", text = "Search turns history", action = M.search },
          { label = "Turn changes", text = "Turn changes hunks", action = M.hunks },
        },
        on_confirm = function(item) if item and item.action then vim.schedule(item.action) end end,
      },
      codex_threads = list_node("Codex · Thread history", function(item, ctx)
        if item.next_cursor then history(ctx, item.next_cursor) else attach(ctx, item.id) end
      end),
      codex_turns = require("codex_workbench.search").node(false),
      codex_all_turns = require("codex_workbench.search").node(true),
      codex_history_turns = require("codex_workbench.search").node(false, true),
      codex_hunks = list_node("Codex · Turn changes", changes.open),
    },
  })
end

local function hydrate_restored(win)
  local record = restores[win]
  if not record or not chat.is_transcript(win, record.thread) then return end
  local generation = session_generation
  if record.loading == generation then return end
  record.loading = generation
  threads.attach(record.thread.root, record.thread.id, function(_, err)
    if restores[win] ~= record or generation ~= session_generation then return end
    restores[win] = nil
    if not chat.is_transcript(win, record.thread) then return end
    if err then
      record.thread.error = err
      chat.changed(record.thread)
      return
    end
    local pristine = vim.deep_equal(api.nvim_win_call(win, vim.fn.winsaveview), record.mounted_view)
    chat.flush(record.thread)
    if pristine and record.view then
      api.nvim_win_call(win, function() vim.fn.winrestview(record.view) end)
    end
  end)
end

local function hydrate_current()
  local win, tab, generation = api.nvim_get_current_win(), api.nvim_get_current_tabpage(), session_generation
  if not chat.is_transcript(win) then return end
  local buf = api.nvim_win_get_buf(win)
  local t = chat.current(buf)
  vim.schedule(function()
    if t.retired or generation ~= session_generation or tab ~= api.nvim_get_current_tabpage() or win ~= api.nvim_get_current_win()
        or api.nvim_win_get_buf(win) ~= buf then return end
    if t.id and not restores[win] and scope.binding(scope.session(), t.root) ~= t.id then
      remember(context(win), t)
    end
    if restores[win] and restores[win].thread == t then
      hydrate_restored(win)
    else
      hydrate(t)
    end
    threads.reconcile(t)
  end)
end

local function layout_setup()
  local ok, snapshot = pcall(require, "workspace.snapshot")
  if not ok or not snapshot.register_layout_view then return end
  if drop_snapshot then drop_snapshot() end
  drop_snapshot = snapshot.register_layout_view("codex", {
    capture = function(win, buf)
      local t = chat.current(buf)
      if t and not t.retired and chat.is_transcript(win, t) then
        if vim.bo[buf].modified and not archive.discarding() then chat.save_document(t) end
        return { root = t.root, thread_id = t.id, draft_key = not t.id and t.draft_key or nil,
          format = document.format(buf), folds = require("codex_workbench.turns").capture(win, buf) }
      end
    end,
    restore = function(win, ref, saved_view)
      if type(ref) ~= "table" or type(ref.root) ~= "string" or scope.root(ref.root) ~= ref.root then
        return false
      end
      if ref.draft_key then
        if type(ref.draft_key) ~= "string" or not ref.draft_key:match("^draft%-%x+$") then return false end
        local ctx = context(win)
        ctx.root = ref.root
        local t = draft(ctx, ref.draft_key)
        if not chat.mount(t, win) then return false end
        restored_drafts[win] = t
        local view = document.restore_view(t, saved_view, ref.format)
        if view then api.nvim_win_call(win, function() vim.fn.winrestview(view) end) end
        return true
      end
      if type(ref.thread_id) ~= "string" or ref.thread_id == "" or ref.thread_id:find("[%z\r\n]") then return false end
      local t = threads.get(ref.root, ref.thread_id)
      if t.retired or not chat.mount(t, win) then return false end
      require("codex_workbench.turns").restore(win, t.transcript, ref.folds)
      restores[win] = { thread = t, view = document.restore_view(t, saved_view, ref.format),
        mounted_view = api.nvim_win_call(win, vim.fn.winsaveview) }
      return true
    end,
  })
end

-- Noice detaches during VimLeavePre. Repaint only a terminal that has
-- displayed a conversation, before Neovim waits for the final TUI response.
local function redraw_on_exit()
  if vim.v.dying ~= 0 or not package.loaded.noice then return end
  if not vim.iter(api.nvim_list_bufs()):any(function(buf)
    return chat.current(buf) ~= nil or vim.b[buf].codex_document_format ~= nil
  end) then return end
  for _, attached in ipairs(api.nvim_list_uis()) do
    local client = api.nvim_get_chan_info(attached.chan).client
    if client and client.name == "nvim-tui" then return vim.cmd.redraw() end
  end
end

function M.setup(opts)
  local options = vim.tbl_extend("force", { timeout = 30000 }, opts or {})
  local group = api.nvim_create_augroup("CodexWorkbench", { clear = true })
  if options.noice_exit then api.nvim_create_autocmd("VimLeave", { group = group, callback = redraw_on_exit }) end
  origin.setup(group)
  requests.setup(options.answer_input)
  threads.setup(options, function(t)
    progress.update(t)
    chat.changed(t)
  end, options.statusline_usage and function() progress.refresh() end or nil)
  -- Model and quota follow an actual transcript. The independent source
  -- route still owns comments and navigation in regular file windows.
  progress.setup(group, chat.current, threads.watch_status)
  local format = options.role_tags and "markdown-tags" or "markdown"
  if options.role_callouts then format = "markdown-callouts" end
  local function activate(root, id)
    return activate_document({ root = root, thread_id = id }, { canvas = ui.canvas() })
  end
  chat.setup(group, {
    activate = activate,
    new_project = function(root)
      local ctx = context()
      -- The current transcript may still belong to the previous project.
      ctx.root = root
      return show(draft(ctx), ctx.canvas, true)
    end,
    open_thread = function(t, id) return activate(t.root, id) end,
    open_side = function(t, id, prompt)
      local buf = activate(t.root, id)
      if not buf then return false end
      if prompt and prompt ~= "" then
        local parsed = document.parse(buf)
        if not parsed or parsed.draft.text ~= "" then return ui.notify("Draft already contains text. Question not inserted.") end
        document.set_draft(buf, parsed, prompt)
        chat.focus_draft(chat.current(buf), api.nvim_get_current_win())
      end
      return true
    end,
    new = M.new, history = M.history, hunks = M.hunks, ensure = ensure, include_document = include_document,
    document_format = format, inline_activity = options.inline_activity,
  })
  local register = (package.loaded.workbench or {}).register_document_provider
    or require("workbench.documents").register_provider
  if register then
    if drop_documents then drop_documents() end
    drop_documents = register("codex", {
      items = document_items,
      activate = activate_document,
    })
  end
  layout_setup()
  scope.setup(group, function(event)
    if event == "WorkspaceSessionLoaded" then
      session_generation = session_generation + 1
      opens = {}
      local session = scope.session()
      for win, t in pairs(restored_drafts) do
        if chat.is_transcript(win, t) and not t.id then
          drafts[key({ session = session, root = t.root })] = t
          archive.track(session, t)
        end
        restored_drafts[win] = nil
      end
      for win, entry in pairs(restores) do
        if not entry.thread.retired and chat.is_transcript(win, entry.thread) then
          archive.track(session, entry.thread)
        else
          restores[win] = nil
        end
      end
      hydrate_current()
    end
  end)
  archive.setup(group)
  require("codex_workbench.review").setup(group)
  require("codex_workbench.exit").setup(group)
  api.nvim_create_autocmd({ "BufEnter", "WinEnter", "TabEnter" }, {
    group = group,
    callback = hydrate_current,
  })
  api.nvim_create_autocmd("WinClosed", {
    group = group, callback = function(event)
      local win = tonumber(event.match)
      restores[win], restored_drafts[win] = nil, nil
    end,
  })
  router_setup()
  api.nvim_create_autocmd("VimLeavePre", { group = group, callback = threads.stop })
  api.nvim_create_user_command("CodexPending", function(args)
    if args.bang then requests.preview() else M.pending() end
  end, { force = true, bang = true, desc = "Handle pending requests or use ! to view full details" })
  local commands = { CodexChat = M.open, CodexNew = M.new, CodexResume = M.history, CodexHunks = M.hunks, CodexTurns = M.search }
  for name, action in pairs(commands) do api.nvim_create_user_command(name, action, { force = true }) end
  vim.keymap.set("n", "<leader>ac", M.open, { desc = "Codex chat" })
  vim.keymap.set("n", "<leader>ar", M.history, { desc = "Codex thread history" })
  vim.keymap.set("n", "<leader>ah", M.hunks, { desc = "Codex turn changes" })
  vim.keymap.set("n", "<leader>as", function() insert_source(false) end, { desc = "Codex add source location" })
  vim.keymap.set("x", "<leader>as", function() insert_source(true) end, { desc = "Codex add selected source" })
end

return M
