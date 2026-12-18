local M = {}
local threads = require("codex_workbench.threads")
local ui = require("codex_workbench.ui")

local function find_model(catalog, id)
  return vim.iter(catalog):find(function(model) return model.model == id end)
end

local function efforts(model)
  local choices = {}
  if not vim.islist(model.supportedReasoningEfforts) then return choices end
  for _, option in ipairs(model.supportedReasoningEfforts) do
    if type(option) == "table" and type(option.reasoningEffort) == "string" then choices[#choices + 1] = option end
  end
  return choices
end

local function exists_effort(model, value)
  return vim.iter(efforts(model)):any(function(option) return option.reasoningEffort == value end)
end

local function apply(t, model, effort, actions, done)
  local function update(thread)
    threads.set_model(thread, model.model, effort, function(err)
      if err then return ui.notify(err) end
      done()
      vim.notify("Model · " .. threads.model_label(thread), vim.log.levels.INFO, { title = "Codex" })
    end)
  end
  if not t.id then return update(t) end
  actions.ensure(t, function(active, err)
    if err then return ui.notify(err) end
    update(active)
  end)
end

local function choose_effort(t, model, choose)
  local choices = efforts(model)
  if #choices == 0 then return choose(model, model.defaultReasoningEffort) end
  if #choices == 1 then return choose(model, choices[1].reasoningEffort) end
  local current = t.model == model.model and t.effort or model.defaultReasoningEffort
  vim.ui.select(choices, {
    prompt = "Reasoning effort · " .. (model.displayName or model.model),
    format_item = function(choice)
      local value = choice.reasoningEffort
      return value .. (value == current and "  ●" or "") .. "  " .. (choice.description or "")
    end,
  }, function(choice)
    if choice then choose(model, choice.reasoningEffort) end
  end)
end

function M.run(t, arg, actions, done, is_current)
  local function choose(model, effort)
    if is_current() then apply(t, model, effort, actions, done) end
  end
  threads.models(t, function(catalog, err)
    if not is_current() then return end
    if err then return ui.notify("Could not load Codex models · " .. err) end
    if #catalog == 0 then return ui.notify("No models available for this account") end
    if arg == "" then
      return vim.ui.select(catalog, {
        prompt = "Codex model · " .. threads.model_label(t),
        format_item = function(model)
          local name = model.displayName or model.model
          local detail = name ~= model.model and ("  " .. model.model) or ""
          return name .. detail .. (model.model == t.model and "  ●" or "")
        end,
      }, function(model)
        if not model then return end
        vim.schedule(function()
          if is_current() then choose_effort(t, model, choose) end
        end)
      end)
    end

    local id, option = arg:match("^(%S+)%s*(.*)$")
    local requested = option:match("^%-%-reasoning=(%S+)$")
    local reasoning_only = option == "" and id:match("^%-%-reasoning=(%S+)$")
    if reasoning_only then
      requested = reasoning_only
      id = t.model
    elseif option ~= "" and not requested then
      return ui.notify("Usage · /model <model> [--reasoning=<level>]")
    end
    if not id then return ui.notify("Select a model before changing reasoning effort") end
    local model = find_model(catalog, id)
    if not model then return ui.notify("Model unavailable for this account · " .. id) end
    if requested and not exists_effort(model, requested) then
      return ui.notify(id .. " does not support reasoning effort " .. requested)
    end
    choose(model, requested or model.defaultReasoningEffort)
  end)
end

function M.complete(t, query, callback)
  threads.models(t, function(catalog)
    local items = {}
    if not catalog then return callback(items) end
    local id, option = query:match("^(%S+)%s+(.*)$")
    if id or vim.startswith(query, "--") then
      local model = find_model(catalog, id or t.model)
      if model then
        local prefix = id and ("/model " .. id .. " ") or "/model "
        for _, value in ipairs(efforts(model)) do
          local flag = "--reasoning=" .. value.reasoningEffort
          if vim.startswith(flag, option or query) then
            items[#items + 1] = { label = prefix .. flag, description = value.description }
          end
        end
      end
    else
      for _, model in ipairs(catalog) do
        if vim.startswith(model.model, query) then
          items[#items + 1] = { label = "/model " .. model.model, description = model.description }
        end
      end
    end
    callback(items)
  end)
end

return M
