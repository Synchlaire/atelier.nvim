-- Theme switching with lifecycle hooks. Pure orchestration: it does NOT
-- touch state mutation or persistence (those happen in the api/manager
-- callers). It only runs before/colorscheme/after/on_load and reports
-- success.
--
local uv = vim.uv or vim.loop
local M = {}

---Absolute directory where a remote or local spec lives. Built-ins return nil.
---@param data_dir string
---@param spec atelier.ThemeSpec
---@return string|nil
function M.dir_for(data_dir, spec)
  if spec.builtin then return nil end
  if spec.local_path then return spec.local_path end
  return vim.fs.joinpath(data_dir, 'sites', spec.name)
end

---@param dir string|nil
---@return boolean
function M.dir_exists(dir)
  if not dir then return false end
  local stat = uv.fs_stat(dir)
  return stat ~= nil and stat.type == 'directory'
end

local function escape_rtp(dir)
  return (dir:gsub('([,\\])', '\\%1'))
end

---Idempotently prepend `dir` to runtimepath without going through vim.opt.
---Returns true only when `dir` was actually added.
---@param dir string|nil
---@return boolean added
function M.add_to_rtp(dir)
  if not dir then return false end
  local escaped = escape_rtp(dir)
  local current = vim.o.runtimepath
  if (',' .. current .. ','):find(',' .. escaped .. ',', 1, true) then
    return false
  end
  vim.o.runtimepath = current == '' and escaped or (escaped .. ',' .. current)
  return true
end

