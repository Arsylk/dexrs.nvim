local config = require("dexrs.config")
local client = require("dexrs.client")
local context = require("dexrs.context")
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

local function update_outline(buf, state)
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
  local state = attached[vim.api.nvim_win_get_buf(win)]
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
  { "where", "Show unit and member at cursor", function(c)
    if c.smali then return echo(c.smali.class) end
    local state = attached[c.buf]
    if state and state.outline then return echo(M.statusline(c.win)) end
    query(c, "outline", function(r)
      if attached[c.buf] then attached[c.buf].outline = r end
      echo(M.statusline(c.win))
    end)
  end },
  { "export", "Export an APK or DEX", function(_, a) require("dexrs.export").start(a) end },
  { "input", "Associate the original APK or DEX", function(c, a)
    local function set(path)
      if not path or path == "" then return end
      client.ensure(c.root, function(s, err)
        if not s then return notify_error(err) end
        refresh(c.root)
        echo("Dexrs input: " .. s.meta.input)
      end, { input = util.absolute(path) })
    end
    if a[1] then set(a[1]) else vim.ui.input({ prompt = "Original APK or DEX: ", completion = "file" }, set) end
  end },
  { "reindex", "Rebuild the export index", function(c)
    client.ensure(c.root, function(s, err)
      if not s then return notify_error(err) end
      refresh(c.root)
      echo(("Indexed %d units in %d ms"):format(s.meta.files, s.meta.build_ms))
    end, { force = true })
  end },
  { "status", "Show export and index status", function(c)
    client.request(c.root, { op = "status" }, function(r, err)
      if not r then return notify_error(err) end
      local src = r.has_nav and "nav.jsonl v1" or "map-only"
      local inp = r.has_program and r.input or "no input (smali/implementations need :Dexrs input)"
      echo(("%s: %d units, %d declarations [%s]; %s"):format(r.root, r.meta.files, r.meta.decls, src, inp))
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
  if name == "export" then return spec[3](nil, args) end
  if name == "references" or name == "references-supers" or name == "implementations" then
    if #args > 1 or (args[1] and not vim.tbl_contains({ "picker", "quickfix", "trouble" }, args[1])) then
      return warn("Expected picker, quickfix, or trouble")
    end
  elseif name == "input" then
    if #args > 1 then return warn("Escape spaces in the input path with a backslash") end
  elseif name ~= "classes" and name ~= "methods" and name ~= "fields" and #args > 0 then
    return warn("Unexpected arguments for Dexrs " .. name)
  end
  local ctx = context.context()
  if not ctx.root then return warn("No dex-rs export here; open a mapped source file or :cd to the export") end
  spec[3](ctx, args)
end

function M.complete(lead, line, pos)
  local rest = line:sub(1, pos):match("Dexrs%s+(.*)$") or ""
  local name = rest:match("^(%S+)%s+")
  local values = {}
  if not name then
    values = vim.tbl_keys(commands)
  elseif name == "input" then
    return vim.fn.getcompletion(lead, "file")
  elseif name == "export" then
    local args = vim.split(rest:gsub("\\ ", "_"), "%s+", { trimempty = true })
    local n = #args + (rest:match("[^\\]%s$") and 1 or 0)
    if n <= 3 then return vim.fn.getcompletion(lead, n <= 2 and "file" or "dir") end
    values = { "--plugins", "-P", "--target", "--nav", "--no-nav", "--rename-short", "--verify", "--compose-plain", "--kotlin-lib", "--no-tidy", "--no-jdk-helper" }
  elseif name == "references" or name == "references-supers" or name == "implementations" then
    values = { "picker", "quickfix", "trouble" }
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
  for _, spec in ipairs(specs) do
    local name = spec[4] or spec[1]
    if state.file or vim.tbl_contains({ "smali", "classes", "methods", "fields", "where", "export", "reindex" }, name) then
      local key = config.options.keys[name]
      if config.options.prefix and key and key ~= "" then
        map(config.options.prefix .. key, spec)
      end
      if config.options.lsp_keys then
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
      -- LSP-local gd/gr/K maps are installed after BufReadPost. Restore the
      -- dex-rs equivalents only in export buffers, after the server attaches.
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
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then M.attach(buf) end
  end
end

return M
