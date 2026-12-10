-- Opening .dex/.apk files, unpacked APK directories, and existing dex-rs exports.
local config = require("dexrs.config")
local dir = require("dexrs.dir")
local ui = require("dexrs.ui")
local util = require("dexrs.util")
local M = {}

-- What Neovim would show without dex-rs: the zip listing for an APK when the zip plugin
-- already filled the buffer, else the file's bytes.
local function plain(buf, file)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local filled = vim.api.nvim_buf_line_count(buf) > 1 or vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= ""
  if filled and vim.b[buf].dexrs_open == nil then return end
  vim.api.nvim_buf_call(buf, function()
    vim.bo[buf].buftype = ""
    vim.bo[buf].readonly = false
    vim.bo[buf].modifiable = true
    vim.bo[buf].binary = true
    vim.cmd("silent keepalt read ++bin " .. vim.fn.fnameescape(file))
    vim.cmd("silent 1delete _")
    vim.bo[buf].modified = false
  end)
end

local function decompile(buf, input, out_dir, extra_args)
  local export = require("dexrs.export")
  local in_info = dir.classify(input)
  local needs_pack = in_info and in_info.kind == "unpacked_dex" or false
  out_dir = out_dir or (in_info and in_info.export_dir) or (input .. config.options.open_suffix)
  if buf and vim.api.nvim_buf_is_valid(buf) then
    vim.b[buf].dexrs_open = out_dir
  end

  local have = in_info and in_info.existing or dir.existing_export(out_dir, { input })
  local dash = ui.open({
    title = vim.fs.basename(input),
    input = input,
    export_dir = out_dir,
    status = "running",
    badge = "PREPARING",
    phase = "inspect",
    needs_pack = needs_pack,
    target = config.options.export.target or "java",
    status_detail = "Checking existing export...",
  }, buf)

  if have and have.fresh then
    dash:update({
      status = "reused",
      phase = "ready",
      report = ui.read_report(out_dir),
      meta = ui.read_meta(out_dir),
      status_detail = "Reusing fresh existing export",
    })
    return export.open(needs_pack and dir.auto_input(out_dir) or input, out_dir, function(s)
      if vim.api.nvim_buf_is_valid(dash.buf) then
        dash:update({ meta = s.meta, status = "reused", phase = "ready" })
      end
    end)
  end

  local function fresh_export()
    dash:update({
      status = "running",
      badge = "EXPORTING",
      phase = "inspect",
      error = nil,
      status_detail = "Starting export...",
    })
    export.run(input, out_dir, extra_args or {}, function(out, meta)
      if vim.api.nvim_buf_is_valid(dash.buf) then
        dash:update({
          status = "done",
          phase = "ready",
          export_dir = out,
          report = ui.read_report(out),
          meta = meta or ui.read_meta(out),
          status_detail = "Export & index complete",
        })
      end
      export.open_after_index(out)
    end, function(ev)
      if vim.api.nvim_buf_is_valid(dash.buf) then
        dash:on_export_event(ev)
      end
    end)
  end

  if not have then return fresh_export() end
  if not have.ours then
    local msg = out_dir .. " exists and is not a dex-rs export; move it away or use :Dexrs export"
    dash:update({ status = "error", error = msg })
    return util.notify(msg, vim.log.levels.ERROR)
  end

  dash:update({
    status = "prompt",
    phase = "ready",
    report = ui.read_report(out_dir),
    meta = ui.read_meta(out_dir),
    status_detail = vim.fs.basename(input) .. " is newer than its cached export",
  })
  vim.ui.select({ "Re-export (replaces the old export)", "Open the old export" }, {
    prompt = vim.fs.basename(input) .. " is newer than its export",
  }, function(_, idx)
    if idx == 1 then
      vim.fn.delete(out_dir, "rf")
      dir.invalidate(out_dir)
      fresh_export()
    elseif idx == 2 then
      dash:update({
        status = "reused",
        phase = "ready",
        status_detail = "Reusing existing export (older than source)",
      })
      export.open(needs_pack and dir.auto_input(out_dir) or input, out_dir, function(s)
        if vim.api.nvim_buf_is_valid(dash.buf) then
          dash:update({ meta = s.meta })
        end
      end)
    else
      dash:update({ status = "cancelled", status_detail = "Cancelled" })
    end
  end)
end

--- Open `input` instantaneously in native `dexrs lsp` (zero-export), then open the package picker.
---@param input string
---@param target? string
function M.open_live(input, target)
  local lsp = require("dexrs.lsp")
  local picker = require("dexrs.picker")
  target = target or (config.options.lsp and config.options.lsp.target) or "kotlin"
  util.notify("Indexing " .. vim.fs.basename(input) .. " in dexrs lsp (" .. target .. ")...")
  lsp.open_project(input, { target = target }, function(summary, err)
    if err then
      return util.notify("dexrs lsp failed: " .. err, vim.log.levels.ERROR)
    end
    util.notify(string.format(
      "dexrs ready: %s (%d classes, %d methods)",
      (summary and summary.name) or vim.fs.basename(input),
      (summary and summary.classCount) or 0,
      (summary and summary.methodCount) or 0
    ))
    picker.packages()
  end)
