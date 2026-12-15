-- Zero-export live opening of .apk/.dex files and unpacked APK directories in `dexrs lsp`.
local config = require("dexrs.config")
local context = require("dexrs.context")
local util = require("dexrs.util")
local M = {}

local function cleanup_placeholder(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf) and vim.b[buf].dexrs_placeholder) then
    return
  end
  vim.b[buf].dexrs_placeholder = nil
  local cur_win = vim.api.nvim_get_current_win()
  local wins = vim.fn.win_findbuf(buf)
  for _, w in ipairs(wins) do
    if vim.api.nvim_win_is_valid(w) then
      vim.api.nvim_win_call(w, function()
        local alt = vim.fn.bufnr("#")
        if alt ~= -1 and alt ~= buf and vim.api.nvim_buf_is_valid(alt) and vim.bo[alt].buflisted then
          pcall(vim.api.nvim_win_set_buf, w, alt)
        else
          pcall(vim.cmd, "enew")
        end
      end)
    end
  end
  if vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  if vim.api.nvim_win_is_valid(cur_win) then
    pcall(vim.api.nvim_set_current_win, cur_win)
  end
end

local function plain(buf, file)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local filled = vim.api.nvim_buf_line_count(buf) > 1 or vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= ""
  if filled and not vim.b[buf].dexrs_placeholder then return end
  vim.b[buf].dexrs_placeholder = nil
  vim.api.nvim_buf_call(buf, function()
    vim.bo[buf].bufhidden = ""
    vim.bo[buf].buftype = ""
    vim.bo[buf].swapfile = vim.o.swapfile
    vim.bo[buf].readonly = false
    vim.bo[buf].modifiable = true
    vim.bo[buf].binary = true
    vim.cmd("silent keepalt read ++bin " .. vim.fn.fnameescape(file))
    vim.cmd("silent 1delete _")
    vim.bo[buf].modified = false
  end)
end

