-- Present a live turn as virtual rows. Anchors are resolved by the document,
-- so neither the activity log nor this projection owns editable buffer text.
local M = {}
local muted = "WorkbenchTextMuted"

local function children(lines, group)
  local agents, order = {}, {}
  for _, item in ipairs(group) do
    for _, agent in ipairs(item.agents) do
      if not agents[agent.id] then order[#order + 1] = agent.id end
      agents[agent.id] = agent
    end
  end
  local done = 0
  for _, agent in pairs(agents) do
    if agent.status == "completed" then done = done + 1 end
  end
  local label = #order > 0 and ("%d / %d done"):format(done, #order) or group[#group].state or ""
  lines[#lines + 1] = { { "  Agents  ", muted }, { label, "WorkbenchTextSecondary" } }
  for index, id in ipairs(order) do
    local agent = agents[id]
    lines[#lines + 1] = {
      { index == #order and "    └ " or "    ├ ", "Comment" },
      { agent.name .. "  ", "WorkbenchTextSecondary" },
      { agent.state or "", (agent.status == "errored" or agent.status == "failed") and "WorkbenchStateDanger" or muted },
    }
    if index == 4 and #order > index then
      lines[#lines + 1] = { { ("      %d more agents · Press K to view"):format(#order - index), muted } }
      break
    end
  end
end

-- Only pad virtual rows. The patch and its source coordinates remain untouched.
local patch_colors = { DiffAdd = "MdPreviewAdd", DiffDelete = "MdPreviewDelete" }
local function patch(lines, preview)
  local width, sizes = 46, {}
  for i, row in ipairs(preview) do
    sizes[i] = vim.fn.strwidth(row.text)
    width = math.max(width, sizes[i] + 2)
  end
  for i, row in ipairs(preview) do
    local text = row.text .. string.rep(" ", width - sizes[i])
    lines[#lines + 1] = { { text, patch_colors[row.group] or row.group } }
  end
end

local function render(lines, group)
  local item = group[#group]
  if item.agents then return children(lines, group) end
  local failed = item.status == "failed" or item.status == "declined"
  local hl = failed and "WorkbenchStateDanger" or muted
  local count = group.count > 1 and " ×" .. group.count or ""
  local elapsed = #group == 1 and item.elapsed and "  " .. item.elapsed or ""
  lines[#lines + 1] = {
    { "  " .. item.verb .. count .. "  ", hl }, { item.subject, "WorkbenchTextSecondary" },
    { "  " .. (item.state or "") .. elapsed, hl },
  }
  if not failed and item.preview then patch(lines, item.preview) end
end

-- Never fold across a message or hide a failed operation behind a success.
function M.rows(entry, anchors, fallback)
  local rows, group, last = {}, nil, nil
  for _, id in ipairs(entry.order) do
    local item = entry.items[id]
    local at = anchors[item.after] or fallback
    if not last or last.after ~= item.after or last.verb ~= item.verb or last.status ~= item.status then
      if group then render(rows[group.at], group) end
      group = { at = at, count = 0 }
      rows[at] = rows[at] or {}
    end
    group[#group + 1] = item
    group.count = group.count + (item.explored or 1)
    last = item
  end
  if group then render(rows[group.at], group) end
  return rows
end

return M