---Remove `dir` from runtimepath (used to roll back newly activated failed loads).
---@param dir string|nil
function M.remove_from_rtp(dir)
  if not dir then return end
  local escaped = escape_rtp(dir)
  local current = vim.o.runtimepath
  local target = ',' .. escaped .. ','
  local padded = ',' .. current .. ','
  if not padded:find(target, 1, true) then return end
  local parts = {}
  local pos = 1
  local len = #current
  while pos <= len do
    local next_comma = current:find(',', pos, true)
    -- Skip escaped commas (\,).
    while next_comma and next_comma > 1 and current:sub(next_comma - 1, next_comma - 1) == '\\' do
      next_comma = current:find(',', next_comma + 1, true)
    end
    local entry = next_comma and current:sub(pos, next_comma - 1) or current:sub(pos)
    if entry ~= escaped then
      parts[#parts + 1] = entry
    end
    if not next_comma then break end
    pos = next_comma + 1
  end
  vim.o.runtimepath = table.concat(parts, ',')
end

---@param spec atelier.ThemeSpec
---@param theme string
---@return boolean
function M.allowed(spec, theme)
  if spec.only and #spec.only > 0 and not vim.tbl_contains(spec.only, theme) then return false end
  return not (spec.except and vim.tbl_contains(spec.except, theme))
end

---Resolve the declared background for a (spec, variant) pair, or nil if the
---user did not declare one. Per-variant `backgrounds[variant]` wins over the
---spec-level `background`.
---@param spec atelier.ThemeSpec
---@param variant string
---@return 'dark'|'light'|nil
function M.declared_background(spec, variant)
  if spec.backgrounds and spec.backgrounds[variant] then
    return spec.backgrounds[variant]
  end
  return spec.background
end

---@param spec atelier.ThemeSpec
---@param mode 'dark'|'light'
---@param preferred string|nil
---@return string|nil
function M.variant_for(spec, mode, preferred)
  if preferred and M.allowed(spec, preferred) and M.declared_background(spec, preferred) == mode then
    return preferred
  end
  -- Stable order matters when more than one variant declares the same mode.
  local names = vim.tbl_keys(spec.backgrounds or {})
  table.sort(names)
  for _, name in ipairs(names) do
    if M.allowed(spec, name) and spec.backgrounds[name] == mode then return name end
  end
  if spec.background == mode and M.allowed(spec, spec.name) then return spec.name end
end

---@param spec atelier.ThemeSpec
---@return boolean
function M.supports_auto(spec)
  return spec.auto == true
    or (M.variant_for(spec, 'dark') ~= nil and M.variant_for(spec, 'light') ~= nil)
end

---Resolve target variant, effective background, and normalized mode for a spec.
---@param spec atelier.ThemeSpec
---@param theme string|nil
---@param mode 'auto'|'dark'|'light'
---@param opts { strict_mode?: boolean, background?: 'dark'|'light'|nil, desktop_background?: 'dark'|'light'|nil }|nil
---@return string|nil target, string|nil bg_or_err, 'auto'|'dark'|'light'|nil resolved_mode, string|nil choice
function M.resolve(spec, theme, mode, opts)
  opts = opts or {}
  if mode ~= 'auto' and mode ~= 'dark' and mode ~= 'light' then
    return nil, "mode must be 'auto', 'dark' or 'light'"
  end
  local choice = theme or spec.name
  local declared = M.declared_background(spec, choice)
  -- Picking a variant is an explicit choice, not a request to find some
  -- other variant matching yesterday's mode. Mode controls are strict.
  if not opts.strict_mode and mode ~= 'auto' and declared and not spec.auto then
    mode = declared
  end
  if not M.allowed(spec, choice) then
    return nil, 'variant excluded by theme configuration: ' .. choice
  end
  local fallback = opts.background
  local effective = mode
  if mode == 'auto' then
    effective = M.supports_auto(spec) and opts.desktop_background or nil
    effective = effective or fallback or declared or vim.o.background
  end
  if spec.auto then return choice, effective, mode, choice end
  local can_pair = mode ~= 'auto' or M.supports_auto(spec)
  local variant = can_pair and (declared or choice == spec.name) and M.variant_for(spec, effective, choice) or nil
  if variant then return variant, effective, mode, choice end
  if declared then
    if mode ~= 'auto' and declared ~= effective then
      return nil, spec.name .. ' does not declare a ' .. effective .. ' variant'
    end
    return choice, declared, mode, choice
  end
  -- Unknown capabilities never follow the host. Manual background changes
  -- remain possible because the user explicitly requested them.
  if mode == 'auto' and not M.supports_auto(spec) then
    return choice, fallback or vim.o.background, mode, choice
  end
  return choice, effective, mode, choice
end

---@param spec atelier.ThemeSpec
---@param theme string|nil  Specific theme name to load (e.g. 'tokyonight-night'). nil = use spec.name.
---@param on_load fun(name: string)|nil  Global on_load hook from config.
---@param background 'dark'|'light'|nil Resolved mode; takes precedence over metadata.
---@return boolean ok, string? err
function M.load(spec, theme, on_load, background)
  local target = theme or spec.name

  if spec.before then
    local ok, err = pcall(spec.before, target)
    if not ok then
      return false, 'before hook failed: ' .. tostring(err)
    end
  end

  -- If the user declared a background for this variant, apply it BEFORE
  -- :colorscheme so the colorscheme can react to vim.o.background in its
  -- own setup. Clear colors_name first when background actually changes so
  -- Neovim's did_set_background does not wastefully re-execute the previous
  -- colorscheme (or let a fixed old theme clobber vim.o.background).
  local declared = background or M.declared_background(spec, target)
  if declared and vim.o.background ~= declared then
    vim.g.colors_name = nil
    vim.o.background = declared
  end

  local ok, err = pcall(vim.cmd.colorscheme, target)
  if not ok then
    return false, tostring(err)
  end

  if spec.after then
    local ok2, err2 = pcall(spec.after, target)
    if not ok2 then
      vim.schedule(function()
        vim.notify('[atelier] after hook failed: ' .. tostring(err2), vim.log.levels.WARN)
      end)
    end
  end

  if on_load then
    local ok3, err3 = pcall(on_load, target)
    if not ok3 then
      vim.schedule(function()
        vim.notify('[atelier] on_load failed: ' .. tostring(err3), vim.log.levels.WARN)
      end)
    end
  end

  return true
end

---Discover the theme variants a colorscheme exposes by scanning its colors/
---directory. Cached on the runtime entry by the caller.
---@param plugin_dir string|nil  Absolute path to the plugin root, or nil to scan rtp.
---@return string[]
function M.discover_themes(plugin_dir)
  local results = {}
  local seen = {}

  local function add(name)
    if not seen[name] then
      seen[name] = true
      results[#results + 1] = name
    end
  end

  if plugin_dir then
    local colors = vim.fs.joinpath(plugin_dir, 'colors')
    local handle = (vim.uv or vim.loop).fs_scandir(colors)
    if handle then
      while true do
        local name, _ = (vim.uv or vim.loop).fs_scandir_next(handle)
        if not name then break end
        local stripped = name:match('^(.+)%.lua$') or name:match('^(.+)%.vim$')
        if stripped then add(stripped) end
      end
    end
  else
    -- Built-in or rtp scan: use Neovim's own search.
    for _, file in ipairs(vim.api.nvim_get_runtime_file('colors/*.lua', true)) do
      local n = file:match('([^/]+)%.lua$')
      if n then add(n) end
    end
    for _, file in ipairs(vim.api.nvim_get_runtime_file('colors/*.vim', true)) do
      local n = file:match('([^/]+)%.vim$')
      if n then add(n) end
    end
  end

  table.sort(results)
  return results
end

---Apply only/except filters to a list of theme names.
---@param themes string[]
---@param spec atelier.ThemeSpec
---@return string[]
function M.filter(themes, spec)
  if #spec.only == 0 and #spec.except == 0 then return themes end
  local only_set = {}
  for _, n in ipairs(spec.only) do only_set[n] = true end
  local except_set = {}
  for _, n in ipairs(spec.except) do except_set[n] = true end

  local out = {}
  for _, n in ipairs(themes) do
    local pass = true
    if next(only_set) and not only_set[n] then pass = false end
    if except_set[n] then pass = false end
    if pass then out[#out + 1] = n end
  end
  return out
end

return M
