-- Native extmark-backed header strip (title + count on the left, clickable
-- Light / Dark / Auto selector or live operation meter on the right).
--
-- Two halves:
--   * `M.model(state, width, opts)` is a pure description of the strip as
--     rows of `{ text, group, action }` segments.
--   * `M.attach/draw/detach` paint the same model directly with Neovim
--     extmarks (`virt_text_pos = 'overlay'`) over reserved blank lines and
--     dispatch mouse clicks via a buffer-local `<LeftMouse>` map. Zero
--     external plugin dependencies, zero global `vim.on_key` or `mouse` side
--     effects.
--
local Icons = require('atelier.ui.icons')

local M = {}

M.NS = vim.api.nvim_create_namespace('atelier.volt')

local MODES = {
  { 'light', 'Light' },
  { 'dark', 'Dark' },
  { 'auto', 'Auto' },
}

local VALID = { light = true, dark = true, auto = true }

---@type table<integer, table<integer, { col_start: integer, col_end: integer, actions: fun() }[]>>
local click_state = {}

---Return clickable regions indexed by 1-based line number for `buf`.
---@param buf integer
---@return table<integer, { col_start: integer, col_end: integer, actions: fun() }[]>|nil
function M.clickables(buf)
  return click_state[buf]
end

---@return integer
function M.row_count()
  return 1
end

---@param state atelier.State
---@return 'light'|'dark'|'auto' applied, 'light'|'dark'|'auto'|nil draft
function M.modes(state)
  local applied = state.current and state.current.mode
  if not VALID[applied] then
    applied = state.config and state.config.mode
  end
  if not VALID[applied] then applied = 'auto' end
  local draft = state.ui and state.ui.previewed and state.ui.previewed.mode
  if not VALID[draft] then draft = nil end
  return applied, draft
end

local strwidth = vim.api.nvim_strwidth

