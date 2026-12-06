-- setup() restores only the active provider before the first editor render,
-- normalizing only that spec in O(1). The full catalog, picker, other
-- providers and desktop transport remain demand-loaded.
local M = {}

local PUBLIC_API = {
  pick = true,
  load = true,
  set_mode = true,
  list = true,
  install = true,
  update = true,
  on = true,
  off = true,
}

local session = nil

local function find_raw_spec(themes_raw, target_name, spec_name_fn)
  -- Scan in reverse so duplicate names resolve to the last entry,
  -- matching State.new's by_name map.
  for i = #themes_raw, 1, -1 do
    if spec_name_fn(themes_raw[i]) == target_name then
      return themes_raw[i]
    end
  end
end

local function restore_snapshot(theme, background)
  vim.o.background = background
  pcall(vim.cmd.colorscheme, theme or 'default')
end

---Hydrate the full Config + State on first interactive/API access.
---@return atelier.State|nil
function M._hydrate()
  if not session then return nil end
  if session.state then return session.state end

  local config = require('atelier.config').normalize(session.user)
  local state = require('atelier.state').new(config)
  state.current = vim.deepcopy(session.current)
  state.last_good = vim.deepcopy(session.last_good)
  if session.message then
    state.ui.message = session.message
  end
  if session.active_spec_name then
    local rt = state.by_name[session.active_spec_name]
    if rt then
      rt.status = 'installed'
      rt.activated = true
    end
  end

  session.state = state
  require('atelier.api')._bind(state)
  return state
end

function M.current()
  if not session then
    error('[atelier] not initialized; call require("atelier").setup({...}) first')
  end
  if session.state then return session.state.current end
  return session.current
end

function M.setup(user)
  user = user or {}

  -- Tear down any previous session without eagerly loading unused modules.
  local api = package.loaded['atelier.api']
  if api then
    api._reset()
  elseif session and session.state then
    local appearance = package.loaded['atelier.appearance']
    if appearance then appearance.stop(session.state) end
  end

  local default_mode = user.mode or 'auto'
  if default_mode ~= 'auto' and default_mode ~= 'dark' and default_mode ~= 'light' then
    error("[atelier] mode must be 'auto', 'dark' or 'light'")
  end
  if user.desktop_provider ~= nil
    and (type(user.desktop_provider) ~= 'table' or type(user.desktop_provider.start) ~= 'function') then
    error('[atelier] desktop_provider must provide start(callback) -> stop')
  end

  local data_dir = user.data_dir
  if not data_dir or data_dir == '' then
    data_dir = vim.fs.joinpath(vim.fn.stdpath('data') --[[@as string]], 'atelier')
  end
  local persist = user.persist ~= false

  local next_session = {
    user = user,
    data_dir = data_dir,
    current = { spec_name = nil, theme = nil, background = nil, mode = default_mode },
    last_good = { spec_name = nil, theme = nil, background = nil, mode = default_mode },
    active_spec_name = nil,
    message = nil,
    state = nil,
  }
  session = next_session

  if persist then
    local persisted = require('atelier.persist').read(data_dir)
    if persisted.spec_name then
      local themes_raw = user.themes or (#user > 0 and user or {})
      local Config = require('atelier.config')
      local raw = find_raw_spec(themes_raw, persisted.spec_name, Config.spec_name)
      local ok, result, restored_spec = false, 'unknown theme: ' .. tostring(persisted.spec_name), nil

      if raw then
        local ok_spec, spec = pcall(Config.normalize_one, raw)
        if not ok_spec then
          result = spec
        else
          local Loader = require('atelier.loader')
          local mode = persisted.mode or default_mode
          local choice = persisted.choice or persisted.theme
          -- Legacy background was also saved from metadata, not just a user
          -- toggle. Only an undeclared/different value denotes an override.
          if not persisted.mode and persisted.background
            and Loader.declared_background(spec, choice or spec.name) ~= persisted.background then
            mode = persisted.background
          end
          local target, bg, resolved_mode, resolved_choice = Loader.resolve(spec, choice, mode, {
            strict_mode = persisted.mode ~= nil,
            background = persisted.background,
          })
          if not target then
            result = bg
          else
            local dir = Loader.dir_for(data_dir, spec)
            if not spec.builtin and not Loader.dir_exists(dir) then
              result = spec.name .. ' is not installed; run :Atelier install'
            else
              Loader.add_to_rtp(dir)
              local prev_theme, prev_bg = vim.g.colors_name, vim.o.background
              local loaded, load_err = Loader.load(spec, target, user.on_load, bg)
              if loaded then
                ok = true
                restored_spec = spec
                result = {
                  spec_name = spec.name,
                  choice = resolved_choice,
                  theme = target,
                  background = vim.o.background,
                  mode = resolved_mode,
                }
              else
                restore_snapshot(prev_theme, prev_bg)
                result = load_err
              end
            end
          end
        end
      end

      if ok then
        next_session.current = result
        next_session.last_good = vim.deepcopy(result)
        next_session.active_spec_name = restored_spec.name
        -- Only start desktop following when Auto is active and supported.
        if result.mode == 'auto' and require('atelier.loader').supports_auto(restored_spec) then
          local state = M._hydrate()
          require('atelier.appearance').reconcile(state)
        end
      else
        -- Preserve the user's existing scheme and the saved state on disk.
        local message = 'Could not restore selection: ' .. tostring(result)
        next_session.message = message
        vim.schedule(function() vim.notify('[atelier] ' .. message, vim.log.levels.WARN) end)
      end
    end
  end

  if user.install_on_setup == true then
    vim.schedule(function()
      if session == next_session then
        require('atelier.manager').install_missing(M._hydrate())
      end
    end)
  end
end

return setmetatable(M, {
  __index = function(_, key)
    if PUBLIC_API[key] then
      return function(...)
        return require('atelier.api')[key](...)
      end
    end
  end,
})
