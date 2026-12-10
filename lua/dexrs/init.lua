local config = require("dexrs.config")
local client = require("dexrs.client")
local context = require("dexrs.context")
local dir = require("dexrs.dir")
local lsp = require("dexrs.lsp")
local picker = require("dexrs.picker")
local util = require("dexrs.util")
local M = {}
local attached = {}

local function notify_error(err) util.notify(err, vim.log.levels.ERROR) end
local function echo(text) vim.api.nvim_echo({ { vim.fn.strtrans(text) } }, false, {}) end
local function warn(text) util.notify(text, vim.log.levels.WARN) end

local function query(ctx, op, fn, extra)
  if not ctx.file then return warn("Open a mapped Java or Kotlin source buffer") end
  if vim.bo[ctx.buf].modified then return warn("Source was edited; reload it to use its map") end
  local req = vim.tbl_extend("force", ctx.request, extra or {}, { op = op })
  client.request(ctx.root, req, function(result, err)
    if not context.current(ctx) then return end
    if not result then return notify_error(err) end
    fn(result)
  end)
end

local function heuristic(r)
  if r.target and not r.target.exact and r.target.kind ~= "none" then warn(r.target.how) end
end

local function definition(ctx)
  query(ctx, "definition", function(r)
    heuristic(r)
    local locs = r.locations
    if r.note and r.note ~= "" then warn(r.note) end
    local tag = ctx.request.word ~= "" and ctx.request.word or (r.target and r.target.name) or "dexrs"
    if #locs == 1 then context.jump(locs[1], nil, tag) end
    if #locs > 1 then picker.locations(locs, "Dexrs definitions", nil, tag) end
  end)
end

local function references(ctx, op, supers, ui)
  query(ctx, op, function(r)
    heuristic(r)
    if r.note and r.note ~= "" then return warn(r.note) end
    local name = r.target.descriptor or r.target.name or "cursor"
    local label = op == "references" and "Dexrs references" or "Dexrs implementations"
    picker.locations(r.items, label .. ": " .. name, ui or config.options.references_ui)
  end, { include_supers = supers })
end

local function info(ctx)
  query(ctx, "info", function(r)
    vim.lsp.util.open_floating_preview(r.lines, "plaintext", {
      border = "rounded", focus_id = "dexrs.info", max_width = math.max(20, math.floor(vim.o.columns * 0.85)),
      max_height = math.max(4, math.floor(vim.o.lines * 0.6)), wrap = true,
    })
  end)
end

