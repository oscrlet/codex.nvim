-- Local and read-only remote results share row semantics. A local row is
-- resolved again at confirmation, since the transcript may still be growing.
local M = {}
local api = vim.api
local turns = require("codex_workbench.turns")
local threads = require("codex_workbench.threads")

function M.query(text)
  text = vim.trim(text)
  local number = tonumber(text:match("^#(%d+)$") or "")
  local re = text ~= "" and not number and vim.regex([[\c\V]] .. text:gsub("\\", "\\\\"))
  return { text = text, number = number, re = re }
end

local function excerpt(text, col)
  local start = col and math.max(0, vim.fn.charidx(text, col) - 8) or 0
  return (start > 0 and "…" or "") .. vim.fn.strcharpart(text, start, 120):gsub("%s+", " ")
end

function M.row(meta, id, number, title, hit, all)
  local label = number and ("%03d"):format(number) or id:sub(-8)
  local name = vim.fn.strcharpart(threads.label(meta), 0, 52)
  local owner = vim.fs.basename(meta.cwd) .. " · " .. name
  local snippet = hit and excerpt(hit.text, hit.col) or title
  if hit then hit.text, hit.col = snippet, nil end
  local text = label .. "  " .. snippet
  if all then
    local short = vim.fn.strcharpart(owner, 0, vim.o.columns < 110 and 12 or 28)
    if vim.o.columns < 110 then
      text = snippet .. "  ·  " .. label .. "  " .. short
    else
      text = short .. "  " .. text
    end
    if meta.archived then text = "[Archived] " .. text end
  end
  return { id = meta.id .. "/" .. id, thread_id = meta.id, turn_id = id, root = meta.cwd,
    owner = owner, text = text, label = text, number = number, title = title, hit = hit,
    archived = meta.archived, disabled = meta.archived, preview_key = {}, preview_title = number and ("Turn " .. label) or "Turn preview" }
end

function M.meta(t)
  return { id = t.id, name = threads.label(t.meta), cwd = t.root }
end

-- Each part is a body range, excluding the marker and Markdown padding.
-- Prefer a question over an earlier assistant match in a steered turn.
local function match(turn, query, lines, pause, preferred)
  if query.number then return turn.number == query.number end
  if not query.re then return true end
  local first
  for _, part in ipairs(turn.parts) do
    if not first or part.user and not first.user or preferred and preferred == part.id then
      for offset = part.first, part.last - 1, 128 do
        local batch = lines(offset, math.min(offset + 128, part.last))
        for j, text in ipairs(batch) do
          local col = query.re:match_str(text)
          if col then
            local hit = { row = offset + j - 1, col = col, user = part.user, item = part.id, text = text }
            if preferred and preferred == part.id or not preferred and part.user then return true, hit end
            if not first or part.user and not first.user then first = hit end
            break
          end
        end
        if pause then pause() end
        if first and first.item == part.id then break end
      end
    end
  end
  if first then return true, first end
  return turn.user and #vim.fn.matchfuzzy({ turn.title }, query.text) > 0
end

local function reader(buf)
  return function(first, last) return api.nvim_buf_get_lines(buf, first, last, false) end
end

function M.locate(t, row)
  local buf = t.transcript
  local turn = turns.find(buf, row.turn_id)
  if not turn or turn.split then return end
  local found, hit = match(turn, row.query, reader(buf), nil, row.hit and row.hit.item)
  if found then return turn, hit end
end

function M.local_rows(t, query, all, add, pause)
  local buf = t.transcript
  local entries, lines, meta = turns.get(buf), reader(buf), M.meta(t)
  for i = #entries, 1, -1 do
    local turn = entries[i]
    if not turn.split then
      local found, hit = match(turn, query, lines, pause)
      if found then
        local row = M.row(meta, turn.id, turn.number, turn.title, hit, all)
        row.local_buf = buf
        add(row)
      end
    end
    pause()
  end
end

-- Read-only turn pages never enter the thread registry or the document store.
function M.remote(meta, turn, query, number, all)
  local lines, parts, title = {}, {}
  for _, item in ipairs(turn.items or {}) do
    local text, user = threads.visible_message(item)
    if text then
      local start = #lines
      vim.list_extend(lines, vim.split(text, "\n", { plain = true }))
      parts[#parts + 1] = { user = user, first = start, last = #lines, id = item.id }
      if user and not title then title = excerpt(text:match("%S[^\n]*") or "") end
    end
  end
  if #parts == 0 then return end
  local value = { parts = parts, title = title or "Conversation", user = title ~= nil, number = number }
  local found, hit = match(value, query, function(a, b) return vim.list_slice(lines, a + 1, b) end)
  if found then
    local row = M.row(meta, turn.id, number, value.title, hit, all)
    if not hit then
      for _, part in ipairs(parts) do
        if not part.user then row.answer = excerpt(lines[part.first + 1] or ""); break end
      end
    end
    return row
  end
end

return M