end

--- BufReadCmd handler for *.dex and *.apk.
function M.handle(ev)
  local buf, file = ev.buf, vim.fn.fnamemodify(ev.match, ":p")
  if vim.fn.filereadable(file) ~= 1 then return end
  local mode = config.options.open_binary
  if mode == "off" then return plain(buf, file) end
  if mode == "export" then return decompile(buf, file) end
  if mode == "lsp" then return M.open_live(file) end
  vim.schedule(function()
    local default_target = (config.options.lsp and config.options.lsp.target) or config.options.export.target or "kotlin"
    local alt_target = default_target == "kotlin" and "java" or "kotlin"
    local choices = {
      "Open live in dexrs LSP (" .. default_target .. ", instant zero-export)",
      "Open live in dexrs LSP (" .. alt_target .. ")",
      "Batch export with dex-rs (disk export)",
      "Open normally",
    }
    vim.ui.select(choices, {
      prompt = "Open " .. vim.fs.basename(file),
    }, function(_, idx)
      if idx == 1 then
        M.open_live(file, default_target)
      elseif idx == 2 then
        M.open_live(file, alt_target)
      elseif idx == 3 then
        decompile(buf, file)
      else
        plain(buf, file)
      end
    end)
  end)
end

--- Smart-open any path: an existing dex-rs export dir, an unpacked APK dir, a split-APK dir, or a .dex/.apk file.
---@param path? string defaults to current buffer's directory (Oil / file dir / cwd)
---@param target? string optional target ("kotlin" | "java")
function M.open_path(path, target)
  local input = (path and path ~= "") and util.absolute(path) or dir.current_dir()
  local info = dir.classify(input)
  if not info then
    if vim.fn.filereadable(input) == 1 then
      return M.open_live(input, target)
    end
    return util.notify("No dex-rs export, .apk/.dex, or unpacked APK dir found at " .. input, vim.log.levels.WARN)
  end
  if info.kind == "export" then
    return ui.open_export(info.root)
  end
  if info.kind == "apk" or info.kind == "dex" then
    if config.options.lsp and config.options.lsp.enabled ~= false then
      return M.open_live(info.path, target)
    end
    return decompile(nil, info.path, info.export_dir)
  end
  if info.kind == "unpacked_dex" then
    if config.options.lsp and config.options.lsp.enabled ~= false then
      return M.open_live(info.dir, target)
    end
    if info.existing and info.existing.fresh then
      return ui.open_export(info.export_dir)
    end
    return decompile(nil, info.dir, info.export_dir)
  end
  if info.kind == "split_apk_dir" then
    if not info.base_apk and #info.apks > 1 then
      return vim.ui.select(info.apks, {
        prompt = "Select APK to open:",
        format_item = function(p) return vim.fs.basename(p) end,
      }, function(chosen)
        if chosen then M.open_live(chosen, target) end
      end)
    end
    if config.options.lsp and config.options.lsp.enabled ~= false then
      return M.open_live(info.path, target)
    end
    return decompile(nil, info.path, info.export_dir)
  end
end

--- Check a directory (e.g. on VimEnter) for an existing dex-rs export or unpacked APK directory.
function M.check_dir(path)
  local mode = config.options.open_dir
  if not mode or mode == "off" then return end
  local info = dir.classify(path or vim.fn.getcwd())
  if not info then return end
  if info.kind == "export" then
    if mode == "open" then
      ui.open_export(info.root)
    elseif mode == "ask" then
      vim.ui.select({ "Open dex-rs Dashboard", "Pick Classes", "Dismiss" }, {
        prompt = "dex-rs export detected: " .. info.label,
      }, function(_, idx)
        if idx == 1 then ui.open_export(info.root)
        elseif idx == 2 then require("dexrs.picker").members(info.root, "classes") end
      end)
    elseif mode == "notify" then
      util.notify(("dex-rs export ready (%s) — :Dexrs dashboard or :Dexrs classes"):format(info.label))
    end
  elseif info.kind == "unpacked_dex" then
    local n = #info.dex_files
    if mode == "open" then
      M.open_path(info.dir)
    elseif mode == "ask" then
      vim.ui.select({
        ("Decompile unpacked APK (%d DEX) with dex-rs"):format(n),
        "Dismiss",
      }, { prompt = "Unpacked APK dir: " .. info.label }, function(_, idx)
        if idx == 1 then M.open_path(info.dir) end
      end)
    elseif mode == "notify" then
      local extra = (info.existing and info.existing.ours) and " (cached export found)" or ""
      util.notify(("Unpacked APK dir (%d DEX)%s — run :Dexrs open to decompile/browse"):format(n, extra))
    end
  end
end

--- Registers the handlers (idempotent).
function M.register()
  local group = vim.api.nvim_create_augroup("dexrs_open", { clear = true })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = { "*.dex", "*.apk" },
    desc = "dexrs.nvim: offer to decompile .dex/.apk files",
    callback = function(ev) M.handle(ev) end,
  })
end

return M
