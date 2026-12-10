-- Pure render: State (+ width, height, hovered row) → lines, highlights,
-- and a row-lookup table. No buffer access. Trivially testable.
--
-- Single-column flat list. Specs are folded by default; `l` unfolds and
-- `h` folds. Navigation uses `j`/`k` to move through selectable rows.
--
---@class atelier.PickerRow
---@field kind 'header'|'control'|'rule'|'filter'|'spec_header'|'theme'|'error'|'footer'|'info'|'spacer'
---@field spec_name string|nil
---@field theme string|nil
---@field rt atelier.ThemeRuntime|nil

---@class atelier.PickerView
---@field lines string[]
---@field highlights { line: integer, col_start: integer, col_end: integer, group: string }[]
---@field rows atelier.PickerRow[]
---@field controls { first: integer, count: integer, rows: table[][] }|nil  buffer lines reserved for the header strip

local Icons = require('atelier.ui.icons')
local Manager = require('atelier.manager')

local M = {}

local STATUS_GROUP = {
  installed  = 'AtelierStatusOk',
  missing    = 'AtelierStatusMissing',
  installing = 'AtelierStatusBusy',
  updating   = 'AtelierStatusBusy',
  failed     = 'AtelierStatusErr',
  unknown    = 'AtelierSubtle',
}

local STATUS_LABEL = {
  installed  = '',
  missing    = 'missing',
  installing = 'installing',
  updating   = 'updating',
  failed     = 'failed',
  unknown    = '',
}

local BASE_CHROME = 3 -- top rule + bottom rule + footer (plus header control rows)

---@param needle string lowercased
---@param haystack string
---@return boolean
local function matches(needle, haystack)
  if needle == '' then return true end
  return haystack:lower():find(needle, 1, true) ~= nil
end

---Given a variant name, return the declared background mode (if any).
---@param spec atelier.ThemeSpec
---@param variant string
---@return 'dark'|'light'|nil
function M.background_of(spec, variant)
  if spec.backgrounds then
    local b = spec.backgrounds[variant]
    if b == 'dark' or b == 'light' then return b end
  end
  if spec.background == 'dark' or spec.background == 'light' then
    return spec.background
  end
  return nil
end

local strwidth = vim.api.nvim_strwidth

local function pad_to_width(s, w)
  local dw = strwidth(s)
  if dw >= w then return s end
  return s .. string.rep(' ', w - dw)
end

local function truncate_cells(s, max_cells)
  if max_cells <= 0 then return '' end
  if strwidth(s) <= max_cells then return s end
  if max_cells <= 1 then return vim.fn.strcharpart(s, 0, max_cells) end
  return vim.fn.strcharpart(s, 0, max_cells - 1) .. '…'
end

local function short_source(spec)
  if spec.builtin then return 'builtin' end
  local source = spec.url or spec.source or spec.name
  local short = source:match('github%.com[/:]([^/]+/[^/]+)$')
    or source:match('github%.com[/:]([^/]+/[^/]+)%.git$')
    or source
  return (short:gsub('%.git$', ''))
end

