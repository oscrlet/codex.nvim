-- An async command can finish in the background. Only its original draft
-- can open a follow-up picker, report or confirmation.
local M = {}
local api = vim.api
local ui = require("codex_workbench.ui")
local document = require("codex_workbench.document")
local threads = require("codex_workbench.threads")

function M.new(t, actions, consume, matches)
  local c = { thread = t, actions = actions, buf = t.transcript, win = api.nvim_get_current_win() }
  local finished = false
  function c.current()
    return not finished and api.nvim_get_current_win() == c.win and matches()
  end
  function c.done()
    if finished then return end
    finished = true
    consume()
  end
  function c.fail(reason)
    if finished then return end
    finished = true
    ui.notify(reason)
  end
  function c.request(method, params, cb)
    threads.request(t, method, params, cb)
  end
  function c.ensure(cb)
    if not c.current() then return end
    actions.ensure(t, function(active, err)
      if err then return c.fail(err) end
      if c.current() then cb(active) end
    end)
  end
  local function receive(cb)
    local called = false
    return function(value, index)
      if called then return end
      called = true
      -- Let the previous picker restore its canvas before the next step.
      vim.schedule(function()
        if not c.current() then return end
        if value == nil then finished = true; return end
        cb(value, index)
      end)
    end
  end
  function c.select(items, opts, cb)
    if c.current() then vim.ui.select(items, opts, receive(cb)) end
  end
  function c.input(opts, cb)
    if c.current() then vim.ui.input(opts, receive(cb)) end
  end
  function c.confirm(prompt, cb)
    c.select({ "Cancel", "Confirm · " .. prompt }, { prompt = prompt }, function(_, index)
      if index == 2 then cb() else finished = true end
    end)
  end

  function c.report(title, lines, ft)
    if not c.current() then return end
    local buf = ui.scratch(ft or "text")
    vim.b[buf].workspace_layout_transient = true
    vim.bo[buf].bufhidden = "wipe"
    local body = { title, "" }
    for _, line in ipairs(lines) do
      vim.list_extend(body, vim.split(tostring(line), "\n", { plain = true }))
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, body)
    vim.bo[buf].modifiable, vim.bo[buf].modified = false, false
    local ok, win = pcall(api.nvim_open_win, buf, true, { split = "below", win = c.win })
    if not ok then
      api.nvim_buf_delete(buf, { force = true })
      return c.fail(win)
    end
    ui.window(win, true)
    vim.w[win].workbench_canvas_win = c.win
    vim.keymap.set("n", "q", "<cmd>close<CR>", { buffer = buf, silent = true })
    vim.keymap.set("n", "<Esc>", "<cmd>close<CR>", { buffer = buf, silent = true })
    c.done()
    return buf
  end

  local function replace(text, send)
    if not c.current() then return end
    local parsed, err = document.parse(c.buf)
    if not parsed then return c.fail(err) end
    finished = true
    document.set_draft(c.buf, parsed, text)
    local chat = require("codex_workbench.chat")
    if send then return chat.send(t) end
    chat.focus_draft(t, c.win)
  end
  function c.replace(text) replace(text, false) end
  function c.prompt(text)
    replace(text:gsub("^(%s*)/", "%1//", 1), true)
  end

  function c.native(name, detail)
    if name == "/approve" then return c.fail(detail or "Run /approve in the CLI that received the denial") end
    c.confirm((detail and detail .. " · " or "") .. "Open a separate CLI for " .. name .. "? This will not take over the thread.", function()
      local spec, err = threads.launch(t.root, "cli")
      if not spec then return c.fail(err) end
      local buf = api.nvim_create_buf(false, true)
      vim.b[buf].workspace_layout_transient = true
      local ok, win = pcall(api.nvim_open_win, buf, true, { split = "below", win = c.win })
      if not ok then api.nvim_buf_delete(buf, { force = true }); return c.fail(win) end
      local started, job = pcall(vim.fn.jobstart, spec.command, { term = true, cwd = t.root, env = spec.env })
      if not started or job <= 0 then api.nvim_buf_delete(buf, { force = true }); return c.fail("Could not open Codex CLI") end
      vim.wo[win].winbar = " Codex CLI · Enter manually " .. name
      c.done()
      vim.cmd.startinsert()
    end)
  end
  return c
end

return M
