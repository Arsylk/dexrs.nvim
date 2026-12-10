local dir = require("dexrs.dir")
local util = require("dexrs.util")
local M = {}

--- Matches a dexrs v0.2.0 on-demand cache view: `<cache>/v1/projects/<16-hex>/src/...`
---@param path? string
---@return string?
function M.cache_project_root(path)
  if not path or path == "" then return nil end
  local abs = util.absolute(path)
  return abs:match("^(.-/v1/projects/%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x)/src/")
end

function M.root(path)
  return M.cache_project_root(path) or dir.find_export_root(path)
end

function M.source(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if vim.bo[buf].buftype ~= "" or not (name:match("%.java$") or name:match("%.kt$")) then
    return
  end
  local file = util.absolute(name)
  local cache_root = M.cache_project_root(file)
  if cache_root then
    return cache_root, file
  end
  if vim.uv.fs_stat(file .. ".map") then
    return dir.find_export_root(file), file
  end
  local export_root = dir.find_export_root(file)
  if export_root then
    return export_root, file
  end
end

function M.context()
  local buf = vim.api.nvim_get_current_buf()
  local root, file = M.source(buf)
  local smali = vim.b[buf].dexrs_smali
  local dash = vim.b[buf].dexrs_dashboard
  local lsp_client = require("dexrs.lsp").get_client(root, buf)
  if smali then
    root = smali.root
  elseif dash and dash.root then
    root = dash.root
  elseif not root then
    if lsp_client and lsp_client.root_dir and lsp_client.root_dir ~= "" then
      root = lsp_client.root_dir
    else
      local cur = dir.current_dir(buf)
      root = M.cache_project_root(cur) or dir.find_export_root(cur)
      if not root then
        local child = dir.find_child_export(cur)
        if child then root = child end
      end
    end
  end
  local win = vim.api.nvim_get_current_win()
  local pos = vim.api.nvim_win_get_cursor(win)
  local line = vim.api.nvim_get_current_line()
  local left, right = line:sub(1, pos[2]), line:sub(pos[2] + 1)
  local word = (left:match("[%w_$\128-\255]+$") or "") .. (right:match("^[%w_$\128-\255]+") or "")
  return {
    buf = buf, win = win, root = root, file = file, smali = smali, dashboard = dash,
    lsp = lsp_client,
    uri = file and vim.uri_from_fname(file) or vim.uri_from_bufnr(buf),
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
