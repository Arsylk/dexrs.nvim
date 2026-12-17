-- Pure-Lua Neovim frontend for `dexrs lsp` (v0.2.0+).
local config = require("dexrs.config")
local context = require("dexrs.context")
local lsp = require("dexrs.lsp")
local picker = require("dexrs.picker")
local util = require("dexrs.util")
local M = {}
local attached = {}

local function notify_error(err) util.notify(err, vim.log.levels.ERROR) end
local function echo(text) vim.api.nvim_echo({ { vim.fn.strtrans(text) } }, false, {}) end
local function warn(text) util.notify(text, vim.log.levels.WARN) end

function M.statusline(win)
  win = win or vim.g.statusline_winid or vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(win) then return "" end
  local buf = vim.api.nvim_win_get_buf(win)
  local state = attached[buf]
  if not state then return "" end
  local base = state.file and vim.fs.basename(state.file) or (state.class or "")
  local active = lsp.active_project()
  local proj_name = active and active.name or nil
  if proj_name and proj_name ~= "" then
    if base == "" then
      return "[" .. proj_name .. "]"
    end
    local multi = #lsp.known_projects() > 1
    if multi or proj_name ~= base then
      return "[" .. proj_name .. "] " .. base
    end
  end
  return base
end

--- Match a project from `projects` by `projectId` (exact or prefix) or `name`/basename (exact or substring).
---@param projects table[]
---@param query string
---@return table? match, string? err
local function resolve_project_match(projects, query)
  local q = vim.trim(query or "")
  if q == "" then return nil, "Project query is empty" end
  local q_low = q:lower()

  local prefix_matches = {}
  local name_exact = {}
  local name_sub = {}
  for _, p in ipairs(projects or {}) do
    local pid = p.projectId or p.id or ""
    local name = (type(p.name) == "string" and p.name ~= "") and p.name or ""
    local base = (type(p.inputPath) == "string" and p.inputPath ~= "") and vim.fs.basename(p.inputPath) or ""
    if pid == q then
      return p, nil
    end
    if pid ~= "" and vim.startswith(pid:lower(), q_low) then
      prefix_matches[#prefix_matches + 1] = p
    end
    if name ~= "" and name:lower() == q_low or (base ~= "" and base:lower() == q_low) then
      name_exact[#name_exact + 1] = p
    elseif (name ~= "" and name:lower():find(q_low, 1, true)) or (base ~= "" and base:lower():find(q_low, 1, true)) then
      name_sub[#name_sub + 1] = p
    end
  end

  local function pick_one(list)
    if #list == 1 then return list[1], nil end
    if #list > 1 then
      local labels = {}
      for _, p in ipairs(list) do
        local pid = p.projectId or p.id or ""
        labels[#labels + 1] = string.format("%s (%s)", p.name or pid, pid:sub(1, 8))
      end
      return nil, string.format("Ambiguous project '%s' — matches: %s", q, table.concat(labels, ", "))
    end
    return nil, nil
  end

  for _, bucket in ipairs({ prefix_matches, name_exact, name_sub }) do
    local found, berr = pick_one(bucket)
    if found or berr then return found, berr end
  end
  return nil, "No open dexrs project matching '" .. q .. "'"
end

local specs = {
  { "open", "Open an APK, DEX, or unpacked APK dir (opens form when target is omitted)", function(_, a)
    if (a[1] == "kotlin" or a[1] == "java") and not a[2] and not vim.uv.fs_stat(a[1]) then
      require("dexrs.open").open_path(nil, a[1])
    else
      require("dexrs.open").open_path(a[1], a[2])
    end
  end },
  { "open-form", "Open the interactive Open Project Form for an APK, DEX, XAPK, or dir", function(_, a)
    require("dexrs.open").open_path(a[1])
  end },
  { "xapk", "Inspect & pick split APKs inside an .xapk/.apks/.apkm bundle", function(_, a)
    local xapk = require("dexrs.xapk")
    local target = (a[1] and a[1] ~= "") and util.absolute(a[1]) or nil
    if not target then
      local cur = vim.api.nvim_buf_get_name(0)
      if xapk.is_bundle(cur) then
        target = util.absolute(cur)
      else
        local dir = context.current_dir()
        local bundles = {}
        if vim.uv.fs_stat(dir) and vim.uv.fs_stat(dir).type == "directory" then
          for name, kind in vim.fs.dir(dir) do
            if (kind == "file" or kind == "link") and xapk.is_bundle(name) then
              bundles[#bundles + 1] = vim.fs.joinpath(dir, name)
            end
          end
        end
        table.sort(bundles)
        if #bundles == 1 then
          target = bundles[1]
        elseif #bundles > 1 then
          return vim.ui.select(bundles, {
            prompt = "Select XAPK/APKS bundle:",
            format_item = function(p) return vim.fs.basename(p) end,
          }, function(chosen)
            if chosen then xapk.open(chosen, { pick = true, target_or_opts = a[2] }) end
          end)
        else
          return warn("No .xapk/.apks/.apkm bundle given or found in " .. dir)
        end
      end
    end
    xapk.open(target, { pick = true, target_or_opts = a[2] })
  end },
  { "projects", "Manage open projects (switch active default, reload, close)", function()
    picker.projects()
  end },
  { "use", "Switch active default project by id/name (or pick)", function(_, a)
    local query = vim.trim(table.concat(a, " "))
    if query == "" then
      return picker.projects()
    end
    lsp.list_projects(function(projects, err)
      if err then return notify_error(err) end
      if not projects or #projects == 0 then
        return warn("No open dexrs projects (run :Dexrs open <apk>)")
      end
      local match, merr = resolve_project_match(projects, query)
      if not match then return warn(merr) end
      local pid = match.projectId or match.id
      local name = (type(match.name) == "string" and match.name ~= "") and match.name or pid
      lsp.set_active_project(pid, match)
      util.notify(string.format("Active dexrs project -> %s (%s)", name, pid))
    end)
  end },
  { "close", "Close a project (active, by id/name, 'all', or pick)", function(_, a)
    local query = vim.trim(table.concat(a, " "))
    if query == "all" then
      return lsp.close_all_projects(function(count, err)
        if err then return notify_error(err) end
        util.notify(string.format("Closed %d dexrs project(s)", count or 0))
      end)
    end
    lsp.list_projects(function(projects, err)
      if err then return notify_error(err) end
      if not projects or #projects == 0 then
        return warn("No open dexrs projects")
      end
      if query == "" then
        if #projects == 1 then
          local p = projects[1]
          local pid = p.projectId or p.id
          local name = (type(p.name) == "string" and p.name ~= "") and p.name or pid
          return lsp.close_project(pid, function(_, cerr)
            if cerr then return notify_error(cerr) end
            util.notify(string.format("Closed dexrs project: %s (%s)", name, pid))
          end)
        end
        return picker.close_project_picker()
      end
      local match, merr = resolve_project_match(projects, query)
      if not match then return warn(merr) end
      local pid = match.projectId or match.id
      local name = (type(match.name) == "string" and match.name ~= "") and match.name or pid
      lsp.close_project(pid, function(_, cerr)
        if cerr then return notify_error(cerr) end
        local next_proj = lsp.active_project()
        local suffix = next_proj and (" — active: " .. (next_proj.name or next_proj.id)) or ""
        util.notify(string.format("Closed dexrs project: %s (%s)%s", name, pid, suffix))
      end)
    end)
  end },
  { "definition", "Jump to definition (LSP)", function() vim.lsp.buf.definition() end },
  { "references", "Find references (LSP)", function() vim.lsp.buf.references() end },
  { "implementations", "Find implementations (LSP)", function() vim.lsp.buf.implementation() end },
  { "hover", "Show hover info (LSP)", function() vim.lsp.buf.hover() end },
  { "smali", "Toggle source <-> smali", function(c)
    if not c.smali and not c.file then return warn("Open a decompiled source buffer or a Dexrs smali view") end
    require("dexrs.smali").toggle(c)
  end },
  { "ir", "Show SSA IR for method at cursor", function(c)
    require("dexrs.smali").show_ir(c)
  end },
  { "eval", "Evaluate method in sandbox (LSP dexrs/eval)", function(c, a)
    require("dexrs.eval").run(c, a)
  end },
  { "unpack", "Unpack APK stage-2 DEX/artifacts (--runidbg / --script / --preset)", function(c, a)
    require("dexrs.eval").run_unpack(c, a)
  end },
  { "script", "Run unified JS session script (VFS + DEX + runidbg)", function(c, a)
    require("dexrs.eval").run_script(c, a)
  end },
  { "vm-classes", "Inspect dexrs-vm ClassRegistry classes [--filter]", function(_, a)
    require("dexrs.eval").show_vm_classes(table.concat(a, " "))
  end },
  { "view", "Preview class with target/tidy overrides (scratch split)", function(c, a)
    require("dexrs.smali").reconfigure(c, a[1])
  end },
  { "manifest", "Show decoded binary AndroidManifest.xml", function(c)
    require("dexrs.smali").show_manifest(c)
  end },
  { "resources", "Search resources.arsc entries", function(_, a)
    picker.resources(table.concat(a, " "))
  end },
  { "packages", "Browse package tree & live filters", function(_, a)
    picker.packages({ prefix = a[1] })
  end },
  { "presets", "Toggle built-in package filter presets", function()
    picker.presets()
  end },
  { "exclude", "Exclude a package from searches", function(_, a)
    local function run(pkg)
      if not pkg or vim.trim(pkg) == "" then return end
      lsp.request(nil, "dexrs/addExcludePackage", { package = vim.trim(pkg) }, function(res, err)
        if err then return notify_error(err) end
        local st = res.stats or {}
        util.notify(string.format("Excluded %s (%d/%d classes visible)", pkg, st.allowedClasses or 0, st.totalClasses or 0))
      end)
    end
    if a[1] then run(a[1]) else vim.ui.input({ prompt = "Exclude package prefix (e.g. com.google.firebase): " }, run) end
  end },
  { "strings", "Search DEX & decrypted strings (prefix re: / glob: / exact:)", function(_, a)
    picker.strings(table.concat(a, " "))
  end },
  { "constants", "Search integer/hex/float/byte-array constants", function(_, a)
    picker.constants(table.concat(a, " "))
  end },
  { "calls", "Find call sites to defined or framework methods", function(_, a)
    picker.calls(a[1], a[2])
  end },
  { "path", "Find shortest call paths between methods/classes", function(_, a)
    picker.call_path(a[1], a[2])
  end },
  { "comment", "Set or clear persisted analyst comment at cursor", function(c, a)
    local function apply(text)
      if text == nil then return end
      lsp.request(c.root, "dexrs/setComment", {
        textDocument = { uri = c.uri },
        position = { line = c.request.line, character = c.request.col },
        text = text,
      }, function(_, err)
        if err then return notify_error(err) end
        util.notify(text == "" and "Cleared dexrs comment" or "Saved dexrs comment")
      end, c.buf)
    end
    if #a > 0 then
      apply(table.concat(a, " "))
    else
      vim.ui.input({ prompt = "Analyst comment (empty clears): " }, apply)
    end
  end },
  { "import-mappings", "Import ProGuard / Tiny v2 / JOBF mappings", function(_, a)
    local function run(path)
      if not path or vim.trim(path) == "" then return end
      lsp.request(nil, "dexrs/importMappings", { path = util.absolute(vim.trim(path)) }, function(res, err)
        if err then return notify_error(err) end
        local r = res.report or {}
        util.notify(string.format(
          "Imported %s mappings: %d classes, %d fields, %d methods (skipped %d)",
          r.format or "auto", r.classes_applied or 0, r.fields_applied or 0, r.methods_applied or 0, r.skipped_invalid or 0
        ))
      end)
    end
    if a[1] then run(a[1]) else vim.ui.input({ prompt = "Mapping file (.txt/.tiny/.jobf): ", completion = "file" }, run) end
  end },
  { "export-mappings", "Export user renames (proguard|tiny2|jobf)", function(_, a)
    local fmt = a[1] or "proguard"
    local path = a[2] and util.absolute(a[2]) or nil
    lsp.request(nil, "dexrs/exportMappings", { format = fmt, path = path }, function(res, err)
      if err then return notify_error(err) end
      if res.writtenPath then
        util.notify("Exported " .. fmt .. " mappings to " .. res.writtenPath)
      else
        local buf = vim.api.nvim_create_buf(false, true)
        vim.bo[buf].buftype, vim.bo[buf].bufhidden = "nofile", "wipe"
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(res.content or "", "\n", { plain = true }))
        vim.cmd("botright vsplit")
        vim.api.nvim_win_set_buf(0, buf)
      end
    end)
  end },
  { "fallbacks", "Browse fallback/hollowed methods", function(_, a)
    picker.fallbacks_lsp(a[1] == "all" and "all" or "cached")
  end },
  { "export-all", "Eagerly export all classes to cache src/ in the background", function(c)
    lsp.request(c.root, "dexrs/exportAll", {}, function(res, err)
      if err then return notify_error(err) end
      if res.done then
        util.notify(string.format("All %d files already exported -> %s", res.totalFiles or 0, res.srcRoot or ""))
      else
        util.notify(string.format("Background export running (%d/%d) -> %s", res.exportedFiles or 0, res.totalFiles or 0, res.srcRoot or ""))
      end
    end, c.buf)
  end },
  { "files", "Browse exported files on disk (Snacks files / dir)", function()
    picker.files()
  end },
  { "grep", "Live grep exported files on disk (Snacks grep)", function(_, a)
    picker.grep(table.concat(a, " "))
  end },
  { "reload", "Reload project & sync .dexrs-project.json", function(c)
    lsp.reload_project(c.root, function(_, err)
      if err then return notify_error(err) end
      util.notify("Reloaded dexrs project")
    end)
  end },
  { "status", "Show active project status", function(c)
    lsp.request(c.root, "dexrs/status", {}, function(r, err)
      if err then return notify_error(err) end
      local s = r.summary or r
      local exp = r.export
      local exp_str = ""
      if exp and (exp.running or exp.done or (exp.exportedFiles or 0) > 0) then
        local tag = exp.done and "exported" or "exporting"
        exp_str = string.format(", %s %d/%d", tag, exp.exportedFiles or 0, exp.totalFiles or 0)
      end
      echo(("%s [%s]: %d classes, %d methods, %d kotlin, rev %d, %d cached%s (%s)"):format(
        s.name or "dexrs", s.readiness or "ready", s.classCount or 0, s.methodCount or 0,
        s.kotlinClassCount or 0, s.editsRevision or 0, s.cachedUnits or 0, exp_str, s.srcRoot or ""
      ))
    end, c.buf)
  end },
}
for _, kind in ipairs({ "classes", "methods", "fields" }) do
  specs[#specs + 1] = { kind, "Pick " .. kind, function(_, a) picker.symbols(kind, table.concat(a, " ")) end }
end

local commands = {}
for _, spec in ipairs(specs) do commands[spec[1]] = spec end

function M.run(name, args)
  local spec = commands[name]
  if not spec then return warn("Unknown Dexrs subcommand: " .. tostring(name)) end
  args = args or {}
  if name == "open" or name == "open-form" or name == "xapk" or name == "vm-classes" then
    return spec[3](nil, args)
  end
  local ctx = context.context()
  if not ctx.lsp and not lsp.get_client(ctx.root, ctx.buf) then
    return warn("No active dexrs LSP client; run :Dexrs open <apk|dex|dir>")
  end
  spec[3](ctx, args)
end

function M.complete(lead, line, pos)
  local rest = line:sub(1, pos):match("Dexrs%s+(.*)$") or ""
  local name = rest:match("^(%S+)%s+")
  local values = {}
  if not name then
    values = vim.tbl_keys(commands)
  elseif name == "open" or name == "xapk" then
    if rest:match("^%S+%s+%S+%s+") then
      values = { "kotlin", "java" }
    else
      return vim.fn.getcompletion(lead, "file")
    end
  elseif name == "open-form" or name == "import-mappings" then
    return vim.fn.getcompletion(lead, "file")
  elseif name == "view" then
    values = { "java", "kotlin", "raw", "rename-short", "compose-plain" }
  elseif name == "export-mappings" then
    values = { "proguard", "tiny2", "jobf" }
  elseif name == "fallbacks" then
    values = { "cached", "all" }
  elseif name == "use" or name == "close" then
    local seen = {}
    local function add_val(v)
      if type(v) == "string" and v ~= "" and not seen[v] then
        seen[v] = true
        values[#values + 1] = v
      end
    end
    if name == "close" then
      add_val("all")
    end
    for _, p in ipairs(lsp.known_projects()) do
      add_val(p.name)
      add_val(p.projectId or p.id)
    end
    local ap = lsp.active_project()
    if ap then
      add_val(ap.name)
      add_val(ap.id)
    end
  elseif name == "eval" then
    values = {
      "--trace",
      "--program-only",
      "--runidbg",
      "--device=pixel8pro",
      "--device=pixel5",
      "--device=s24ultra",
      "--device=xiaomi14",
      "--preset=dexguard",
      "--preset=clean-device",
      "--preset=root-clean",
      "--preset=telemetry-noop",
      "--preset=net-offline",
      "--preset=all-permissions",
      "--pkg=",
      "--mock=",
      "--vfs=",
      "--fuel=",
      "--no-jdk-helper",
    }
  elseif name == "script" then
    if rest:match("^%S+%s+%S+%s+") then
      values = {
        "--preset=dexguard",
        "--preset=clean-device",
        "--preset=root-clean",
        "--preset=telemetry-noop",
        "--preset=net-offline",
        "--preset=all-permissions",
        "--device=pixel8pro",
        "--device=pixel5",
        "--device=s24ultra",
        "--device=xiaomi14",
        "--pkg=",
        "--mock=",
        "--vfs=",
        "--fuel=",
        "--runidbg-path=",
        "--dump-artifacts=",
      }
    else
      return vim.fn.getcompletion(lead, "file")
    end
  elseif name == "unpack" then
    if vim.startswith(lead, "--script=") then
      local prefix = "--script="
      local sub = lead:sub(#prefix + 1)
      return vim.tbl_map(function(p) return prefix .. p end, vim.fn.getcompletion(sub, "file"))
    elseif vim.startswith(lead, "--config=") then
      local prefix = "--config="
      local sub = lead:sub(#prefix + 1)
      return vim.tbl_map(function(p) return prefix .. p end, vim.fn.getcompletion(sub, "file"))
    end
    values = {
      "--runidbg",
      "--runidbg-path=",
      "--script=",
      "--preset=dexguard",
      "--preset=clean-device",
      "--preset=root-clean",
      "--preset=telemetry-noop",
      "--preset=net-offline",
      "--preset=all-permissions",
      "--run-on-create",
      "--app-class=",
      "--device=pixel8pro",
      "--device=pixel5",
      "--device=s24ultra",
      "--device=xiaomi14",
      "--pkg=",
      "--mock=",
      "--vfs=",
      "--fuel=",
      "--config=",
      "--no-jdk-helper",
      "-o",
    }
  end
  table.sort(values)
  return vim.tbl_filter(function(s) return vim.startswith(s, lead) end, values)
end

local function apply_maps(buf, state)
  for _, key in ipairs(state.maps) do
    pcall(vim.keymap.del, "n", key, { buffer = buf })
  end
  state.maps = {}
  if not config.options.prefix then return end
  for _, spec in ipairs(specs) do
    local name = spec[1]
    local key = config.options.keys and config.options.keys[name]
    if key and key ~= "" then
      local lhs = config.options.prefix .. key
      state.maps[#state.maps + 1] = lhs
      vim.keymap.set("n", lhs, function()
        M.run(name)
      end, { buffer = buf, desc = "dexrs: " .. spec[2]:lower() })
    end
  end
end

function M.attach(buf)
  if attached[buf] then return end
  local root, file = context.source(buf)
  local smali = vim.b[buf].dexrs_smali
  if not root and not smali then return end
  local state = { root = root or smali.root, file = file, class = smali and smali.class, maps = {} }
  attached[buf] = state
  if file and config.options.readonly and not vim.bo[buf].modified then
    state.original = { vim.bo[buf].readonly, vim.bo[buf].modifiable }
    vim.bo[buf].readonly, vim.bo[buf].modifiable = true, false
  end
  apply_maps(buf, state)
end

function M.setup(opts)
  config.setup(opts)
  vim.g.dexrs_configured = true
  for buf, state in pairs(attached) do
    if vim.api.nvim_buf_is_valid(buf) then
      for _, key in ipairs(state.maps) do pcall(vim.keymap.del, "n", key, { buffer = buf }) end
      if state.original then
        vim.bo[buf].readonly, vim.bo[buf].modifiable = state.original[1], state.original[2]
      end
    end
  end
  attached = {}
  local group = vim.api.nvim_create_augroup("DexrsLsp", { clear = true })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufEnter" }, {
    group = group,
    pattern = { "*.java", "*.kt" },
    callback = function(a) M.attach(a.buf) end,
  })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(a)
      local c = vim.lsp.get_client_by_id(a.data and a.data.client_id)
      if c and c.name == "dexrs" then
        M.attach(a.buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(a) attached[a.buf] = nil end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      if package.loaded["dexrs.smali"] then require("dexrs.smali").stop() end
    end,
  })
  lsp.setup()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then M.attach(buf) end
  end
end

return M
