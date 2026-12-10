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
  if background and vim.o.background ~= background then
    vim.g.colors_name = nil
    vim.o.background = background
  end
  pcall(vim.cmd.colorscheme, theme or 'default')
end

local function stop_session_desktop(s)
  if not s or not s.desktop then return end
  local desktop = s.desktop
  desktop.generation = (desktop.generation or 0) + 1
  if desktop.stop then pcall(desktop.stop) end
  desktop.stop = nil
  desktop.following = false
  desktop.background = nil
end

local function cache_auto_result(data_dir, default_mode, spec, current)
  local Persist = require('atelier.persist')
  local saved = Persist.read(data_dir)
  local mode = saved.mode
  if not mode and saved.spec_name == spec.name
    and require('atelier.loader').declared_background(spec, saved.theme) == saved.background then
    mode = default_mode
  end
  if mode ~= 'auto' or saved.spec_name ~= current.spec_name
    or (saved.choice or saved.theme) ~= current.choice then
    return
  end
  Persist.write(data_dir, current)
end

local function start_lazy_auto(next_session, spec, default_mode)
  vim.schedule(function()
    if session ~= next_session or next_session.stopped then return end
    if next_session.state then
      require('atelier.appearance').reconcile(next_session.state)
      return
    end
    local desktop = next_session.desktop
    if desktop.following then return end
    desktop.following = true
    desktop.generation = (desktop.generation or 0) + 1
    local generation = desktop.generation
    desktop.stop = require('atelier.desktop').start({ provider = next_session.user.desktop_provider }, function(background, err)
      if session ~= next_session or generation ~= desktop.generation then return end
      if next_session.state then
        return require('atelier.appearance')._on_change(next_session.state, generation, background, err)
      end
      if err then
        next_session.message = 'Auto unavailable; keeping ' .. vim.o.background .. ': ' .. tostring(err)
      end
      if desktop.background == background then return end
      desktop.background = background
      local cur = next_session.current
      if not background or cur.mode ~= 'auto' or background == cur.background then return end

      local Loader = require('atelier.loader')
      local target, bg, resolved_mode, choice = Loader.resolve(spec, cur.choice or cur.theme, 'auto', {
        strict_mode = true,
        background = cur.background,
        desktop_background = background,
      })
      if not target then
        next_session.message = 'Desktop theme change failed: ' .. tostring(bg)
        return
      end
      local prev_theme, prev_bg = vim.g.colors_name, vim.o.background
      local ok, load_err = Loader.load(spec, target, next_session.user.on_load, bg)
      if ok then
        local updated = {
          spec_name = spec.name,
          choice = choice,
          theme = target,
          background = vim.o.background,
          mode = resolved_mode,
        }
        next_session.current = updated
        next_session.last_good = vim.deepcopy(updated)
        if next_session.persist then
          cache_auto_result(next_session.data_dir, default_mode, spec, updated)
        end
      else
        restore_snapshot(prev_theme, prev_bg)
        next_session.message = 'Desktop theme change failed: ' .. tostring(load_err)
      end
    end)
  end)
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
  state.desktop = session.desktop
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
  if session then
    session.stopped = true
    stop_session_desktop(session)
  end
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
    persist = persist,
    current = { spec_name = nil, theme = nil, background = nil, mode = default_mode },
    last_good = { spec_name = nil, theme = nil, background = nil, mode = default_mode },
    desktop = { background = nil },
    active_spec_name = nil,
    message = nil,
    state = nil,
    stopped = false,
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
              local added = Loader.add_to_rtp(dir)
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
                if added then Loader.remove_from_rtp(dir) end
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
        -- Defer via vim.schedule and keep startup O(1) without hydrating the
        -- full catalog; the cached background is already applied above.
        if result.mode == 'auto' and require('atelier.loader').supports_auto(restored_spec) then
          start_lazy_auto(next_session, restored_spec, default_mode)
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
