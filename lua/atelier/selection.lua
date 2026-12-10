-- Shared selection transaction for startup, API, preview and desktop events.
local Loader = require('atelier.loader')
local Manager = require('atelier.manager')
local M = {}

M.variant_for = Loader.variant_for
M.supports_auto = Loader.supports_auto

---Restore an exact visual snapshot, not a fresh resolution of Auto.
function M.restore(state, snapshot)
  local theme = snapshot.theme or 'default'
  local previous = state.current and state.by_name[state.current.spec_name]
  if previous and state.current.theme == theme then
    Manager.activate(state, previous)
    return Loader.load(previous.spec, theme, nil, snapshot.background)
  end
  if snapshot.background and vim.o.background ~= snapshot.background then
    vim.g.colors_name = nil
    vim.o.background = snapshot.background
  end
  return pcall(vim.cmd.colorscheme, theme)
end

---@param options table|nil mode, background, strict_mode (mode changes only), hooks (default true)
---@return boolean, atelier.Current|string
function M.load(state, spec_name, theme, options)
  options = options or {}
  local rt = state.by_name[spec_name]
  if not rt then return false, 'unknown theme: ' .. tostring(spec_name) end
  local mode = options.mode or state.current.mode or state.config.mode or 'auto'
  local target, bg, resolved_mode, choice = Loader.resolve(rt.spec, theme, mode, {
    strict_mode = options.strict_mode,
    background = options.background,
    desktop_background = state.desktop and state.desktop.background or nil,
  })
  if not target then return false, bg end
  local active, activation_err, added = Manager.activate(state, rt)
  if not active then return false, activation_err end
  local snapshot = { theme = vim.g.colors_name, background = vim.o.background }
  local hook = options.hooks ~= false and state.config.on_load or nil
  local ok, err = Loader.load(rt.spec, target, hook, bg)
  if not ok then
    if added then Manager.deactivate(state, rt) end
    M.restore(state, snapshot)
    return false, err
  end
  return true, { spec_name = spec_name, choice = choice, theme = target, background = vim.o.background, mode = resolved_mode }
end

function M.save(state, current)
  if not state.config.persist then return true end
  local saved, err = require('atelier.persist').write(state.config.data_dir, current)
  if not saved then state.ui.message = 'Applied, but could not save selection: ' .. tostring(err) end
  return saved, err
end

---A background-only cache refresh must not replace another session's
---different explicit selection. No write when the saved preference moved on.
function M.cache(state, current)
  if not state.config.persist then return true end
  local saved = require('atelier.persist').read(state.config.data_dir)
  local mode = saved.mode
  local rt = state.by_name[saved.spec_name]
  if not mode and rt and Loader.declared_background(rt.spec, saved.theme) == saved.background then
    mode = state.config.mode
  end
  if mode ~= 'auto' or saved.spec_name ~= current.spec_name
    or (saved.choice or saved.theme) ~= current.choice then return true end
  return M.save(state, current)
end

function M.commit(state, current, save)
  state.current = vim.deepcopy(current)
  state.last_good = vim.deepcopy(current)
  state.ui.previewed = nil
  local saved, err = true, nil
  if save ~= false then saved, err = M.save(state, current) end
  require('atelier.appearance').reconcile(state)
  state.bus:emit('state_changed')
  return saved, err
end

function M.apply(state, spec_name, theme, options)
  local ok, result = M.load(state, spec_name, theme, options)
  if not ok then return false, result end
  M.commit(state, result)
  return true
end

return M
