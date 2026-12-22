local require = require("flash.require")

local Config = require("flash.config")
local Labeler = require("flash.labeler")
local Repeat = require("flash.repeat")
local Util = require("flash.util")

local M = {}

---@alias Flash.Char.Motion "'f'" | "'F'" | "'t'" | "'T'"
M.motion = "f" ---@type Flash.Char.Motion
M.char = nil ---@type string?
M.jumping = false
M.state = nil ---@type Flash.State?
M.jump_labels = false

---@type table<Flash.Char.Motion, Flash.State.Config>
M.motions = {
  f = { label = { after = { 0, 0 }, before = false } },
  t = {},
  F = {
    jump = { inclusive = false },
    search = { forward = false },
    label = { after = { 0, 0 }, before = false },
  },
  T = {
    jump = { inclusive = false },
    search = { forward = false },
    label = { before = true, after = false },
  },
}

function M.new()
  local State = require("flash.state")
  local opts = Config.get({
    mode = "char",
    labeler = M.labeler,
    search = {
      multi_window = false,
      mode = M.mode(M.motion),
      max_length = 1,
    },
    prompt = {
      enabled = false,
    },
  }, M.motions[M.motion])

  -- never show the current match label
  opts.highlight.groups.current = M.motion:lower() == "f" and opts.highlight.groups.label or opts.highlight.groups.match

  -- exclude the motion labels so we can use them for next/prev
  opts.labels = opts.labels:gsub(M.motion:lower(), "")
  opts.labels = opts.labels:gsub(M.motion:upper(), "")
  return State.new(opts)
end

function M.labeler(matches, state)
  if M.jump_labels then
    if not state._labeler then
      state._labeler = Labeler.new(state)
    end
    state._labeler:update()
  else
    -- set to empty label, so that the character will just be highlighted
    for _, m in ipairs(matches) do
      m.label = ""
    end
  end
end

---@param motion Flash.Char.Motion
function M.mode(motion)
  ---@param c string
  return function(c)
    c = c:gsub("\\", "\\\\")
    local pattern ---@type string
    if motion == "t" then
      pattern = "\\m.\\ze\\V" .. c
    elseif motion == "T" then
      pattern = "\\V" .. c .. "\\zs\\m."
    else
      pattern = "\\V" .. c
    end
    if not Config.get("char").multi_line then
      local pos = vim.api.nvim_win_get_cursor(0)
      pattern = ("\\%%%dl"):format(pos[1]) .. pattern
    end

    return pattern
  end
end

function M.visible()
  return M.state and M.state.visible
end

function M.setup()
  Repeat.setup()

  local keys = {}

  for k, v in pairs(Config.modes.char.keys) do
    if vim.g.mapleader ~= v and vim.g.maplocalleader ~= v then
      keys[type(k) == "number" and v or k] = v
    end
  end

  -- don't override ;, mappings if they exist
  for _, key in ipairs({ ";", "," }) do
    local mapping = vim.fn.maparg(key, "n", false, false)
    if keys[key] == key and mapping ~= "" then
      keys[key] = nil
    end
  end

  for _, key in ipairs({ "f", "F", "t", "T", ";", "," }) do
    if keys[key] then
      vim.keymap.set({ "n", "x", "o" }, keys[key], function()
        M.jumping = true
        local autohide = Config.get("char").autohide
        if Repeat.is_repeat then
          M.jump_labels = false -- never show jump labels when repeating
          -- INFO:
          -- If we use "dta" to delete till "a", then use "fa" to move found "a"
          -- the dot repeat will use "dfa" instead of "dta". This line will fix
          -- this
          M.motion = M.motion_in_op
          M.state = M.new()
          M.state:hide()
          -- INFO:
          -- If we use "dta" to delete till "a", then use "tb" to move till "b"
          -- the dot repeat will use "dtb" instead of "dta". This line will fix
          -- this.
          M.state:update({ pattern = M.char_in_op })
          M.state:jump({ count = vim.v.count1 })
        else
          local mode = vim.fn.mode("1")
          M.jump(key)
          if mode:find("no") then
            M.motion_in_op = M.motion
            M.char_in_op = M.char
          end
        end
        vim.schedule(function()
          M.jumping = false
          if M.state and autohide then
            M.state:hide()
          end
        end)
      end, {
        silent = true,
      })
    end
  end

  if vim.fn.has("nvim-0.13") == 1 then
    for _, key in ipairs({ "f", "t" }) do
      if keys[key] then
        vim.keymap.set("n", "zq" .. keys[key], function()
          M.zq(key)
        end, { silent = true })
      end
    end
  end

  vim.api.nvim_create_autocmd({ "BufLeave", "CursorMoved", "InsertEnter" }, {
    group = vim.api.nvim_create_augroup("flash_char", { clear = true }),
    callback = function(event)
      local hide = event.event == "InsertEnter" or not M.jumping
      if hide and M.state then
        M.state:hide()
      end
    end,
  })

  vim.on_key(function(key)
    if M.state and key == Util.ESC and (vim.fn.mode() == "n" or vim.fn.mode() == "v") then
      M.state:hide()
    end
  end)