local function fallbacks(ctx, ui)
  if ctx.lsp or lsp.get_client(ctx.root, ctx.buf) then
    return picker.fallbacks_lsp(ui == "all" and "all" or "cached")
  end
  client.request(ctx.root, { op = "fallbacks" }, function(r, err)
    if not r then return notify_error(err) end
    if not r.items or #r.items == 0 then
      return util.notify("No fallback methods in this export (100% Tier 1/2!)")
    end
    picker.locations(r.items, ("Dexrs fallbacks (%d)"):format(#r.items), ui or config.options.references_ui)
  end)
end

local function update_outline(buf, state)
  if lsp.get_client(state.root, buf) then
    return
  end
  client.request(state.root, { op = "outline", file = state.file }, function(r)
    if attached[buf] ~= state then return end
    state.outline = r
    vim.cmd.redrawstatus()
  end)
end

local function refresh(root)
  for buf, state in pairs(attached) do
    if state.root == root and state.file and vim.api.nvim_buf_is_loaded(buf) then
      update_outline(buf, state)
    end
  end
end

function M.statusline(win)
  win = win or vim.g.statusline_winid or vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(win) then return "" end
  local buf = vim.api.nvim_win_get_buf(win)
  if vim.b[buf].dexrs_dashboard then
    local root = vim.b[buf].dexrs_dashboard.root
    return root and ("dex-rs: " .. vim.fs.basename(root)) or "dex-rs"
  end
  local state = attached[buf]
  if not state then return "" end
  if not state.file then return state.class or "" end
  local outline = state.outline
  if not outline then return vim.fs.basename(state.file) end
  local row, col = unpack(vim.api.nvim_win_get_cursor(win))
  local member
  for _, decl in ipairs(outline.decls or {}) do
    if decl.lnum > row then break end
    if (row > decl.lnum or col >= decl.col) and (row < decl.end_lnum or (row == decl.end_lnum and col < decl.end_col)) then
      member = decl
    end
  end
  local unit = outline.unit ~= "" and outline.unit or vim.fs.basename(state.file)
  return member and member.display ~= unit and (unit .. " | " .. (member.name ~= "" and member.name or member.display)) or unit
end

local specs = {
  { "definition", "Jump to definition", definition },
  { "references", "Find references", function(c, a) references(c, "references", false, a[1]) end },
  { "references-supers", "Find references including overridden declarations", function(c, a) references(c, "references", true, a[1]) end, "references_supers" },
  { "implementations", "Find implementations", function(c, a) references(c, "implementations", false, a[1]) end },
  { "info", "Show method/member info", info },
  { "smali", "Toggle source and smali", function(c)
    if not c.smali and not c.file then return warn("Open a mapped source buffer or a Dexrs smali view") end
    if vim.bo[c.buf].modified then return warn("Source was edited; reload it to use its map") end
    require("dexrs.smali").toggle(c)
  end },
  { "ir", "Show SSA IR for method at cursor", function(c)
    require("dexrs.smali").show_ir(c)
  end },
  { "view", "Preview class with target/tidy overrides (scratch split)", function(c, a)
    require("dexrs.smali").reconfigure(c, a[1])
  end },
  { "manifest", "Show decoded binary AndroidManifest.xml", function(c)
    require("dexrs.smali").show_manifest(c)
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
  { "fallbacks", "Browse fallback methods", function(c, a) fallbacks(c, a[1]) end },
  { "dashboard", "Open export dashboard", function(c)
    require("dexrs.ui").open_export(c.root)
  end },
  { "open", "Open an APK, DEX, unpacked APK dir, or export", function(_, a)
    require("dexrs.open").open_path(a[1], a[2])
  end },
  { "where", "Show unit and member at cursor", function(c)
    if c.smali then return echo(c.smali.class) end
    local state = attached[c.buf]
    if state and state.outline then return echo(M.statusline(c.win)) end
    query(c, "outline", function(r)
      if attached[c.buf] then attached[c.buf].outline = r end
      echo(M.statusline(c.win))
    end)
  end },
  { "export", "Export an APK, DEX, or unpacked APK dir", function(_, a) require("dexrs.export").start(a) end },
  { "input", "Associate the original APK, DEX, or unpacked dir", function(c, a)
    local function set(path)
      if not path or path == "" then return end
      local abs = util.absolute(path)
      client.ensure(c.root, function(s, err)
        if not s then return notify_error(err) end
        lsp.set_input(c.root, abs)
        refresh(c.root)
        echo("Dexrs input: " .. s.meta.input)
      end, { input = abs })
    end
    if a[1] then set(a[1]) else vim.ui.input({ prompt = "Original APK, DEX, or unpacked dir: ", completion = "file" }, set) end
  end },
  { "reindex", "Rebuild the export index", function(c)
    client.ensure(c.root, function(s, err)
      if not s then return notify_error(err) end
      lsp.reindex(c.root)
      refresh(c.root)
      echo(("Indexed %d units in %d ms"):format(s.meta.files, s.meta.build_ms))
    end, { force = true })
  end },
  { "status", "Show project and index status", function(c)
    if c.lsp or lsp.get_client(c.root, c.buf) then
      return lsp.request(c.root, "dexrs/status", {}, function(r, err)
        if err then return notify_error(err) end
        local s = r.summary or r
        echo(("%s [%s]: %d classes, %d methods, %d kotlin, rev %d, %d cached units"):format(
          s.name or "dexrs", s.readiness or "ready", s.classCount or 0, s.methodCount or 0,
          s.kotlinClassCount or 0, s.editsRevision or 0, s.cachedUnits or 0
        ))
      end, c.buf)
    end
    client.request(c.root, { op = "status" }, function(r, err)
      if not r then return notify_error(err) end
      local src = r.has_nav and "nav.jsonl v1" or "map-only"
      local lsp_st = lsp.get_client(c.root) and "LSP attached" or "LSP standby"
      local inp = r.has_program and r.input or "no input (smali/implementations need :Dexrs input)"
      echo(("%s: %d units, %d declarations [%s, %s]; %s"):format(r.root, r.meta.files, r.meta.decls, src, lsp_st, inp))
    end)
  end },
}
for _, kind in ipairs({ "classes", "methods", "fields" }) do
  specs[#specs + 1] = { kind, "Pick " .. kind, function(c, a) picker.members(c.root, kind, table.concat(a, " ")) end }
end
local commands = {}
for _, spec in ipairs(specs) do commands[spec[1]] = spec end

function M.run(name, args)
  local spec = commands[name]
  if not spec then return warn("Unknown Dexrs subcommand: " .. tostring(name)) end
  args = args or {}
  local lsp_only_cmds = {
    packages = true, presets = true, exclude = true, strings = true, constants = true,
    calls = true, path = true, manifest = true, ["import-mappings"] = true, ["export-mappings"] = true,
  }
  if name == "export" or name == "open" then return spec[3](nil, args) end
  if lsp_only_cmds[name] then
    return spec[3](context.context(), args)
  end
  if name == "references" or name == "references-supers" or name == "implementations" then
    if #args > 1 or (args[1] and not vim.tbl_contains({ "picker", "quickfix", "trouble" }, args[1])) then
      return warn("Expected picker, quickfix, or trouble")
    end
  elseif name == "fallbacks" then
    if #args > 1 or (args[1] and not vim.tbl_contains({ "picker", "quickfix", "trouble", "cached", "all" }, args[1])) then
      return warn("Expected picker, quickfix, trouble, cached, or all")
    end
  elseif name == "input" then
    if #args > 1 then return warn("Escape spaces in the input path with a backslash") end
  elseif not vim.tbl_contains({ "classes", "methods", "fields", "view", "comment" }, name) and #args > 0 then
    return warn("Unexpected arguments for Dexrs " .. name)
  end
  local ctx = context.context()
  if not ctx.root and not ctx.lsp then
    if name == "dashboard" then
      local cur = dir.current_dir()
      if dir.classify(cur) then
        return require("dexrs.open").open_path(cur)
      end
    end
    return warn("No active dex-rs project; open a source file, run :Dexrs open <apk>, or :cd to an APK/export")
  end
  spec[3](ctx, args)
end

function M.complete(lead, line, pos)
  local rest = line:sub(1, pos):match("Dexrs%s+(.*)$") or ""
  local name = rest:match("^(%S+)%s+")
  local values = {}
  if not name then
    values = vim.tbl_keys(commands)
  elseif name == "input" or name == "open" or name == "import-mappings" then
    return vim.fn.getcompletion(lead, "file")
  elseif name == "view" then
    values = { "java", "kotlin", "raw", "rename-short", "compose-plain" }
  elseif name == "export-mappings" then
    values = { "proguard", "tiny2", "jobf" }
  elseif name == "export" then
    local args = vim.split(rest:gsub("\\ ", "_"), "%s+", { trimempty = true })
    local n = #args + (rest:match("[^\\]%s$") and 1 or 0)
    if n <= 3 then return vim.fn.getcompletion(lead, n <= 2 and "file" or "dir") end
    values = { "--plugins", "-P", "--target", "--nav", "--no-nav", "--rename-short", "--verify", "--compose-plain", "--kotlin-lib", "--no-tidy", "--no-jdk-helper" }
  elseif name == "references" or name == "references-supers" or name == "implementations" then
    values = { "picker", "quickfix", "trouble" }
  elseif name == "fallbacks" then
    values = { "cached", "all", "picker", "quickfix", "trouble" }
  end
  table.sort(values)
  return vim.tbl_filter(function(s) return vim.startswith(s, lead) end, values)
end

local function apply_maps(buf, state)
  for _, key in ipairs(state.maps) do
    pcall(vim.keymap.del, "n", key, { buffer = buf })
  end
  state.maps = {}
  local function map(key, spec)
    if key and key ~= "" then
      state.maps[#state.maps + 1] = key
      vim.keymap.set("n", key, function()
        M.run(spec[1])
      end, { buffer = buf, desc = spec[2]:lower() })
    end
  end
  local has_dexrs_lsp = lsp.get_client(state.root, buf) ~= nil
  for _, spec in ipairs(specs) do
    local name = spec[4] or spec[1]
    if state.file or vim.tbl_contains({ "smali", "classes", "methods", "fields", "fallbacks", "dashboard", "where", "export", "reindex" }, name) then
      local key = config.options.keys[name]
      if config.options.prefix and key and key ~= "" then
        map(config.options.prefix .. key, spec)
      end
      -- When the native `dexrs` LSP client is attached, leave gd/gr/K to native LSP bindings
      -- (unless the user explicitly disabled LSP).
      if config.options.lsp_keys and not has_dexrs_lsp then
        map(config.options.lsp_keys[name], spec)
      end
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
  if file then
    if config.options.readonly and not vim.bo[buf].modified then
      state.original = { vim.bo[buf].readonly, vim.bo[buf].modifiable }
      vim.bo[buf].readonly, vim.bo[buf].modifiable = true, false
    end
    -- Warm the cache without starting a child for every buffer opened in a batch.
    vim.defer_fn(function()
      if attached[buf] == state and vim.api.nvim_buf_is_loaded(buf) then update_outline(buf, state) end
    end, 50)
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
  local group = vim.api.nvim_create_augroup("DexrsNav", { clear = true })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufEnter" }, {
    group = group, pattern = { "*.java", "*.kt" }, callback = function(a) M.attach(a.buf) end,
  })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(a)
      local c = vim.lsp.get_client_by_id(a.data and a.data.client_id)
      -- When another LSP (not dexrs) attaches to an export buffer and dexrs LSP isn't attached,
      -- restore the dex-rs equivalents so export navigation keeps working.
      if c and c.name == "dexrs" then
        return
      end
      vim.schedule(function()
        if attached[a.buf] and vim.api.nvim_buf_is_loaded(a.buf) then
          apply_maps(a.buf, attached[a.buf])
        end
      end)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", { group = group, callback = function(a) attached[a.buf] = nil end })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = function()
    client.stop()
    if package.loaded["dexrs.smali"] then require("dexrs.smali").stop() end
  end })
  lsp.setup()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then M.attach(buf) end
  end
end

return M
