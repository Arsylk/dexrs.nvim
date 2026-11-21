local util = require("dexrs.util")
local M = {}

local exports = {} ---@type table<string, boolean>

--- Whether dir holds a report.json that dex-rs wrote (its "tool" is "dex-rs ...").
local function is_export(dir)
  local known = exports[dir]
  if known ~= nil then return known end
  local ok = false
  local fd = vim.uv.fs_open(vim.fs.joinpath(dir, "report.json"), "r", 420)
  if fd then
    local head = vim.uv.fs_read(fd, 512, 0) or ""
    vim.uv.fs_close(fd)
    ok = head:find('"tool"%s*:%s*"dex%-rs') ~= nil
  end
  -- Only remember positive answers, so an export written later is found.
  if ok then exports[dir] = true end
  return ok
end

function M.root(path)
  local dir = vim.fs.dirname(util.absolute(path))
  while dir do
    if is_export(dir) then
      return dir
    end
    local parent = vim.fs.dirname(dir)
    if parent == dir then break end
    dir = parent
  end
end

function M.source(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if vim.bo[buf].buftype ~= "" or not (name:match("%.java$") or name:match("%.kt$")) then
    return
  end
  local file = util.absolute(name)
  if vim.uv.fs_stat(file .. ".map") then
    return M.root(file), file
  end
end

function M.context()
  local buf = vim.api.nvim_get_current_buf()
  local root, file = M.source(buf)
  local smali = vim.b[buf].dexrs_smali
  if smali then
    root = smali.root
  elseif not root then
    local cwd = util.absolute(vim.fn.getcwd())
    root = M.root(vim.fs.joinpath(cwd, "_"))
  end
  local win = vim.api.nvim_get_current_win()
  local pos = vim.api.nvim_win_get_cursor(win)
  local line = vim.api.nvim_get_current_line()
  local left, right = line:sub(1, pos[2]), line:sub(pos[2] + 1)
  local word = (left:match("[%w_$\128-\255]+$") or "") .. (right:match("^[%w_$\128-\255]+") or "")
  return {
    buf = buf, win = win, root = root, file = file, smali = smali,
    tick = vim.api.nvim_buf_get_changedtick(buf), pos = pos,
    request = { file = file, line = pos[1] - 1, col = pos[2], word = word },
  }
end

function M.current(ctx)
  return vim.api.nvim_get_current_win() == ctx.win and vim.api.nvim_get_current_buf() == ctx.buf
    and vim.api.nvim_buf_get_changedtick(ctx.buf) == ctx.tick
    and vim.deep_equal(vim.api.nvim_win_get_cursor(ctx.win), ctx.pos)
end

--- Jumps to loc (or to line loc.lnum of buf). With tag, the jump is also pushed on the tag
--- stack, so CTRL-T returns like after a tag jump.
function M.jump(loc, buf, tag)
  if not buf and (not loc.file or not loc.lnum or loc.lnum < 1) then return end
  if tag and tag ~= "" then
    local win = vim.api.nvim_get_current_win()
    local from = vim.fn.getpos(".")
    from[1] = vim.api.nvim_get_current_buf()
    vim.fn.settagstack(win, { items = { { tagname = tag, from = from } } }, "t")
  end
  -- A normal jump so CTRL-O returns to the caller, including across buffers.
  vim.cmd.normal({ args = { "m'" }, bang = true })
  if buf then
    vim.api.nvim_set_current_buf(buf)
  elseif vim.api.nvim_buf_get_name(0) ~= loc.file then
    vim.cmd.edit({ args = { vim.fn.fnameescape(loc.file) }, mods = { hide = true } })
  end
  local row = math.min(loc.lnum, vim.api.nvim_buf_line_count(0))
  vim.api.nvim_win_set_cursor(0, { row, loc.col or 0 })
  vim.cmd.normal({ args = { "zv" }, bang = true })
end

return M
