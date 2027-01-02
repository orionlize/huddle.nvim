local util = require("huddle.util")

local M = {}

local cache = nil

---@return string?
local function state_path()
  local ok, dir = pcall(util.state_dir)
  return ok and dir .. "/state.json" or nil
end

---@return table? data nil if there is no file that can be read
local function read_state()
  local path = state_path()
  if not path then
    return nil
  end
  local ok_read, lines = pcall(vim.fn.readfile, path)
  if not ok_read or type(lines) ~= "table" or #lines == 0 then
    return nil
  end
  local ok_decode, data = pcall(vim.json.decode, table.concat(lines, "\n"))
  if not ok_decode or type(data) ~= "table" then
    return nil
  end
  if type(data.last_models) ~= "table" then
    data.last_models = {}
  end
  return data
end

---@return table
local function load_state()
  cache = cache or read_state() or { last_models = {} }
  return cache
end

---The state to change and save: what another Neovim has saved in the meantime is kept.
---@return table
local function latest_state()
  cache = read_state() or load_state()
  return cache
end

---@param data table
local function save_state(data)
  local path = state_path()
  if not path then
    return
  end
  local dir = vim.fn.fnamemodify(path, ":h")
  if dir and dir ~= "" and vim.fn.isdirectory(dir) == 0 then
    pcall(vim.fn.mkdir, dir, "p")
  end
  local ok_enc, encoded = pcall(vim.json.encode, data)
  if not ok_enc or type(encoded) ~= "string" then
    return
  end
  pcall(vim.fn.writefile, { encoded }, path)
end

---@param provider_name string
---@return string?
function M.get_last_model(provider_name)
  if type(provider_name) ~= "string" or provider_name == "" then
    return nil
  end
  local data = load_state()
  local val = data.last_models and data.last_models[provider_name]
  if type(val) == "string" and val ~= "" then
    return val
  end
  return nil
end

---@param provider_name string
---@param model_id string
function M.set_last_model(provider_name, model_id)
  if type(provider_name) ~= "string" or provider_name == "" then
    return
  end
  if type(model_id) ~= "string" or model_id == "" then
    return
  end
  local data = latest_state()
  data.last_models = data.last_models or {}
  data.last_models[provider_name] = model_id
  save_state(data)
end

---@return string[] names of the providers that the user has deselected with `:Huddle provider`
function M.get_disabled_providers()
  local names = load_state().disabled_providers
  return type(names) == "table" and vim.islist(names) and names or {}
end

---@param names string[]
function M.set_disabled_providers(names)
  local data = latest_state()
  data.disabled_providers = #names > 0 and names or nil
  save_state(data)
end

function M._reset_cache()
  cache = nil
end

return M