---Clip a row of segments to `width` display cells.
local function clip(row, width)
  local out, used = {}, 0
  for _, seg in ipairs(row) do
    local w = strwidth(seg[1])
    if used + w <= width then
      out[#out + 1] = seg
      used = used + w
    else
      local room = width - used
      if room > 0 then
        local text = vim.fn.strcharpart(seg[1], 0, room)
        out[#out + 1] = { text, seg[2], seg[3] }
      end
      break
    end
  end
  return out
end

local function segs_width(segs)
  local w = 0
  for _, seg in ipairs(segs) do w = w + strwidth(seg[1]) end
  return w
end

local function build_left(state, opts, include_count)
  local segs = {
    { '  ', 'AtelierNormal' },
    { 'ATELIER', 'AtelierTitle' },
  }
  if include_count and opts.total_variants ~= nil then
    local filter = state.ui and state.ui.filter or ''
    local count
    if filter ~= '' and opts.visible_variants ~= nil then
      count = ('  %d/%d'):format(opts.visible_variants, opts.total_variants)
    else
      count = ('  %d'):format(opts.total_variants)
    end
    segs[#segs + 1] = { count, 'AtelierSubtle' }
  end
  return segs
end

local function build_operation_right(op, compact)
  local ascii = Icons.active == Icons.ascii
  local segs = {}
  local label = ('%s %d/%d'):format((op.kind or 'busy'):upper(), op.completed or 0, op.total or 0)
  segs[#segs + 1] = { label, 'AtelierStatusBusy' }
  if not compact then
    local total = math.max(op.total or 0, 1)
    local filled = math.floor(10 * (op.completed or 0) / total)
    local meter = string.rep(ascii and '#' or '█', filled)
      .. string.rep(ascii and '.' or '░', 10 - filled)
    segs[#segs + 1] = { '  ' .. meter, 'AtelierStatusBusy' }
  end
  if (op.failed or 0) > 0 then
    segs[#segs + 1] = { ('  %d failed'):format(op.failed), 'AtelierStatusErr' }
  end
  segs[#segs + 1] = { '  ', 'AtelierNormal' }
  return segs
end

local function build_modes_right(applied, draft, full)
  local icons = Icons.active
  local segs = {}
  local gap = full and '  ' or ' '
  for i, m in ipairs(MODES) do
    if i > 1 then segs[#segs + 1] = { gap, 'AtelierNormal' } end
    local label = full and m[2] or m[2]:sub(1, 1)
    local text = label
    local group = 'AtelierControl'
    if m[1] == draft then
      text = full and (icons.preview .. ' ' .. label) or (icons.preview .. label)
      group = 'AtelierControlDraft'
    elseif m[1] == applied then
      text = full and (icons.current .. ' ' .. label) or (icons.current .. label)
      group = 'AtelierControlActive'
    end
    segs[#segs + 1] = { text, group, { kind = 'mode', mode = m[1] } }
  end
  segs[#segs + 1] = { '  ', 'AtelierNormal' }
  return segs
end

local function join_row(left, right, width)
  local pad = width - segs_width(left) - segs_width(right)
  local row = {}
  for _, s in ipairs(left) do row[#row + 1] = s end
  if pad > 0 then row[#row + 1] = { string.rep(' ', pad), 'AtelierNormal' } end
  for _, s in ipairs(right) do row[#row + 1] = s end
  return clip(row, width)
end

---@param state atelier.State
---@param width integer
---@param opts { interactive?: boolean, total_variants?: integer, visible_variants?: integer }|nil
---@return table[][] rows  each row is a list of { text, group, action|nil }
function M.model(state, width, opts)
  opts = opts or {}
  width = width or 68
  local applied, draft = M.modes(state)

  local op = state.operation
  local left = build_left(state, opts, true)
  local right
  if op then
    right = build_operation_right(op, false)
    if segs_width(left) + 2 + segs_width(right) > width then
      right = build_operation_right(op, true)
    end
    if segs_width(left) + 2 + segs_width(right) > width then
      left = build_left(state, opts, false)
    end
  else
    right = build_modes_right(applied, draft, true)
    if segs_width(left) + 2 + segs_width(right) > width then
      left = build_left(state, opts, false)
    end
    if segs_width(left) + 2 + segs_width(right) > width then
      right = build_modes_right(applied, draft, false)
    end
  end

  return { join_row(left, right, width) }
end

---@param win table atelier.Window
---@param action { kind: string, mode: string|nil, key: string|nil }
local function run_action(win, action)
  if action.kind == 'mode' then
    win:set_mode(action.mode)
  elseif action.kind == 'key' then
    win:invoke_key(action.key)
  end
end

local function find_click(clickables, col)
  for _, item in ipairs(clickables or {}) do
    if col >= item.col_start and (col < item.col_end or col == item.col_start) then
      return item
    end
  end
end

---Buffer-local mouse dispatch. Never changes 'mouse' or registers on_key.
local function map_mouse(win)
  local buf = win.buf
  local function click()
    local pos = vim.fn.getmousepos()
    if pos.winid ~= win.win then
      if pos.winid > 0 and vim.api.nvim_win_is_valid(pos.winid) then
        pcall(vim.api.nvim_set_current_win, pos.winid)
      end
      return
    end
    local lnum, col = pos.line, pos.wincol - 1
    local by_line = click_state[buf]
    local item = by_line and find_click(by_line[lnum], col)
    if item and type(item.actions) == 'function' then
      local ok, err = pcall(item.actions)
      if not ok then
        win.state.ui.message = ('Control failed: %s'):format(tostring(err))
        win.state.bus:emit('state_changed')
      end
      return
    end
    local row = win.rows[lnum]
    if row and (row.kind == 'theme' or row.kind == 'spec_header') then
      pcall(vim.api.nvim_win_set_cursor, win.win, { lnum, 2 })
    end
  end
  local opts = { buffer = buf, nowait = true, silent = true, desc = 'atelier: click' }
  vim.keymap.set('n', '<LeftMouse>', click, opts)
  vim.keymap.set('n', '<2-LeftMouse>', click, opts)
  for _, key in ipairs({ '<LeftDrag>', '<LeftRelease>', '<2-LeftRelease>' }) do
    vim.keymap.set('n', key, '<Nop>', opts)
  end
end

---@param win table atelier.Window
function M.attach(win)
  click_state[win.buf] = {}
  win._controls = true
  win._controls_sig = nil
  map_mouse(win)
end

local function controls_signature(first, rows)
  local parts = { tostring(first) }
  for _, row in ipairs(rows) do
    parts[#parts + 1] = '\n'
    for _, seg in ipairs(row) do
      local act = seg[3]
      parts[#parts + 1] = seg[1]
      parts[#parts + 1] = '\0'
      parts[#parts + 1] = seg[2] or ''
      parts[#parts + 1] = '\0'
      parts[#parts + 1] = act and ((act.kind or '') .. ':' .. (act.mode or act.key or '')) or ''
      parts[#parts + 1] = '\1'
    end
  end
  return table.concat(parts)
end

---Redraw (or clear, when the view has no strip, e.g. the help card).
---@param win table
---@param view atelier.PickerView
function M.draw(win, view)
  if not win._controls or not vim.api.nvim_buf_is_valid(win.buf) then return end
  if not view.controls then
    if win._controls_sig == false then return end
    pcall(vim.api.nvim_buf_clear_namespace, win.buf, M.NS, 0, -1)
    click_state[win.buf] = {}
    win._controls_sig = false
    return
  end

  local rows = view.controls.rows or M.model(win.state, win.width, { interactive = true })
  local first = view.controls.first
  local sig = controls_signature(first, rows)
  if win._controls_sig == sig then return end

  pcall(vim.api.nvim_buf_clear_namespace, win.buf, M.NS, 0, -1)
  local by_line = {}
  click_state[win.buf] = by_line
  win._controls_sig = sig

  for i, row in ipairs(rows) do
    local lnum = first + i - 1
    local virt_text = {}
    local line_clicks = {}
    local col = 0
    for _, seg in ipairs(row) do
      local text, group, action = seg[1], seg[2], seg[3]
      local w = strwidth(text)
      virt_text[#virt_text + 1] = { text, group }
      if action then
        local act = action
        line_clicks[#line_clicks + 1] = {
          col_start = col,
          col_end = col + w,
          actions = function() run_action(win, act) end,
        }
      end
      col = col + w
    end
    if #line_clicks > 0 then by_line[lnum] = line_clicks end
    pcall(vim.api.nvim_buf_set_extmark, win.buf, M.NS, lnum - 1, 0, {
      virt_text = virt_text,
      virt_text_pos = 'overlay',
    })
  end
end

---@param win table
function M.detach(win)
  if not win._controls then return end
  click_state[win.buf] = nil
  win._controls_sig = nil
  if vim.api.nvim_buf_is_valid(win.buf) then
    pcall(vim.api.nvim_buf_clear_namespace, win.buf, M.NS, 0, -1)
  end
  win._controls = nil
end

return M
