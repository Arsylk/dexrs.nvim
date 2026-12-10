-- Smali, SSA IR, scratch view overrides (`dexrs/reconfigureBuffer`), and Manifest viewer.
local config = require("dexrs.config")
local context = require("dexrs.context")
local client = require("dexrs.client")
local lsp = require("dexrs.lsp")
local util = require("dexrs.util")
local uv = vim.uv
local M = {}
local views, dirs = {}, {}

function M.stop()
  dirs, views = {}, {}
end

local function warn(err)
  util.notify(err, vim.log.levels.WARN)
end

local function open_scratch(title, text, ft, line, extra_buf_vars)
  local buf = views[title]
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    buf = vim.api.nvim_create_buf(false, true)
    views[title] = buf
    pcall(vim.api.nvim_buf_set_name, buf, title)
    vim.bo[buf].buftype, vim.bo[buf].bufhidden = "nofile", "hide"
    vim.bo[buf].swapfile = false
  end
  local lines = type(text) == "table" and text or vim.split(text or "", "\n", { plain = true })
  if lines[#lines] == "" then lines[#lines] = nil end
  vim.bo[buf].modifiable, vim.bo[buf].readonly = true, false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable, vim.bo[buf].readonly = false, true
  if ft and ft ~= "" then vim.bo[buf].filetype = ft end
  if extra_buf_vars then
    for k, v in pairs(extra_buf_vars) do
      vim.b[buf][k] = v
    end
  end
  return buf
end

local function show_smali_buf(ctx, key, text, descriptor, line, project_id)
  local buf = open_scratch(key, text, "smali", line, {
    dexrs_smali = {
      root = ctx.root,
      path = key,
      class = descriptor,
      descriptor = descriptor,
      project_id = project_id,
    },
  })
  require("dexrs").attach(buf)
  context.jump({ lnum = math.max(1, line or 1) }, buf)
end

--- Toggle source <-> smali using native `dexrs/smali` & `dexrs/fromSmali` when `dexrs lsp` is
--- active, falling back to legacy `dexrs-nav` only for unpaired old exports.
function M.toggle(ctx)
  if ctx.lsp or lsp.get_client(ctx.root, ctx.buf) then
    if ctx.smali then
      local line_text = vim.api.nvim_get_current_line()
      lsp.request(ctx.root, "dexrs/fromSmali", {
        projectId = ctx.smali.project_id,
        descriptor = ctx.smali.descriptor or ctx.smali.class,
        line = ctx.request.line,
        lineText = line_text,
      }, function(res, err)
        if err then return warn(err) end
        if res and res.uri then
          local file = vim.uri_to_fname(res.uri)
          local start = (res.range and res.range.start) or { line = 0, character = 0 }
          context.jump({ file = file, lnum = (start.line or 0) + 1, col = start.character or 0, exact = true })
        else
          warn("No source mapping for this smali line")
        end
      end, ctx.buf)
      return
    end

    lsp.request(ctx.root, "dexrs/smali", {
      textDocument = { uri = ctx.uri },
      position = { line = ctx.request.line, character = ctx.request.col },
    }, function(res, err)
      if err then return warn(err) end
      if not res or not res.text then return warn("Empty smali response") end
      local key = "dexrs://smali/" .. (res.descriptor or "class")
      local lnum = res.highlightLine and (res.highlightLine + 1) or 1
      show_smali_buf(ctx, key, res.text, res.descriptor or "", lnum, res.projectId)
    end, ctx.buf)
    return
  end

  -- Legacy Go `dexrs-nav` fallback for old unpaired exports.
  local function cache_dir(root, meta)
    local key = vim.fn.sha256(table.concat({
      "offsets-v1", meta.report_sha256 or "", meta.input or "", tostring(meta.input_size), tostring(meta.input_mtime),
    }, "\0")):sub(1, 16)
    local id = root .. "\0" .. key
    if dirs[id] then return dirs[id] end
    local base = vim.fs.joinpath(root, ".dexrs-nvim", "smali")
    for name, kind in vim.fs.dir(base) do
      if kind == "directory" and name ~= key then vim.fn.delete(vim.fs.joinpath(base, name), "rf") end
    end
    local d = vim.fs.joinpath(base, key)
    vim.fn.mkdir(d, "p")
    dirs[id] = d
    return d
  end

  local function callback(fn)
    return function(result, err)
      if not context.current(ctx) then return end
      if not result then return warn(err) end
      fn(result)
    end
  end

  if ctx.smali then
    client.request(ctx.root, { op = "from_smali", smali = ctx.smali.path, line = ctx.request.line }, callback(function(r)
      if r.note and r.note ~= "" then warn(r.note) end
      if r.locations and r.locations[1] then context.jump(r.locations[1]) end
    end))
    return
  end
  client.request(ctx.root, vim.tbl_extend("force", ctx.request, { op = "smali_target" }), callback(function(target)
    client.ensure(ctx.root, callback(function(s)
      local d = cache_dir(ctx.root, s.meta)
      local name = (target.class:match("([^/;]+);$") or "class"):gsub("[^%w_$.-]", "_"):sub(1, 80)
      local path = vim.fs.joinpath(d, name .. "-" .. vim.fn.sha256(target.class):sub(1, 16) .. ".smali")
      local function locate(text)
        if not context.current(ctx) then return end
        if target.method == nil then return show_smali_buf(ctx, path, text, target.class, 1) end
        client.request(ctx.root, { op = "smali_locate", method = target.method, cu = target.cu, smali = path }, callback(function(r)
          if r.note then warn(r.note) end
          show_smali_buf(ctx, path, text, target.class, r.lnum)
        end))
      end
      if views[path] and vim.api.nvim_buf_is_valid(views[path]) then return locate() end
      if uv.fs_stat(path) then
        return uv.fs_open(path, "r", 384, function(open_err, fd)
          if open_err then return vim.schedule(function() warn(open_err) end) end
          uv.fs_fstat(fd, function(_, st)
            uv.fs_read(fd, st and st.size or 0, 0, function(read_err, data)
              uv.fs_close(fd)
              vim.schedule(function()
                if read_err or not data then return warn(read_err or "cannot read " .. path) end
                locate(data)
              end)
            end)
          end)
        end)
      end
      util.system({ config.options.dexrs, "disasm", "--offsets", "--class", target.class, s.meta.input }, { text = true }, callback(function(r)
        if r.code ~= 0 then return warn(util.error(r, "disassembly failed")) end
        uv.fs_open(path, "w", 384, function(open_err, fd)
          if open_err then return vim.schedule(function() warn(open_err) end) end
          uv.fs_write(fd, r.stdout, 0, function(write_err, written)
            uv.fs_close(fd)
            vim.schedule(function()
              if write_err or written ~= #r.stdout then return warn(write_err or "short write") end
              locate(r.stdout)
            end)
          end)
        end)
      end))
    end))
  end))
end

--- Show lifted SSA IR for the method at cursor (`dexrs/ir`).
function M.show_ir(ctx)
  lsp.request(ctx.root, "dexrs/ir", {
    textDocument = { uri = ctx.uri },
    position = { line = ctx.request.line, character = ctx.request.col },
  }, function(res, err)
    if err then return warn(err) end
    if not res or not res.text then return warn("Empty IR response") end
    local title = "dexrs://ir/" .. (res.descriptor or "method")
    local buf = open_scratch(title, res.text, "smali")
    vim.cmd("botright vsplit")
    vim.api.nvim_win_set_buf(0, buf)
    local lnum = res.highlightLine and (res.highlightLine + 1) or 1
    pcall(vim.api.nvim_win_set_cursor, 0, { math.min(lnum, vim.api.nvim_buf_line_count(buf)), 0 })
  end, ctx.buf)
end

--- Re-decompile the current class in a stateless scratch split (`dexrs/reconfigureBuffer`)
--- without touching disk or misaligning the LSP-tracked buffer.
---@param ctx table
---@param mode? string  "java" | "kotlin" | "raw" | "rename-short" | "compose-plain"
function M.reconfigure(ctx, mode)
  local function run(chosen)
    if not chosen or chosen == "" then return end
    local params = { textDocument = { uri = ctx.uri } }
    if chosen == "java" or chosen == "kotlin" then
      params.target = chosen
    elseif chosen == "raw" or chosen == "no-tidy" then
      params.noTidy = true
    elseif chosen == "rename-short" then
      params.renameShort = true
    elseif chosen == "compose-plain" then
      params.target = "kotlin"
      params.composePlain = true
    end
    lsp.request(ctx.root, "dexrs/reconfigureBuffer", params, function(res, err)
      if err then return warn(err) end
      local ft = res.isKotlin and "kotlin" or "java"
      local title = string.format("dexrs://view/%s/%s", chosen, res.relPath or "class")
      local buf = open_scratch(title, res.text or "", ft)
      vim.cmd("botright vsplit")
      vim.api.nvim_win_set_buf(0, buf)
    end, ctx.buf)
  end

  if mode and mode ~= "" then
    run(mode)
  else
    vim.ui.select({ "java", "kotlin", "raw", "rename-short", "compose-plain" }, {
      prompt = "Preview buffer view (scratch split):",
    }, run)
  end
end

--- Display decoded binary `AndroidManifest.xml` (`dexrs/manifest`) in a clean readable scratch view.
function M.show_manifest(ctx)
  lsp.request(ctx.root, "dexrs/manifest", {}, function(res, err)
    if err then return warn(err) end
    local m = res and res.manifest
    if not m or m == vim.NIL then
      return util.notify("No binary AndroidManifest.xml in this project (bare DEX?)", vim.log.levels.INFO)
    end
    local lines = {
      "# AndroidManifest.xml (decoded by dexrs)",
      "",
      "Package:            " .. tostring(m.package or ""),
      "Version:            " .. tostring(m.version_name or "?") .. " (" .. tostring(m.version_code or "?") .. ")",
      "SDK (min/tgt/max):  " .. tostring(m.min_sdk or "?") .. " / " .. tostring(m.target_sdk or "?") .. " / " .. tostring(m.max_sdk or "-"),
      "Application:        " .. tostring(m.application_name or "(default)"),
      "Debuggable:         " .. tostring(m.debuggable),
      "Allow Backup:       " .. tostring(m.allow_backup),
      "Cleartext Traffic:  " .. tostring(m.uses_cleartext_traffic),
      "Net Security Cfg:   " .. tostring(m.network_security_config or "none") .. (
        (res and res.networkSecurityConfigResource and res.networkSecurityConfigResource ~= vim.NIL)
          and string.format(" -> %s (%s)", res.networkSecurityConfigResource.qualified or "", res.networkSecurityConfigResource.value or "")
          or ""
      ),
      "Resources (arsc):   " .. tostring((res and res.resourceCount) or 0) .. " entries",
      "",
    }
    if m.launcher_activities and #m.launcher_activities > 0 then
      lines[#lines + 1] = "## Launcher Activities"
      for _, a in ipairs(m.launcher_activities) do
        lines[#lines + 1] = "  - " .. a
      end
      lines[#lines + 1] = ""
    end
    if m.deep_links and #m.deep_links > 0 then
      lines[#lines + 1] = "## Deep Links (" .. #m.deep_links .. ")"
      for _, dl in ipairs(m.deep_links) do
        local d = dl.data or {}
        local uri = string.format("%s://%s%s", d.scheme or "*", d.host or "*", d.path or d.path_prefix or d.path_pattern or "")
        lines[#lines + 1] = string.format("  - %s  ->  %s", uri, dl.component or "")
      end
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = "## Exported Components"
    local exp_count = 0
    for _, c in ipairs(m.components or {}) do
      if c.effective_exported then
        exp_count = exp_count + 1
        local perm = c.permission and (" [perm: " .. c.permission .. "]") or ""
        local implicit = c.exported == nil and " (implicit)" or ""
        lines[#lines + 1] = string.format("  - [%s] %s%s%s", c.kind or "?", c.name or "", implicit, perm)
      end
    end
    if exp_count == 0 then lines[#lines + 1] = "  (none)" end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Permissions (" .. #(m.permissions or {}) .. ")"
    for _, p in ipairs(m.permissions or {}) do
      lines[#lines + 1] = "  - " .. p
    end
    if m.anomalies and #m.anomalies > 0 then
      lines[#lines + 1] = ""
      lines[#lines + 1] = "## Anomalies"
      for _, a in ipairs(m.anomalies) do
        lines[#lines + 1] = "  ! " .. a
      end
    end

    local buf = open_scratch("dexrs://AndroidManifest.xml", lines, "markdown")
    vim.cmd("botright vsplit")
    vim.api.nvim_win_set_buf(0, buf)
  end, ctx and ctx.buf)
end

return M
