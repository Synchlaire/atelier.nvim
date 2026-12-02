-- Highlight groups for the picker.
--
-- Wing OS vocabulary: monochrome hierarchy carried by weight and underline,
-- color reserved for semantic feedback (status, current, preview). Every group
-- extracts foreground only (no background) so colorschemes that paint `bg` on
-- Function, WinSeparator, or CursorLine never turn the workshop into a stack
-- of colored bars — and transparent setups stay seamless.
--
-- All groups use `default = true` so user overrides (`nvim_set_hl`) win.
--
local M = {}

---@param hex integer
---@return number
local function luminance(hex)
  local function ch(shift)
    local c = bit.band(bit.rshift(hex, shift), 255) / 255
    return c <= 0.03928 and c / 12.92 or ((c + 0.055) / 1.055) ^ 2.4
  end
  return 0.2126 * ch(16) + 0.7152 * ch(8) + 0.0722 * ch(0)
end

---@param a integer
---@param b integer
---@return number
local function contrast(a, b)
  local la, lb = luminance(a), luminance(b)
  if la < lb then la, lb = lb, la end
  return (la + 0.05) / (lb + 0.05)
end

---Background the picker text sits on (float bg, else Normal, else a
---background-based guess).
---@return integer
local function surface_bg()
  for _, name in ipairs({ 'NormalFloat', 'Normal' }) do
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
    if ok and hl and hl.bg then return hl.bg end
  end
  return vim.o.background == 'light' and 0xffffff or 0x000000
end

---@param name string
---@param fallback integer|nil
---@return integer|nil
local function fg_of(name, fallback)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  if ok and hl and hl.fg then return hl.fg end
  return fallback
end

---First candidate whose foreground reads on the picker surface (contrast
--->= 4.5); otherwise the first defined foreground, else fallback.
---@param candidates string[]
---@param fallback integer|nil
---@return integer|nil
local function readable_fg(candidates, fallback)
  local bg = surface_bg()
  local first_fg
  for _, name in ipairs(candidates) do
    local fg = fg_of(name)
    if fg then
      first_fg = first_fg or fg
      if contrast(fg, bg) >= 4.5 then return fg end
    end
  end
  return first_fg or fallback
end

local GROUP = 'AtelierHighlights'

function M.setup()
  -- `:colorscheme` runs `hi clear`, which drops every group below, so rebuild
  -- on ColorScheme. One augroup with clear = true: no duplicate listeners.
  vim.api.nvim_create_augroup(GROUP, { clear = true })
  vim.api.nvim_create_autocmd('ColorScheme', {
    group = GROUP,
    callback = function() M.define() end,
  })
  M.define()
end

function M.define()
  local normal = fg_of('NormalFloat', fg_of('Normal'))
  local muted = readable_fg({ 'Comment', 'NonText', 'LineNr' }, normal)
  local accent = fg_of('DiagnosticOk', fg_of('String', normal))
  local info = fg_of('DiagnosticInfo', accent)
  local warn = fg_of('DiagnosticWarn', info)
  local err = fg_of('DiagnosticError', normal)

  local groups = {
    AtelierNormal        = { fg = normal },
    AtelierBorder        = { fg = muted },
    AtelierTitle         = { fg = normal, bold = true },
    AtelierSubtle        = { fg = muted },
    AtelierDivider       = { fg = muted },
    AtelierSpecHeader    = { fg = normal, bold = true },
    AtelierTheme         = { fg = normal },
    AtelierThemeBg       = { fg = muted },
    AtelierCurrent       = { fg = accent, bold = true },
    AtelierPreview       = { fg = info },
    AtelierGlyph         = { fg = muted },
    AtelierKey           = { fg = normal },
    AtelierStatusOk      = { fg = accent },
    AtelierStatusBusy    = { fg = warn },
    AtelierStatusErr     = { fg = err },
    AtelierStatusMissing = { fg = muted },
    AtelierFilterPrompt  = { fg = normal },
    AtelierFilterCursor  = { fg = normal, bold = true },
    -- Underline marks the active row without painting a solid bar.
    AtelierCursorLine    = { underline = true, sp = muted },
    -- Control strip. Active and preview states use weight + underline instead
    -- of reverse blocks so every theme stays calm and legible.
    AtelierControl       = { fg = normal },
    AtelierControlActive = { fg = normal, bold = true, underline = true },
    AtelierControlDraft  = { fg = info, bold = true, underline = true },
    -- Inline palette swatches (foreground-only samples of the active scheme).
    AtelierSwatch1       = { fg = fg_of('Function', normal) },
    AtelierSwatch2       = { fg = fg_of('String', normal) },
    AtelierSwatch3       = { fg = fg_of('Keyword', normal) },
    AtelierSwatch4       = { fg = fg_of('Type', normal) },
    AtelierSwatch5       = { fg = accent },
    AtelierSwatch6       = { fg = err },
  }

  for name, def in pairs(groups) do
    vim.api.nvim_set_hl(0, name, vim.tbl_extend('keep', def, { default = true }))
  end
end

return M