---Render only the single contextual footer line and its relative highlights.
---Used both by M.render() and by Window:refresh_info() on CursorMoved.
---@param state atelier.State
---@param width integer
---@param hovered atelier.PickerRow|nil
---@return string line, { col_start: integer, col_end: integer, group: string }[] highlights
function M.render_footer(state, width, hovered)
  local icons = Icons.active
  local ascii = icons == Icons.ascii
  width = width or 68

  local left_text, left_group = '', 'AtelierSubtle'
  local right_text, keycaps
  if state.ui.mode == 'filter' then
    left_text = 'filter'
    right_text = ascii and 'CR keep  Esc clear' or '↵ keep  Esc clear'
    keycaps = ascii and { 'CR', 'Esc' } or { '↵', 'Esc' }
  elseif state.ui.message then
    left_text = state.ui.message
    left_group = 'AtelierTheme'
    right_text = '? help'
    keycaps = { '?' }
  elseif state.ui.previewed then
    local active = state.ui.previewed
    left_text = ('preview %s %s'):format(icons.sep, active.theme)
    if active.mode then
      left_text = left_text .. ' ' .. icons.sep .. ' ' .. active.mode
    end
    left_group = 'AtelierPreview'
    right_text = ascii and 'CR apply  Esc cancel' or '↵ apply  Esc cancel'
    keycaps = ascii and { 'CR', 'Esc' } or { '↵', 'Esc' }
  else
    if hovered and hovered.rt then
      left_text = short_source(hovered.rt.spec)
    end
    right_text = ascii and 'Spc prev  CR apply  /  ?' or '␣ prev  ↵ apply  /  ?'
    keycaps = ascii and { 'Spc', 'CR', '/', '?' } or { '␣', '↵', '/', '?' }
  end

  local inner_w = math.max(1, width - 4)
  local rw = strwidth(right_text)
  local lw = strwidth(left_text)

  local footer_line
  local left_end_col = 2
  local right_start_col = nil

  if state.ui.message then
    -- Feedback messages have priority over trailing hints.
    if lw + 2 + rw <= inner_w then
      local gap = inner_w - lw - rw
      footer_line = '  ' .. left_text .. string.rep(' ', gap) .. right_text .. '  '
      left_end_col = 2 + #left_text
      right_start_col = 2 + #left_text + gap
    else
      local clipped = truncate_cells(left_text, inner_w)
      footer_line = '  ' .. clipped .. '  '
      left_end_col = 2 + #clipped
    end
  elseif rw <= inner_w then
    local max_left = inner_w - rw - 2
    if max_left >= 6 and lw > 0 then
      local clipped = truncate_cells(left_text, max_left)
      local gap = inner_w - strwidth(clipped) - rw
      footer_line = '  ' .. clipped .. string.rep(' ', gap) .. right_text .. '  '
      left_end_col = 2 + #clipped
      right_start_col = 2 + #clipped + gap
    else
      local gap = inner_w - rw
      footer_line = '  ' .. string.rep(' ', gap) .. right_text .. '  '
      right_start_col = 2 + gap
    end
  else
    local clipped = truncate_cells(right_text, inner_w)
    footer_line = '  ' .. clipped .. '  '
    right_start_col = 2
  end

  local hls = {
    { col_start = 0, col_end = -1, group = 'AtelierSubtle' },
  }
  if left_end_col > 2 and left_group ~= 'AtelierSubtle' then
    hls[#hls + 1] = { col_start = 2, col_end = left_end_col, group = left_group }
  end
  if right_start_col and keycaps then
    local cursor_col = right_start_col
    for _, cap in ipairs(keycaps) do
      local pos = footer_line:find(cap, cursor_col + 1, true)
      if pos then
        hls[#hls + 1] = { col_start = pos - 1, col_end = pos - 1 + #cap, group = 'AtelierKey' }
        cursor_col = pos - 1 + #cap
      end
    end
  end

  return footer_line, hls
end

---@param state atelier.State
---@param width integer
---@param height integer
---@param hovered atelier.PickerRow|nil
---@param opts { controls?: table[][], build_controls?: fun(total: integer, visible: integer): table[][], interactive?: boolean }|nil
---@return atelier.PickerView
function M.render(state, width, height, hovered, opts)
  opts = opts or {}
  local lines = {}
  local highlights = {}
  local rows = {}
  local icons = Icons.active
  local ascii = icons == Icons.ascii
  local filter = state.ui.filter
  width = width or 68
  height = height or 26
  local dw = strwidth

  local function push(line, row)
    lines[#lines + 1] = line
    rows[#rows + 1] = row
  end

  local function hl(group, line_idx, col_start, col_end)
    highlights[#highlights + 1] = {
      line = line_idx - 1,
      col_start = col_start,
      col_end = col_end,
      group = group,
    }
  end

  local function rule_line()
    return '  ' .. string.rep(icons.divider, math.max(0, width - 4))
  end

  if state.ui.help then
    local help = {
      { '  ATELIER ' .. icons.sep .. ' KEYS', 'AtelierTitle' },
      { rule_line(), 'AtelierDivider' },
      { '  <Space>   preview theme', 'AtelierSubtle', '<Space>' },
      { '  <CR>      apply & save  (or toggle group)', 'AtelierSubtle', '<CR>' },
      { '  h / l     fold / unfold group  (Tab toggles)', 'AtelierSubtle', 'h / l' },
      { '  zM / zR   fold / unfold all', 'AtelierSubtle', 'zM / zR' },
      { '  { / }     previous / next group', 'AtelierSubtle', '{ / }' },
      { '  /         filter themes  (<C-/> snacks)', 'AtelierSubtle', '/' },
      { '  b / a     toggle light/dark  /  auto mode', 'AtelierSubtle', 'b / a' },
      { '  I / U     install missing  /  update all', 'AtelierSubtle', 'I / U' },
      { rule_line(), 'AtelierDivider' },
      { '  ? / Esc   return', 'AtelierSubtle', '? / Esc' },
    }
    for _, entry in ipairs(help) do
      push(entry[1], { kind = 'info' })
      hl(entry[2], #lines, 0, -1)
      if entry[3] then
        hl('AtelierKey', #lines, 2, 2 + #entry[3])
      end
    end
    while #lines < height do push('', { kind = 'spacer' }) end
    return { lines = lines, highlights = highlights, rows = rows }
  end

  -- ── pre-compute spec_views (filter logic) ────────────────────────────
  local total_variants = 0
  local visible_variants = 0
  local spec_views = {}

  for _, rt in ipairs(state.themes) do
    local variants = Manager.discover(state, rt)
    local theme_list = (#variants > 0) and variants or { rt.spec.name }
    total_variants = total_variants + #theme_list

    local matching = {}
    if filter == '' then
      matching = theme_list
    else
      local spec_matches = matches(filter, rt.spec.name)
      for _, t in ipairs(theme_list) do
        if spec_matches or matches(filter, t) then
          matching[#matching + 1] = t
        end
      end
    end

    visible_variants = visible_variants + #matching
    spec_views[#spec_views + 1] = {
      rt = rt,
      variants = matching,
      visible = filter == '' or #matching > 0,
    }
  end

  -- ── unified header + clickable mode strip (line 1) ───────────────────
  local control_rows = opts.controls
  if not control_rows and opts.build_controls then
    control_rows = opts.build_controls(total_variants, visible_variants)
  end

  local chrome_rows = BASE_CHROME
  local controls
  if control_rows and #control_rows > 0 then
    controls = { first = #lines + 1, count = #control_rows, rows = control_rows }
    for i, segs in ipairs(control_rows) do
      if opts.interactive then
        push('', { kind = 'control', index = i })
      else
        local text = ''
        for _, seg in ipairs(segs) do
          hl(seg[2], #lines + 1, #text, #text + #seg[1])
          text = text .. seg[1]
        end
        push(text, { kind = 'control', index = i })
      end
    end
    chrome_rows = chrome_rows + #control_rows
  else
    local title = 'ATELIER'
    local count_str = filter ~= ''
      and ('  %d/%d'):format(visible_variants, total_variants)
      or ('  %d'):format(total_variants)
    push('  ' .. title .. count_str, { kind = 'header' })
    hl('AtelierTitle', #lines, 2, 2 + #title)
    hl('AtelierSubtle', #lines, 2 + #title, -1)
    chrome_rows = chrome_rows + 1
  end

  push(rule_line(), { kind = 'rule' })
  hl('AtelierDivider', #lines, 2, -1)

  -- Contextual inline filter row (only rendered while filtering).
  local show_filter = state.ui.mode == 'filter' or filter ~= ''
  if show_filter then
    local prompt = '  /'
    local cursor = state.ui.mode == 'filter' and (ascii and '_' or '█') or ''
    push(prompt .. filter .. cursor, { kind = 'filter' })
    hl('AtelierFilterPrompt', #lines, 2, 3)
    if #filter > 0 then
      hl('AtelierTheme', #lines, 3, 3 + #filter)
    end
    if cursor ~= '' then
      hl('AtelierFilterCursor', #lines, 3 + #filter, -1)
    end
    chrome_rows = chrome_rows + 1
  end

  -- ── body ─────────────────────────────────────────────────────────────
  local body_budget = math.max(4, height - chrome_rows)
  local body_first_line = #lines + 1

  for _, sv in ipairs(spec_views) do
    if sv.visible then
      local rt = sv.rt
      local expanded = rt.expanded
      if expanded == nil then expanded = false end
      if filter ~= '' and #sv.variants > 0 then expanded = true end

      -- Clean group header: `  ▸ name                         3  `
      local fold_glyph = expanded and icons.expanded or icons.collapsed
      local left = '  ' .. fold_glyph .. ' ' .. rt.spec.name
      local status_label = STATUS_LABEL[rt.status] or ''
      local right_text = status_label ~= '' and status_label or tostring(#sv.variants)
      local right_group = status_label ~= ''
        and (STATUS_GROUP[rt.status] or 'AtelierSubtle')
        or 'AtelierSubtle'
      local right = right_text .. '  '

      local pad_cols = math.max(1, width - dw(left) - dw(right))
      local header_line = left .. string.rep(' ', pad_cols) .. right

      push(header_line, { kind = 'spec_header', spec_name = rt.spec.name, rt = rt })
      local hdr_idx = #lines
      hl('AtelierGlyph', hdr_idx, 2, 2 + #fold_glyph)
      local name_start = 2 + #fold_glyph + 1
      hl('AtelierSpecHeader', hdr_idx, name_start, name_start + #rt.spec.name)
      local right_start = #header_line - #right
      hl(right_group, hdr_idx, right_start, right_start + #right_text)

      if rt.status == 'failed' and rt.error then
        local err_line = pad_to_width('    ' .. rt.error, width)
        push(err_line, { kind = 'error', spec_name = rt.spec.name, rt = rt })
        hl('AtelierStatusErr', #lines, 4, 4 + #rt.error)
      end

      if expanded then
        for _, theme in ipairs(sv.variants) do
          local is_current = (state.current.spec_name == rt.spec.name)
            and (state.current.theme == theme)
          local is_preview = state.ui.previewed
            and state.ui.previewed.spec_name == rt.spec.name
            and state.ui.previewed.theme == theme
          local marker = ' '
          local marker_group = 'AtelierCurrent'
          local name_group = 'AtelierTheme'
          if is_preview then
            marker = icons.preview
            marker_group = 'AtelierPreview'
            name_group = 'AtelierPreview'
          elseif is_current then
            marker = icons.current
            name_group = 'AtelierCurrent'
          end

          local t_left = '    ' .. marker .. ' ' .. theme
          local bg = M.background_of(rt.spec, theme)
          local t_right = bg and (bg .. '  ') or '  '

          local t_pad = math.max(1, width - dw(t_left) - dw(t_right))
          local line = t_left .. string.rep(' ', t_pad) .. t_right

          push(line, { kind = 'theme', spec_name = rt.spec.name, theme = theme, rt = rt })
          local idx = #lines

          local marker_start = 4
          hl(marker_group, idx, marker_start, marker_start + #marker)
          local t_name_start = marker_start + #marker + 1
          hl(name_group, idx, t_name_start, t_name_start + #theme)
          if bg then
            local bg_start = #line - #t_right
            hl('AtelierThemeBg', idx, bg_start, bg_start + #bg)
          end
        end
      end
    end
  end

  if visible_variants == 0 then
    push('    No themes match this filter.', { kind = 'info' })
    hl('AtelierSubtle', #lines, 4, -1)
  end

  -- Pad body to budget for stable footer position.
  while (#lines - body_first_line + 1) < body_budget do
    push('', { kind = 'spacer' })
  end

  -- ── single contextual footer ─────────────────────────────────────────
  push(rule_line(), { kind = 'rule' })
  hl('AtelierDivider', #lines, 2, -1)

  local footer_line, footer_hls = M.render_footer(state, width, hovered)
  push(footer_line, { kind = 'footer' })
  local footer_idx = #lines
  for _, h in ipairs(footer_hls) do
    hl(h.group, footer_idx, h.col_start, h.col_end)
  end

  return {
    lines = lines,
    highlights = highlights,
    rows = rows,
    controls = controls,
  }
end

---Toggle the fold state of one spec.
---@param state atelier.State
---@param spec_name string
function M.toggle_fold(state, spec_name)
  local rt = state.by_name[spec_name]
  if rt then
    if rt.expanded == nil then rt.expanded = false end
    rt.expanded = not rt.expanded
    state.bus:emit('state_changed')
  end
end

---@param state atelier.State
---@param spec_name string
---@param expanded boolean
function M.set_fold(state, spec_name, expanded)
  local rt = state.by_name[spec_name]
  if rt and rt.expanded ~= expanded then
    rt.expanded = expanded
    state.bus:emit('state_changed')
  end
end

---@param state atelier.State
---@param expanded boolean
function M.set_all_folds(state, expanded)
  for _, rt in ipairs(state.themes) do
    rt.expanded = expanded
  end
  state.bus:emit('state_changed')
end

---Find a variant of `spec` that the user has explicitly declared as having
---background `mode`. Returns the variant name or nil.
---@param spec atelier.ThemeSpec
---@param mode 'dark'|'light'
---@return string|nil
function M.find_variant_for(spec, mode)
  if spec.backgrounds then
    for variant, m in pairs(spec.backgrounds) do
      if m == mode then return variant end
    end
  end
  if spec.background == mode then
    return spec.name
  end
  return nil
end

return M
