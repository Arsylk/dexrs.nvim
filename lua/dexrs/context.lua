-- Project root detection, cursor context, and navigation jumps for native `dexrs lsp`.
local util = require("dexrs.util")
local M = {}

--- Matches a dexrs on-demand cache view: `<cache>/v1/projects/<16-hex>/src/...`
---@param path? string
---@return string?
function M.cache_project_root(path)
  if not path or path == "" then return nil end
  local abs = util.absolute(path)
  return abs:match("^(.-/v1/projects/%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x)/src/")
end

--- Walk ancestors for a `dexrs export` directory (`report.json` produced by `dex-rs`).
---@param path? string
---@return string?
function M.find_export_root(path)
  if not path or path == "" then return nil end
  local abs = util.absolute(path)
  local st = vim.uv.fs_stat(abs)
  local cur = (st and st.type == "directory") and abs or vim.fs.dirname(abs)
  while cur do
    local fd = vim.uv.fs_open(vim.fs.joinpath(cur, "report.json"), "r", 420)
    if fd then
      local head = vim.uv.fs_read(fd, 512, 0) or ""
      vim.uv.fs_close(fd)
      if head:find('"tool"%s*:%s*"dex%-rs') then
        return cur
      end
    end
    local parent = vim.fs.dirname(cur)
    if parent == cur then break end
    cur = parent
  end
  return nil
end

--- Return the directory associated with `buf` (handling Oil buffers, files, and cwd).
---@param buf? integer
---@return string
function M.current_dir(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(buf)
  if name:match("^oil://") then
    local ok, oil = pcall(require, "oil")
    if ok and oil.get_current_dir then
      local d = oil.get_current_dir(buf)
      if d and d ~= "" then return util.absolute(d) end
    end
    return util.absolute(name:gsub("^oil://", ""))
  end
  if name ~= "" and vim.bo[buf].buftype == "" then
    local abs = util.absolute(name)
    local st = vim.uv.fs_stat(abs)
    return (st and st.type == "directory") and abs or vim.fs.dirname(abs)
  end
  return util.absolute(vim.fn.getcwd())
end

function M.root(path)
  return M.cache_project_root(path) or M.find_export_root(path)
end

function M.source(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if vim.bo[buf].buftype ~= "" or not (name:match("%.java$") or name:match("%.kt$")) then
    return
  end
  local file = util.absolute(name)
  local root = M.cache_project_root(file) or M.find_export_root(file)
  if root then
    return root, file
  end
  local lsp_client = require("dexrs.lsp").get_client(nil, buf)
  if lsp_client then
    return lsp_client.root_dir or vim.fs.dirname(file), file
  end
end

function M.context()
  local buf = vim.api.nvim_get_current_buf()
  local root, file = M.source(buf)
  local smali = vim.b[buf].dexrs_smali
  local lsp_client = require("dexrs.lsp").get_client(root, buf)
  if smali then
    root = smali.root
  elseif not root and lsp_client and lsp_client.root_dir and lsp_client.root_dir ~= "" then
    root = lsp_client.root_dir
  end
  local win = vim.api.nvim_get_current_win()
  local pos = vim.api.nvim_win_get_cursor(win)
  local line = vim.api.nvim_get_current_line()
  local left, right = line:sub(1, pos[2]), line:sub(pos[2] + 1)
  local word = (left:match("[%w_$\128-\255]+$") or "") .. (right:match("^[%w_$\128-\255]+") or "")
  return {
    buf = buf,
    win = win,
    root = root,
    file = file,
    smali = smali,
    lsp = lsp_client,
    uri = file and vim.uri_from_fname(file) or vim.uri_from_bufnr(buf),
    tick = vim.api.nvim_buf_get_changedtick(buf),
    pos = pos,
    request = { file = file, line = pos[1] - 1, col = pos[2], word = word },
  }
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