end

function M.parse(key)
  ---@class Flash.Char.Parse
  local ret = {
    jump = M.next,
    actions = {}, ---@type table<string, fun()>
    getchar = false,
  }
  -- repeat last search when hitting the same key
  -- don't repeat when executing a macro
  if
    M.visible()
    and vim.fn.reg_executing() == ""
    and vim.fn.reg_recording() == ""
    and M.motion:lower() == key:lower()
  then
    ret.actions = M.actions(M.motion)
    if ret.actions[key] then
      ret.jump = ret.actions[key]
      return ret
    else
      -- no action defined, so clear the state
      M.motion = ""
    end
  end

  -- different motion, clear the state
  if M.motions[key] and M.motion ~= key then
    if M.state then
      M.state:hide()
    end
    M.motion = key
  end

  ret.actions = M.actions(M.motion)

  if M.motions[key] then
    ret.getchar = true
  else -- ;,
    ret.jump = ret.actions[key] or M.next
  end

  return ret
end

---@param motion Flash.Char.Motion
---@return table<string, fun()>
function M.actions(motion)
  local ret = Config.get("char").char_actions(motion)
  for key, value in pairs(ret) do
    ret[key] = M[value]
  end
  return ret
end

local mc_ns = vim.api.nvim_create_namespace("nvim.multicursor")

---@return boolean
local function has_multicursor()
  if vim.fn.has("nvim-0.13") ~= 1 then
    return false
  end
  return #vim.api.nvim_buf_get_extmarks(0, mc_ns, 0, -1, { limit = 1 }) > 0
end

---@return boolean
local function direct_multicursor_enabled()
  if vim.fn.has("nvim-0.13") ~= 1 then
    return false
  end
  if vim.fn.mode(true) ~= "n" then
    return false
  end
  if vim.v.cascading then
    return true
  end
  return has_multicursor() and vim.bo.follow == true
end

---@param line string
---@param col integer 0-based byte column
---@param offset integer character offset
---@return integer?
local function shift_col(line, col, offset)
  local char_idx = vim.fn.charidx(line, col)
  if char_idx < 0 then
    return nil
  end
  local target = vim.fn.byteidx(line, char_idx + offset)
  return target >= 0 and target or nil
end

---@param char string
---@param forward boolean
---@param count integer
---@return table|nil
local function find_char(char, forward, count)
  local start = vim.api.nvim_win_get_cursor(0)
  local pattern = "\\C\\V" .. vim.fn.escape(char, "\\")
  local flags = forward and "W" or "bW"
  local stopline = Config.get("char").multi_line and 0 or start[1]
  local row, col = start[1], start[2]
  local match
  for _ = 1, count do
    vim.api.nvim_win_set_cursor(0, { row, col })
    local ok, pos = pcall(vim.fn.searchpos, pattern, flags, stopline)
    if not ok or pos[1] == 0 then
      break
    end
    match = { pos[1], pos[2] - 1 }
    row, col = match[1], match[2]
  end
  vim.api.nvim_win_set_cursor(0, start)
  return match
end

---@param match table
---@param motion string
---@param forward boolean
---@return table|nil
local function char_target(match, motion, forward)
  if motion:lower() ~= "t" then
    return match
  end
  local line = vim.api.nvim_buf_get_lines(0, match[1] - 1, match[1], false)[1]
  if not line then
    return nil
  end
  local col = shift_col(line, match[2], forward and -1 or 1)
  return col and { match[1], col } or nil
end

