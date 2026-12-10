-- Config defaults + normalization. Runs once at setup(); all other modules
-- read the normalized form (atelier.Config) and never see the raw user input.
--
---@class atelier.ThemeSpec
---@field name string         User-visible label and (after sanitization) install dir name. Defaults to the repo basename minus .git/.nvim; can be overridden via the `name` field on a table spec.
---@field url string|nil      Git URL, or nil for built-ins / already-installed colorschemes.
---@field source string       The original spec ('owner/repo', a name, or an absolute path).
---@field branch string|nil   Branch / tag / commit to check out.
---@field only string[]       Theme whitelist. Empty = allow all themes the colorscheme exposes.
---@field except string[]     Theme blacklist.
---@field before fun(name: string)|nil  Per-spec hook fired before :colorscheme.
---@field after  fun(name: string)|nil  Per-spec hook fired after :colorscheme.
---@field local_path string|nil         If the spec is an absolute path, the path itself; manager skips git for these.
---@field builtin boolean               True if this is a Neovim built-in colorscheme (no install needed).
---@field auto boolean               Explicit support for both vim.o.background values on the same colorscheme.
---@field background 'dark'|'light'|nil Optional declaration of which `:set background` value this spec expects. When set, the loader applies it before `:colorscheme`. Purely user-declared — atelier never guesses.
---@field backgrounds table<string, 'dark'|'light'>|nil  Per-variant override map keyed by variant name. Wins over `background` for the matched variant.

---@class atelier.Config
---@field themes atelier.ThemeSpec[]
---@field install_on_setup boolean
---@field parallel integer
---@field preview_delay_ms integer Deprecated compatibility option; the built-in picker previews explicitly with <Space>.
---@field persist boolean
---@field activity boolean
---@field data_dir string
---@field on_load fun(name: string)|nil
---@field mode 'auto'|'dark'|'light' Default preference when no saved mode exists.
---@field theme_preview boolean Opt-in live cursor preview in external pickers (Snacks). Default false so themes stay unloaded until selected.
---@field desktop_provider table|nil Optional appearance provider with start(callback) -> stop.

local M = {}

---@type atelier.Config
M.defaults = {
  themes = {},
  install_on_setup = false,
  parallel = 4,
  preview_delay_ms = 120, -- deprecated; retained so existing configs keep normalizing cleanly
  persist = true,
  mode = 'auto',
  theme_preview = false,
  activity = false,
  data_dir = '', -- resolved in normalize() so tests can stub vim.fn.stdpath
  on_load = nil,
}

-- Built-in colorschemes that ship with Neovim. We keep this list short and
-- conservative; anything not here is treated as a remote spec unless it
-- looks like an absolute path.
local BUILTINS = {
  default = true,
  habamax = true,
  industry = true,
  lunaperche = true,
  retrobox = true,
  slate = true,
  sorbet = true,
  vim = true,
  wildcharm = true,
  zaibatsu = true,
  -- Light side
  delek = true,
  morning = true,
  peachpuff = true,
  quiet = true,
  shine = true,
  zellner = true,
}

---@param s string
---@return boolean
local function is_absolute_path(s)
  return s:sub(1, 1) == '/' or s:sub(1, 2) == '~/'
end

---@param source string
---@return string
local function basename(source)
  return source:match('([^/]+)$') or source
end

---Derive the normalized spec name without allocating a spec table.
---Returns nil for invalid raw entries.
---@param raw string|table
---@return string|nil
function M.spec_name(raw)
  local source, explicit
  if type(raw) == 'string' then
    source = raw
  elseif type(raw) == 'table' then
    source = raw[1]
    if type(source) ~= 'string' then return nil end
    if type(raw.name) == 'string' and raw.name ~= '' then
      explicit = raw.name
    end
  else
    return nil
  end

  if explicit then return explicit end

  local base = basename(source):gsub('%.git$', '')
  local stripped = base:gsub('%.nvim$', '')
  if stripped == '' then stripped = base end

  if (stripped == 'nvim' or stripped == 'vim') and source:find('/', 1, true) then
    local owner = source:match('^([^/]+)/')
    if owner and owner ~= '' then
      return owner .. '-' .. stripped
    end
  end
  return stripped
end