local function find_apks(dir_path)
  local apks, base, bundles = {}, nil, {}
  local xapk = require("dexrs.xapk")
  for name, kind in vim.fs.dir(dir_path) do
    if kind == "file" or kind == "link" then
      local p = vim.fs.joinpath(dir_path, name)
      if name:match("%.apk$") then
        apks[#apks + 1] = p
        if name == "base.apk" then base = p end
      elseif xapk.is_bundle(name) then
        bundles[#bundles + 1] = p
      end
    end
  end
  table.sort(apks)
  table.sort(bundles)
  return apks, base, bundles
end

local function has_dex(dir_path)
  local count = 0
  for name, kind in vim.fs.dir(dir_path) do
    if (kind == "file" or kind == "link") and name:match("%.dex$") then
      count = count + 1
    end
  end
  return count
end

--- Format a concise tag summary of active open options (target, plugins, flags).
---@param opts table
---@return string
local function format_open_tags(opts)
  local parts = { opts.target or "kotlin" }
  if opts.verify and opts.verify ~= "default" then
    parts[#parts + 1] = "verify=" .. opts.verify
  end
  if opts.plugins and #opts.plugins > 0 then
    parts[#parts + 1] = "plugins: " .. table.concat(opts.plugins, ",")
  end
  if opts.rename_short then parts[#parts + 1] = "rename-short" end
  if opts.no_tidy then parts[#parts + 1] = "no-tidy" end
  if opts.compose_plain and opts.target == "kotlin" then parts[#parts + 1] = "compose-plain" end
  if opts.export_all then parts[#parts + 1] = "export-all" end
  return table.concat(parts, ", ")
end

--- Open `input` directly in native `dexrs lsp` (zero-export), then open the package picker.
---@param input string
---@param opts_or_target? string|table target string ("kotlin"|"java") or options table from `form.build_open_opts`
function M.open_live(input, opts_or_target)
  local lsp = require("dexrs.lsp")
  local picker = require("dexrs.picker")
  local opts
  if type(opts_or_target) == "table" then
    opts = vim.deepcopy(opts_or_target)
  else
    opts = { target = opts_or_target }
  end
  opts.target = opts.target or (config.options.lsp and config.options.lsp.target) or "kotlin"

  local tags = format_open_tags(opts)
  util.notify("Indexing " .. vim.fs.basename(input) .. " in dexrs lsp (" .. tags .. ")...")
  lsp.open_project(input, opts, function(summary, err)
    if err then
      return util.notify("dexrs lsp failed: " .. err, vim.log.levels.ERROR)
    end
    local extra = {}
    if opts.plugins and #opts.plugins > 0 then
      extra[#extra + 1] = "plugins: " .. table.concat(opts.plugins, ",")
    end
    if summary and summary.importedMappings then
      local r = summary.importedMappings
      extra[#extra + 1] = string.format(
        "mappings: +%dc +%df +%dm",
        r.classes_applied or 0,
        r.fields_applied or 0,
        r.methods_applied or 0
      )
    end
    local suffix = #extra > 0 and (" | " .. table.concat(extra, " | ")) or ""
    util.notify(string.format(
      "dexrs ready: %s [%s] (%d classes, %d methods%s)",
      (summary and summary.name) or vim.fs.basename(input),
      opts.target,
      (summary and summary.classCount) or 0,
      (summary and summary.methodCount) or 0,
      suffix
    ))
    picker.packages()
  end)
end

--- Open the interactive Open Project Form for `path`.
---@param path string
---@param callbacks? { on_submit?: fun(opts: table), on_plain?: fun(), on_cancel?: fun() }
---@return table handle
function M.open_form(path, callbacks)
  callbacks = callbacks or {}
  local form = require("dexrs.form")
  return form.open(path, {
    on_submit = callbacks.on_submit or function(opts)
      M.open_live(path, opts)
    end,
    on_plain = callbacks.on_plain,
    on_cancel = callbacks.on_cancel,
  })
end

--- BufReadCmd handler for *.dex, *.apk, *.xapk, *.apks, and *.apkm.
function M.handle(ev)
  local buf, file = ev.buf, vim.fn.fnamemodify(ev.match, ":p")
  if vim.fn.filereadable(file) ~= 1 then return end

  -- Immediately guard the buffer synchronously so accidental `:w` can NEVER
  -- truncate the .apk / .dex / .xapk file on disk.
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true
  vim.b[buf].dexrs_placeholder = true

  local mode = config.options.open_binary
  if mode == "off" then
    return plain(buf, file)
  end

  local xapk = require("dexrs.xapk")
  if xapk.is_bundle(file) then
    vim.schedule(function()
      xapk.open(file, {
        dispatch = function(apk_path)
          if mode == "lsp" then
            M.open_live(apk_path)
            cleanup_placeholder(buf)
          else
            M.open_form(apk_path, {
              on_submit = function(opts)
                cleanup_placeholder(buf)
                M.open_live(apk_path, opts)
              end,
              on_cancel = function()
                cleanup_placeholder(buf)
              end,
              on_plain = function()
                plain(buf, file)
              end,
            })
          end
        end,
        on_cancel = function()
          cleanup_placeholder(buf)
        end,
      })
    end)
    return
  end

  if mode == "lsp" then
    vim.schedule(function()
      M.open_live(file)
      cleanup_placeholder(buf)
    end)
    return
  end
  vim.schedule(function()
    M.open_form(file, {
      on_submit = function(opts)
        cleanup_placeholder(buf)
        M.open_live(file, opts)
      end,
      on_cancel = function()
        cleanup_placeholder(buf)
      end,
      on_plain = function()
        plain(buf, file)
      end,
    })
  end)
end

--- Smart-open an .apk, .dex, .xapk/.apks/.apkm bundle, unpacked APK dir (`classes.dex`), or directory containing APKs.
--- When `target_or_opts` is omitted, opens the interactive Open Project Form.
---@param path? string defaults to current buffer's directory (Oil / file dir / cwd)
---@param target_or_opts? string|table optional target ("kotlin" | "java") or full options table
function M.open_path(path, target_or_opts)
  local input = (path and path ~= "") and util.absolute(path) or context.current_dir()
  local st = vim.uv.fs_stat(input)
  if not st then
    return util.notify("Path not found: " .. input, vim.log.levels.WARN)
  end

  local xapk = require("dexrs.xapk")
  local function dispatch(chosen)
    if xapk.is_bundle(chosen) then
      return xapk.open(chosen, { target_or_opts = target_or_opts })
    end
    if target_or_opts ~= nil then
      return M.open_live(chosen, target_or_opts)
    end
    return M.open_form(chosen)
  end

  if st.type == "file" then
    return dispatch(input)
  end
  if st.type == "directory" then
    if has_dex(input) > 0 then
      return dispatch(input)
    end
    local apks, base, bundles = find_apks(input)
    if base then
      return dispatch(base)
    elseif #apks == 1 then
      return dispatch(apks[1])
    elseif #apks > 1 then
      return vim.ui.select(apks, {
        prompt = "Select APK to open:",
        format_item = function(p) return vim.fs.basename(p) end,
      }, function(chosen)
        if chosen then dispatch(chosen) end
      end)
    elseif #bundles == 1 then
      return dispatch(bundles[1])
    elseif #bundles > 1 then
      return vim.ui.select(bundles, {
        prompt = "Select XAPK/APKS bundle to open:",
        format_item = function(p) return vim.fs.basename(p) end,
      }, function(chosen)
        if chosen then dispatch(chosen) end
      end)
    end
  end
  util.notify("No .apk, .xapk, .dex, or unpacked APK dir found at " .. input, vim.log.levels.WARN)
end

--- Check a directory (e.g. on VimEnter) for an unpacked APK (`classes.dex` / `base.apk`).
function M.check_dir(path)
  local mode = config.options.open_dir
  if not mode or mode == "off" then return end
  local cur = util.absolute(path or vim.fn.getcwd())
  local st = vim.uv.fs_stat(cur)
  if not st or st.type ~= "directory" then return end
  local dex_n = has_dex(cur)
  local apks, base = find_apks(cur)
  if dex_n == 0 and not base and #apks == 0 then return end
  local label = dex_n > 0 and string.format("%d DEX file(s)", dex_n) or vim.fs.basename(base or apks[1])
  if mode == "open" then
    local default_target = (config.options.lsp and config.options.lsp.target) or "kotlin"
    M.open_path(cur, default_target)
  elseif mode == "ask" then
    M.open_path(cur)
  elseif mode == "notify" then
    util.notify("Android binary detected (" .. label .. ") — run :Dexrs open")
  end
end

--- Registers the BufReadCmd handler (idempotent).
function M.register()
  local group = vim.api.nvim_create_augroup("dexrs_open", { clear = true })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = { "*.dex", "*.apk", "*.xapk", "*.apks", "*.apkm" },
    desc = "dexrs.nvim: open .dex/.apk/.xapk/.apks/.apkm files live in dexrs lsp",
    callback = function(ev) M.handle(ev) end,
  })
end

return M