---@param key string
function M.zq(key)
  if vim.fn.has("nvim-0.13") ~= 1 or (key ~= "f" and key ~= "t") then
    return
  end
  local char = Util.get_char()
  if not char then
    return
  end
  local start = vim.api.nvim_win_get_cursor(0)
  local seen = {}
  local positions = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, mc_ns, 0, -1, {})) do
    seen[mark[2] .. ":" .. mark[3]] = true
  end
  local function add(pos)
    local id = pos[1] .. ":" .. pos[2]
    if not seen[id] then
      seen[id] = true
      positions[#positions + 1] = { pos[1] - 1, pos[2] }
    end
  end
  add(start)
  local forward = key == "f" or key == "t"
  local row, col = start[1], start[2]
  while true do
    vim.api.nvim_win_set_cursor(0, { row, col })
    local match = find_char(char, forward, 1)
    if not match then
      break
    end
    local target = char_target(match, key, forward)
    if not target then
      break
    end
    add(target)
    if key:lower() == "t" then
      row, col = match[1], match[2]
    else
      row, col = target[1], target[2]
    end
  end
  vim.api.nvim_win_set_cursor(0, start)
  for _, pos in ipairs(positions) do
    vim.api.nvim_buf_set_extmark(0, mc_ns, pos[1], pos[2], {})
  end
end

---@param key string
---@return boolean
local function jump_multicursor(key)
  local cascading = vim.v.cascading == true
  if M.motions[key] then
    local prev_motion, prev_char = M.motion, M.char
    if not cascading then
      M.motion = key
    end
    local char
    if cascading then
      char = vim.fn.getcharstr(0)
      if char == "" then
        char = M.char
      end
    else
      char = Util.get_char()
      if not char then
        M.motion, M.char = prev_motion, prev_char
        return true
      end
      M.multicursor_count = vim.v.count1
    end
    M.char = char
  elseif key == ";" or key == "," then
    if not M.motion or not M.char then
      return false
    end
    if not cascading then
      M.multicursor_count = vim.v.count1
    end
  else
    return false
  end
  if not M.motion or not M.char or not M.motions[M.motion] then
    return false
  end
  local base_forward = M.motion == "f" or M.motion == "t"
  local forward = base_forward
  if key == "," then
    forward = not forward
  end
  local count = vim.v.count1
  if cascading and vim.v.count == 0 then
    count = M.multicursor_count or 1
  end
  local match = find_char(M.char, forward, count)
  if not match then
    if M.state then
      M.state:hide()
    end
    return true
  end
  local target = char_target(match, M.motion, forward)
  if target then
    vim.api.nvim_win_set_cursor(0, target)
  end
  if M.state then
    M.state:hide()
  end
  return true
end

function M.jump(key)
  if direct_multicursor_enabled() and jump_multicursor(key) then
    return
  end
  local parsed = M.parse(key)
  if not M.motion then
    return
  end

  local is_op = vim.fn.mode(true):sub(1, 2) == "no"

  -- always re-calculate when not visible
  M.state = M.visible() and M.state or M.new()

  -- get a new target
  if parsed.getchar or not M.char then
    local char = M.state:get_char()
    if char then
      M.char = char
    else
      return M.state:hide()
    end
  end

  -- HACK: When the motion is t or T, we need to set the current position as a valid target
  -- but only when we are not repeating
  M.current = M.motion:lower() == "t" and parsed.getchar

  -- update the state when needed
  if M.state.pattern:empty() then
    M.state:update({ pattern = M.char })
  end

  local do_first_jump = Config.get("char").jump.do_first_jump
  M.jump_labels = Config.get("char").jump_labels
  if do_first_jump then
    parsed.jump()
  end
  M.state:update({ force = true })

  if M.jump_labels then
    local autojump = Config.get("char").jump.autojump
    if
      autojump and #M.state.results == 1
      or autojump
        and #M.state.results == 2
        and M.motion:lower() == "f"
        and (M.state.results[1].pos == M.state.pos or M.state.results[2].pos == M.state.pos)
    then
      if not do_first_jump then
        -- jump here to be consistent with the autojump configuration
        parsed.jump()
      end
      M.state:hide()
      return M.state
    elseif
      #M.state.results == 0
      or #M.state.results == 1 and M.motion:lower() == "f" and M.state.results[1].pos == M.state.pos
    then
      M.state:hide()
      return M.state
    end
    parsed.actions[Util.CR] = function()
      return false
    end
    M.state:loop({
      restore = is_op,
      abort = function()
        Util.exit()
      end,
      jump_on_max_length = false,
      actions = parsed.actions,
    })
  else
    M.state:hide()
  end

  return M.state
end

M.current = false

function M.right()
  return M.state.opts.search.forward and M.next() or M.prev()
end

function M.left()
  return M.state.opts.search.forward and M.prev() or M.next()
end

function M.next()
  M.state:jump({
    count = vim.v.count1,
    forward = M.state.opts.search.forward,
    current = M.current,
  })
  M.current = false
  return true
end

function M.prev()
  M.state:jump({
    count = vim.v.count1,
    forward = not M.state.opts.search.forward,
    current = M.current,
  })
  M.current = false
  -- check if we should enable wrapping.
  if not M.state.opts.search.wrap then
    local before = M.state:find({ count = 1, forward = false })
    if before and (before.pos < M.state.pos) == M.state.opts.search.forward then
      M.state.opts.search.wrap = true
      M.state._labeler = nil
      M.state:update({ force = true })
    end
  end
  return true
end

return M