---@param raw string|table
---@return atelier.ThemeSpec
function M.normalize_one(raw)
  local source
  local extra = {}

  if type(raw) == 'string' then
    source = raw
  elseif type(raw) == 'table' then
    source = raw[1]
    if type(source) ~= 'string' then
      error('[atelier] theme spec table must have its source string as element [1]')
    end
    extra = raw
  else
    error('[atelier] theme spec must be a string or table, got ' .. type(raw))
  end

  local name = M.spec_name(raw)

  -- Validate background declarations early so a typo blows up at setup()
  -- rather than silently doing nothing at load time.
  local background = extra.background
  if background ~= nil and background ~= 'dark' and background ~= 'light' then
    error("[atelier] background must be 'dark' or 'light', got " .. tostring(background))
  end
  local backgrounds
  if extra.backgrounds ~= nil then
    if type(extra.backgrounds) ~= 'table' then
      error('[atelier] backgrounds must be a table mapping variant -> "dark"|"light"')
    end
    backgrounds = {}
    for variant, mode in pairs(extra.backgrounds) do
      if mode ~= 'dark' and mode ~= 'light' then
        error(("[atelier] backgrounds[%s] must be 'dark' or 'light', got %s"):format(
          tostring(variant), tostring(mode)))
      end
      backgrounds[variant] = mode
    end
  end

  local spec = {
    name = name,
    source = source,
    branch = extra.branch,
    only = extra.only or {},
    except = extra.except or {},
    before = extra.before,
    after = extra.after,
    builtin = false,
    local_path = nil,
    url = nil,
    background = background,
    backgrounds = backgrounds,
    auto = extra.auto == true,
  }

  if BUILTINS[source] then
    spec.builtin = true
  elseif is_absolute_path(source) then
    spec.local_path = source:gsub('^~', vim.env.HOME or '')
  elseif source:match('^[%w%-_%.]+/[%w%-_%.]+$') then
    spec.url = 'https://github.com/' .. source .. '.git'
  else
    -- Bare name with no slash and not a builtin: assume it's a colorscheme
    -- already on the runtimepath (installed by another plugin manager).
    spec.builtin = true
  end

  return spec
end

---Normalize the user's setup() table into a frozen Config.
---@param user table|nil
---@return atelier.Config
function M.normalize(user)
  user = user or {}

  -- Allow `setup({ 'foo/bar', 'baz/qux' })` shorthand: array-style at the
  -- top level is treated as the themes list.
  local themes_raw
  if user.themes then
    themes_raw = user.themes
  elseif #user > 0 then
    themes_raw = user
  else
    themes_raw = {}
  end

  local themes = {}
  for i, raw in ipairs(themes_raw) do
    local ok, spec = pcall(M.normalize_one, raw)
    if ok then
      themes[#themes + 1] = spec
    else
      vim.schedule(function()
        vim.notify(('[atelier] theme #%d: %s'):format(i, spec), vim.log.levels.ERROR)
      end)
    end
  end

  local data_dir = user.data_dir
  if not data_dir or data_dir == '' then
    data_dir = vim.fs.joinpath(vim.fn.stdpath('data') --[[@as string]], 'atelier')
  end

  local mode = user.mode or M.defaults.mode
  if mode ~= 'auto' and mode ~= 'dark' and mode ~= 'light' then
    error("[atelier] mode must be 'auto', 'dark' or 'light'")
  end
  if user.desktop_provider ~= nil
    and (type(user.desktop_provider) ~= 'table' or type(user.desktop_provider.start) ~= 'function') then
    error('[atelier] desktop_provider must provide start(callback) -> stop')
  end

  ---@type atelier.Config
  local cfg = {
    themes = themes,
    install_on_setup = user.install_on_setup == true,
    parallel = math.max(1, tonumber(user.parallel) or M.defaults.parallel),
    preview_delay_ms = math.max(0, tonumber(user.preview_delay_ms) or M.defaults.preview_delay_ms),
    persist = user.persist ~= false,
    mode = mode,
    theme_preview = user.theme_preview == true,
    desktop_provider = user.desktop_provider,
    activity = user.activity == true,
    data_dir = data_dir,
    on_load = user.on_load,
  }

  return cfg
end

return M
