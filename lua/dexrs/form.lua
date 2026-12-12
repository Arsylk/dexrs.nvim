-- Interactive keyboard-driven Open Project Form for dexrs.nvim (pure Lua, zero dependencies).
local config = require("dexrs.config")
local util = require("dexrs.util")

local M = {}

local NS = vim.api.nvim_create_namespace("dexrs_form")
local VERIFY_MODES = { "default", "enforce", "report", "off" }

-- Built-in fallback plugin schema used only when `<dexrs> plugins` is unavailable.
local FALLBACK_PLUGINS = {
  {
    id = "cfg-deobf",
    version = "0.1.0",
    options = {
      {
        name = "opaque-predicates",
        kind = "bool",
        default = true,
        doc = "fold constant and algebraically tautological branches",
      },
      {
        name = "unflatten",
        kind = "bool",
        default = true,
        doc = "unflatten switch-dispatcher control-flow state machines",
      },
      {
        name = "max-fuel",
        kind = "int",
        default = 500000,
        min = 0,
        max = 2147483647,
        doc = "maximum fuel spent per method in cfg-deobf",
      },
    },
  },
  {
    id = "smart-naming",
    version = "1.1.2",
    options = {
      {
        name = "impl-naming",
        kind = "bool",
        default = true,
        doc = "class names from supertypes (XImpl), and hierarchy names for locals of meaningless types",
      },
      {
        name = "number-duplicates",
        kind = "bool",
        default = true,
        doc = "number same-named locals from 1 (str1, str2) instead of leaving the first unnumbered (str, str2)",
      },
      {
        name = "deobf-naming",
        kind = "bool",
        default = true,
        doc = "propose class and field names for the classes and fields the alias table renames",
      },
      {
        name = "infer-method-names",
        kind = "bool",
        default = true,
        doc = "name verified trivial accessors get<Field>/set<Field> (requires deobf-naming)",
      },
    },
  },
  {
    id = "string-decrypt",
    version = "2.0.0",
    options = {
      { name = "fold-consts", kind = "bool", default = true, doc = "fold arithmetic and conversions" },
      { name = "fold-helper-calls", kind = "bool", default = true, doc = "fold calls of program methods" },
      {
        name = "fold-reflective-bridges",
        kind = "bool",
        default = true,
        doc = "fold reflective chains; off removes reflective resolution from evaluation",
      },
      { name = "fold-object-invokes", kind = "bool", default = true, doc = "fold calls that return an object" },
      {
        name = "suppress-decoy-lookups",
        kind = "bool",
        default = true,
        doc = "skip reflective name folds whose names are not printable",
      },
      {
        name = "deindirect-reflection",
        kind = "bool",
        default = true,
        doc = "rewrite resolvable reflective calls to direct calls",
      },
      {
        name = "cleanup-reflection",
        kind = "bool",
        default = true,
        doc = "remove dead reflective scaffolding (requires deindirect-reflection)",
      },
      {
        name = "cleanup",
        kind = "bool",
        default = true,
        doc = "remove dead feeder code, except reflective scaffolding and orphan arrays",
      },
      { name = "cleanup-orphan-arrays", kind = "bool", default = true, doc = "remove array builds nothing reads" },
      {
        name = "comments",
        kind = "bool",
        default = true,
        doc = "a method comment listing the strings and assumptions of its folds",
      },
      { name = "inline-forwarders", kind = "bool", default = true, doc = "inline forwarding wrappers" },
      {
        name = "max-table-size",
        kind = "int",
        default = 4000000,
        min = 0,
        max = 2147483647,
        doc = "the most elements an array or string the evaluator builds may have",
      },
      {
        name = "min-sdk",
        kind = "int",
        default = 1,
        min = 1,
        max = 1000,
        doc = "the oldest API level the APK runs on (no manifest is read)",
      },
      {
        name = "device-ranges",
        kind = "bool",
        default = false,
        doc = "fold device- and clock-dependent getters read as ranges (an assumption)",
      },
      {
        name = "appended-key-cipher",
        kind = "bool",
        default = false,
        doc = "read candidate decryptors as appended-key ciphers (an assumption)",
      },
      {
        name = "decryptor-class",
        kind = "str",
        default = "",
        doc = "appended-key-cipher: a class whose methods of decryptor-desc are candidates (empty: none)",
      },
      {
        name = "decryptor-desc",
        kind = "str",
        default = "([B)Ljava/lang/String;",
        doc = "appended-key-cipher: the descriptor of candidate decryptors",
      },
      {
        name = "cipher",
        kind = "str",
        default = "AES/ECB/PKCS5Padding",
        doc = "appended-key-cipher: the transformation",
      },
      {
        name = "key-tail-len",
        kind = "int",
        default = 16,
        min = 1,
        max = 4096,
        doc = "appended-key-cipher: how many trailing bytes of the blob are the key",
      },
      { name = "script-pipelines", kind = "bool", default = true, doc = "run registered replacement pipelines" },
      {
        name = "trust-statics",
        kind = "bool",
        default = true,
        doc = "assume the program does not tamper with its own statics through code the facts cannot resolve (off: the strict rules)",
      },
    },
  },
}

local cached_plugins = nil
local last_session = nil

--- Return a fresh copy of the built-in fallback plugin schema.
---@return table[]
function M.fallback_plugins()
  return vim.deepcopy(FALLBACK_PLUGINS)
end

--- Clear persisted session selections (primarily for tests).
function M.clear_session()
  last_session = nil
end

--- Unquote a string literal emitted by `dexrs plugins` (`format!("\"{s}\"")`, verbatim without escaping).
---@param raw string
---@return string
local function unquote_default(raw)
  local trimmed = vim.trim(raw)
  if #trimmed >= 2 and trimmed:sub(1, 1) == '"' and trimmed:sub(-1) == '"' then
    return trimmed:sub(2, -2)
  end
  return trimmed
end

--- Parse the stdout of `dexrs plugins` into a structured plugin schema list.
---@param text? string
---@return table[]
function M.parse_plugins_output(text)
  if type(text) ~= "string" or text == "" then
    return {}
  end

  local plugins = {}
  local current = nil
  local last_opt = nil

  for _, raw_line in ipairs(vim.split(text, "\n", { plain = true })) do
    local line = raw_line:gsub("\r$", "")
    if line ~= "" then
      if line:match("^no plugin is compiled into this build") or line:match("%(not compiled into this build%)") then
        current = nil
        last_opt = nil
      elseif not line:match("^%s") then
        local id, version = line:match("^([%w%-%_]+)%s+(%S+)")
        if id then
          current = { id = id, version = version or "", options = {} }
          plugins[#plugins + 1] = current
          last_opt = nil
        end
      elseif current then
        local plug_id, opt_name, spec, def_raw =
          line:match("^%s+%-P%s+([%w%-%_]+)%.([%w%-%_]+)=<([^>]+)>%s+%(default:%s*(.-)%)%s*$")
        if plug_id and opt_name then
          local opt = {
            name = opt_name,
            kind = "str",
            default = "",
            doc = "",
          }
          if spec == "true|false" then
            opt.kind = "bool"
            opt.default = vim.trim(def_raw) == "true"
          elseif spec:match("^integer") then
            opt.kind = "int"
            local min_s, max_s = spec:match("integer%s+(%-?%d+)%.%.=(%-?%d+)")
            if not min_s then
              min_s, max_s = spec:match("integer%s+(%-?%d+)%.%.(%-?%d+)")
            end
            if min_s then opt.min = tonumber(min_s) end
            if max_s then opt.max = tonumber(max_s) end
            opt.default = tonumber(vim.trim(def_raw)) or 0
          elseif spec:find("|", 1, true) then
            opt.kind = "choice"
            opt.choices = vim.split(spec, "|", { plain = true })
            opt.default = unquote_default(def_raw)
          else
            opt.kind = "str"
            opt.default = unquote_default(def_raw)
          end
          current.options[#current.options + 1] = opt
          last_opt = opt
        elseif last_opt then
          local doc = vim.trim(line)
          if doc ~= "" then
            last_opt.doc = last_opt.doc == "" and doc or (last_opt.doc .. " " .. doc)
          end
        end
      end
    end
  end

  return plugins
end

--- Discover compiled plugins by invoking `<dexrs> plugins` (cached per session).
---@param force? boolean re-query binary even when cached
---@return table[]
function M.discover_plugins(force)
  if cached_plugins ~= nil and not force then
    return vim.deepcopy(cached_plugins)
  end

  local bin = require("dexrs.lsp").dexrs_bin()
  local ok, result = pcall(function()
    local proc = vim.system({ bin, "plugins" }, { text = true })
    return proc:wait(3000)
  end)

  if ok and result and result.code == 0 and type(result.stdout) == "string" then
    local parsed = M.parse_plugins_output(result.stdout)
    local explicitly_empty = result.stdout:find("no plugin is compiled into this build", 1, true) ~= nil
      or result.stdout:find("(not compiled into this build)", 1, true) ~= nil
    if #parsed > 0 or explicitly_empty then
      cached_plugins = parsed
      return vim.deepcopy(cached_plugins)
    end
  end

  return M.fallback_plugins()
end

--- Build a fresh default form state for `path` and `plugins`.
---@param path? string
---@param plugins? table[]
---@return table
function M.default_state(path, plugins)
  local lsp_opts = config.options.lsp or {}
  local target = lsp_opts.target == "java" and "java" or "kotlin"
  local list = plugins and vim.deepcopy(plugins) or M.discover_plugins()

  local enabled_plugins = {}
  local expanded_plugins = {}
  local plugin_values = {}

  for _, p in ipairs(list) do
    enabled_plugins[p.id] = false
    expanded_plugins[p.id] = false
    local vals = {}
    for _, opt in ipairs(p.options or {}) do
      vals[opt.name] = opt.default
    end
    plugin_values[p.id] = vals
  end

  return {
    path = path or "",
    target = target,
    verify = "default",
    rename_short = false,
    no_tidy = false,
    compose_plain = false,
    export_all = lsp_opts.export_all == true,
    mapping_file = "",
    project_file = "",
    plugins = list,
    enabled_plugins = enabled_plugins,
    expanded_plugins = expanded_plugins,
    plugin_values = plugin_values,
  }
end

--- Apply persisted session choices (excluding per-file `mapping_file` and `project_file`).
---@param state table
local function apply_session(state)
  if not last_session then return end
  if last_session.target == "kotlin" or last_session.target == "java" then
    state.target = last_session.target
  end
  if vim.tbl_contains(VERIFY_MODES, last_session.verify) then
    state.verify = last_session.verify
  end
  state.rename_short = last_session.rename_short == true
  state.no_tidy = last_session.no_tidy == true
  state.compose_plain = last_session.compose_plain == true
  state.export_all = last_session.export_all == true

  for _, p in ipairs(state.plugins or {}) do
    if last_session.enabled_plugins and last_session.enabled_plugins[p.id] ~= nil then
      state.enabled_plugins[p.id] = last_session.enabled_plugins[p.id] == true
    end
    if last_session.expanded_plugins and last_session.expanded_plugins[p.id] ~= nil then
      state.expanded_plugins[p.id] = last_session.expanded_plugins[p.id] == true
    end
    local saved_vals = last_session.plugin_values and last_session.plugin_values[p.id]
    if type(saved_vals) == "table" then
      for _, opt in ipairs(p.options or {}) do
        local v = saved_vals[opt.name]
        if v ~= nil and type(v) == type(opt.default) then
          if opt.kind ~= "choice" or not opt.choices or vim.tbl_contains(opt.choices, v) then
            state.plugin_values[p.id][opt.name] = v
          end
        end
      end
    end
  end
end

--- Save reusable session preferences from `state`.
---@param state table
local function save_session(state)
  last_session = {
    target = state.target,
    verify = state.verify,
    rename_short = state.rename_short == true,
    no_tidy = state.no_tidy == true,
    compose_plain = state.compose_plain == true,
    export_all = state.export_all == true,
    enabled_plugins = vim.deepcopy(state.enabled_plugins or {}),
    expanded_plugins = vim.deepcopy(state.expanded_plugins or {}),
    plugin_values = vim.deepcopy(state.plugin_values or {}),
  }
end

--- Count how many options of plugin `p` currently differ from their schema defaults.
---@param state table
---@param p table
---@return integer
local function count_custom_options(state, p)
  local vals = state.plugin_values and state.plugin_values[p.id] or {}
  local n = 0
  for _, opt in ipairs(p.options or {}) do
    local cur = vals[opt.name]
    if cur ~= nil and cur ~= opt.default then
      n = n + 1
    end
  end
  return n
end

--- Convert form state into the clean options table passed to `lsp.open_project` / `open.open_live`.
---@param state table
---@return table
function M.build_open_opts(state)
  local target = state.target == "java" and "java" or "kotlin"
  local verify = (state.verify and state.verify ~= "" and state.verify ~= "default") and state.verify or nil

  local plugins = {}
  local plugin_options = {}
  for _, p in ipairs(state.plugins or {}) do
    if state.enabled_plugins and state.enabled_plugins[p.id] then
      plugins[#plugins + 1] = p.id
      local vals = state.plugin_values and state.plugin_values[p.id] or {}
      for _, opt in ipairs(p.options or {}) do
        local cur = vals[opt.name]
        if cur ~= nil and cur ~= opt.default then
          local formatted
          if opt.kind == "bool" then
            formatted = cur and "true" or "false"
          else
            formatted = tostring(cur)
          end
          plugin_options[p.id .. "." .. opt.name] = formatted
        end
      end
    end
  end

  local project_file = type(state.project_file) == "string" and vim.trim(state.project_file) or ""
  local mapping_file = type(state.mapping_file) == "string" and vim.trim(state.mapping_file) or ""

  return {
    target = target,
    verify = verify,
    rename_short = state.rename_short == true,
    no_tidy = state.no_tidy == true,
    compose_plain = (target == "kotlin") and (state.compose_plain == true) or false,
    export_all = state.export_all == true,
    plugins = plugins,
    plugin_options = plugin_options,
    project_file = project_file ~= "" and project_file or nil,
    mapping_file = mapping_file ~= "" and mapping_file or nil,
  }
end

--- Detect an adjacent `mapping.txt` in the target's directory as a non-intrusive hint.
---@param path string
---@return string?
local function detect_adjacent_mapping(path)
  if not path or path == "" then return nil end
  local abs = util.absolute(path)
  local st = vim.uv.fs_stat(abs)
  local dir = (st and st.type == "directory") and abs or vim.fs.dirname(abs)
  if not dir or dir == "" then return nil end
  local candidate = vim.fs.joinpath(dir, "mapping.txt")
  local cst = vim.uv.fs_stat(candidate)
  if cst and cst.type == "file" then
    return candidate
  end
  return nil
end

--- Format a display path concisely relative to cwd or home when possible.
---@param p string
---@return string
local function short_path(p)
  if not p or p == "" then return "" end
  local ok, rel = pcall(vim.fn.fnamemodify, p, ":~:.")
  if ok and type(rel) == "string" and rel ~= "" then
    return rel
  end
  return p
end

--- Cycle through `list` in direction (+1 or -1).
---@param list string[]
---@param cur string
---@param step integer
---@return string
local function cycle_list(list, cur, step)
  if not list or #list == 0 then return cur end
  local idx = 1
  for i, v in ipairs(list) do
    if v == cur then
      idx = i
      break
    end
  end
  local next_idx = ((idx - 1 + step) % #list) + 1
  return list[next_idx]
end

--- Cycle through VERIFY_MODES in direction (+1 or -1).
---@param cur string
---@param step integer
---@return string
local function cycle_verify(cur, step)
  return cycle_list(VERIFY_MODES, cur, step)
end

--- Open the interactive floating Open Project Form for `path`.
---@param path string
---@param callbacks? { on_submit?: fun(opts: table), on_plain?: fun(), on_cancel?: fun(), plugins?: table[], fresh?: boolean }
---@return table handle `{ buf, win, state, close, render, move, toggle_at_cursor, reset_at_cursor, expand_at_cursor, select_field, submit }`
function M.open(path, callbacks)
  callbacks = callbacks or {}
  local prev_win = vim.api.nvim_get_current_win()
  local plugins = callbacks.plugins and vim.deepcopy(callbacks.plugins) or M.discover_plugins()
  local state = M.default_state(path, plugins)
  if not callbacks.fresh then
    apply_session(state)
  end
  local detected_mapping = detect_adjacent_mapping(path)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "dexrs-form"

  local closed = false
  local win = nil
  local augroup = vim.api.nvim_create_augroup("dexrs_form_" .. buf, { clear = true })
  local items = {} -- [lnum] = item descriptor
  local interactive_lines = {} -- sorted list of interactive 1-based line numbers
  local key_to_line = {} -- [item.key] = lnum
  local snapping = false

  local function compute_dimensions(line_count)
    local cols = vim.o.columns
    local rows = vim.o.lines
    local max_w = math.max(10, cols - 4)
    if cols <= 4 then
      max_w = math.max(1, cols - 2)
    end
    local desired_w = math.min(92, math.max(72, math.floor(cols * 0.72)))
    local width = math.min(desired_w, max_w)

    local max_h = math.max(4, rows - 4)
    if rows <= 4 then
      max_h = math.max(1, rows - 2)
    end
    local height = math.max(1, math.min(line_count, max_h))
    local row = math.max(0, math.floor((rows - height - 2) / 2))
    local col = math.max(0, math.floor((cols - width - 2) / 2))
    return width, height, row, col
  end

  local function build_footer(width)
    local full = callbacks.on_plain
        and " <Space>/<CR>: edit  <Tab>/l/h: expand  x: reset  R: defaults  o/<C-s>: open  p: raw  q: cancel "
      or " <Space>/<CR>: edit  <Tab>/l/h: expand  x: reset  R: defaults  o/<C-s>: open  q: cancel "
    if #full <= width - 2 then
      return full
    end
    local compact = callbacks.on_plain
        and " <CR>: edit  <Tab>: expand  x: reset  o: open  p: raw  q: quit "
      or " <CR>: edit  <Tab>: expand  x: reset  o: open  q: quit "
    if #compact <= width - 2 then
      return compact
    end
    return " <CR>: edit  o: open  q: quit "
  end

  local function build_lines(width)
    local lines = {}
    local marks = {} -- { lnum (1-based), col_start, col_end, hl }
    local new_items = {}
    local new_interactive = {}
    local new_key_to_line = {}

    local function push(text, item, row_marks)
      local lnum = #lines + 1
      lines[lnum] = text
      if item then
        new_items[lnum] = item
        new_interactive[#new_interactive + 1] = lnum
        if item.key then
          new_key_to_line[item.key] = lnum
        end
      end
      if row_marks then
        for _, m in ipairs(row_marks) do
          marks[#marks + 1] = { lnum, m[1], m[2], m[3] }
        end
      end
    end

    local function push_section(title)
      local prefix = "  ── " .. title .. " "
      local fill_len = math.max(2, width - vim.fn.strdisplaywidth(prefix) - 2)
      local line = prefix .. string.rep("─", fill_len)
      push(line, nil, { { 0, #line, "Title" } })
    end

    -- Header showing target binary/dir
    local base = path ~= "" and vim.fs.basename(path) or "(no target)"
    local spath = short_path(path)
    local hdr_prefix = "  Target: "
    local hdr = hdr_prefix .. base
    local hdr_marks = {
      { 0, #hdr_prefix, "Comment" },
      { #hdr_prefix, #hdr, "Title" },
    }
    if spath ~= "" and spath ~= base then
      local tail = "  (" .. spath .. ")"
      local start_c = #hdr
      hdr = hdr .. tail
      hdr_marks[#hdr_marks + 1] = { start_c, #hdr, "Comment" }
    end
    push(hdr, nil, hdr_marks)
    push("", nil)

    -- Section 1: Decompilation
    push_section("Decompilation")

    -- Target language
    do
      local label = "  Language target       "
      local val = state.target
      local hint = "   (kotlin ↔ java)"
      local line = label .. val .. hint
      push(line, { key = "target", kind = "target" }, {
        { #label, #label + #val, "Special" },
        { #label + #val, #line, "Comment" },
      })
    end

    -- Verifier mode
    do
      local label = "  Verifier mode         "
      local val = state.verify
      local desc
      if val == "default" then
        local eff = state.target == "kotlin" and "enforce" or "off"
        desc = "   (auto: " .. eff .. " for " .. state.target .. ")"
      else
        desc = "   (default | enforce | report | off)"
      end
      local val_hl = val == "off" and "DiagnosticWarn" or (val == "default" and "Special" or "DiagnosticOk")
      local line = label .. val .. desc
      push(line, { key = "verify", kind = "verify" }, {
        { #label, #label + #val, val_hl },
        { #label + #val, #line, "Comment" },
      })
    end

    local function push_bool_row(key, label, flag_hint, checked, dimmed_note)
      local box = checked and "[x]" or "[ ]"
      local prefix = "  " .. box .. " "
      local pad = math.max(2, 30 - #label)
      local body = prefix .. label .. string.rep(" ", pad) .. flag_hint
      local row_marks = {
        { 2, 5, checked and "DiagnosticOk" or "Comment" },
        { #prefix + #label + pad, #body, "Comment" },
      }
      if dimmed_note then
        body = body .. "  " .. dimmed_note
        row_marks = { { 0, #body, "Comment" } }
      end
      push(body, { key = key, kind = "bool", field = key }, row_marks)
    end

    push_bool_row("rename_short", "Rename short names", "--rename-short", state.rename_short)
    push_bool_row("no_tidy", "Disable tidy passes", "--no-tidy", state.no_tidy)
    push_bool_row(
      "compose_plain",
      "Compose plain",
      "--compose-plain",
      state.compose_plain,
      state.target ~= "kotlin" and "(kotlin only)" or nil
    )
    push_bool_row("export_all", "Eager export all", "--export-all", state.export_all)

    push("", nil)

    -- Section 2: Files
    push_section("Files")

    local function push_path_row(key, label, value, hint)
      local prefix = "  " .. label .. string.rep(" ", math.max(2, 22 - #label))
      local has_val = type(value) == "string" and vim.trim(value) ~= ""
      local disp = has_val and short_path(value) or "(none)"
      local line = prefix .. disp
      local row_marks = {
        { #prefix, #line, has_val and "String" or "Comment" },
      }
      if not has_val and hint then
        local s = #line
        line = line .. "  " .. hint
        row_marks[#row_marks + 1] = { s, #line, "Comment" }
      end
      push(line, { key = key, kind = "path", field = key }, row_marks)
    end

    push_path_row(
      "mapping_file",
      "Mapping file",
      state.mapping_file,
      detected_mapping and ("[hint: " .. vim.fs.basename(detected_mapping) .. " found]") or "(ProGuard / Tiny v2 / JOBF)"
    )
    push_path_row("project_file", "Project file", state.project_file, "(.dexrs-project.json sidecar)")

    push("", nil)

    -- Section 3: Plugins
    push_section("Plugins (-P <plugin>.<opt>=<val>)")

    if #(state.plugins or {}) == 0 then
      local empty_msg = "  (no plugins compiled into this build)"
      push(empty_msg, nil, { { 0, #empty_msg, "Comment" } })
    end

    for _, p in ipairs(state.plugins or {}) do
      local enabled = state.enabled_plugins[p.id] == true
      local expanded = state.expanded_plugins[p.id] == true
      local custom_n = count_custom_options(state, p)

      local arrow = expanded and "▾" or "▸"
      local box = enabled and "[x]" or "[ ]"
      local pre = "  " .. arrow .. " " .. box .. " "
      local name_col_start = #pre
      local name_col_end = name_col_start + #p.id
      local pad = math.max(2, 18 - #p.id)
      local ver = p.version ~= "" and ("v" .. p.version) or ""
      local line = pre .. p.id .. string.rep(" ", pad) .. ver
      local row_marks = {
        { 2, 2 + #arrow, "Special" },
        { 2 + #arrow + 1, 2 + #arrow + 4, enabled and "DiagnosticOk" or "Comment" },
        { name_col_start, name_col_end, enabled and "DiagnosticOk" or "Special" },
        { name_col_end + pad, #line, "Comment" },
      }
      if custom_n > 0 then
        local badge = string.format("  (%d custom)", custom_n)
        local b_start = #line
        line = line .. badge
        row_marks[#row_marks + 1] = { b_start, #line, "DiagnosticWarn" }
      end

      push(line, { key = "plugin:" .. p.id, kind = "plugin", plugin = p }, row_marks)

      if expanded then
        local vals = state.plugin_values[p.id] or {}
        for _, opt in ipairs(p.options or {}) do
          local cur = vals[opt.name]
          if cur == nil then cur = opt.default end
          local modified = cur ~= opt.default
          local opt_key = "opt:" .. p.id .. "." .. opt.name

          local opt_line
          local opt_marks = {}
          if opt.kind == "bool" then
            local obox = cur and "[x]" or "[ ]"
            local indent = "      "
            local marker = modified and "*" or " "
            local left = indent .. obox .. marker .. opt.name
            local opad = math.max(2, 34 - #opt.name)
            opt_line = left .. string.rep(" ", opad) .. (opt.doc or "")
            if not enabled then
              opt_marks = { { 0, #opt_line, "Comment" } }
            else
              opt_marks[#opt_marks + 1] = { #indent, #indent + 3, cur and "DiagnosticOk" or "Comment" }
              if modified then
                opt_marks[#opt_marks + 1] = { #indent + 3, #indent + 4, "DiagnosticWarn" }
                opt_marks[#opt_marks + 1] = { #indent + 4, #left, "DiagnosticWarn" }
              end
              opt_marks[#opt_marks + 1] = { #left + opad, #opt_line, "Comment" }
            end
          else
            local indent = "      "
            local marker = modified and "*" or " "
            local val_str = opt.kind == "str" and string.format("%q", tostring(cur)) or tostring(cur)
            local name_part = indent .. marker .. opt.name .. " = "
            local val_start = #name_part
            local val_end = val_start + #val_str
            local meta_str = ""
            if opt.kind == "int" and opt.min ~= nil and opt.max ~= nil then
              meta_str = string.format(" [%d..%d]", opt.min, opt.max)
            elseif opt.kind == "choice" and opt.choices and #opt.choices > 0 then
              meta_str = " [" .. table.concat(opt.choices, "|") .. "]"
            end
            local left = name_part .. val_str .. meta_str
            local doc_str = opt.doc or ""
            local opad = doc_str ~= "" and math.max(2, 38 - (#opt.name + 3 + #val_str + #meta_str)) or 0
            opt_line = doc_str ~= "" and (left .. string.rep(" ", opad) .. doc_str) or left
            if not enabled then
              opt_marks = { { 0, #opt_line, "Comment" } }
            else
              if modified then
                opt_marks[#opt_marks + 1] = { #indent, #indent + 1, "DiagnosticWarn" }
              end
              local val_hl = modified and "DiagnosticWarn"
                or (opt.kind == "int" and "Number" or (opt.kind == "choice" and "Special" or "String"))
              opt_marks[#opt_marks + 1] = { val_start, val_end, val_hl }
              if meta_str ~= "" then
                opt_marks[#opt_marks + 1] = { val_end, #left, "Comment" }
              end
              if doc_str ~= "" then
                opt_marks[#opt_marks + 1] = { #left + opad, #opt_line, "Comment" }
              end
            end
          end

          push(opt_line, { key = opt_key, kind = "plugin_option", plugin = p, option = opt }, opt_marks)
        end
      end
    end

    push("", nil)

    -- Confirm action row
    do
      local btn = "  ▶ Confirm & Open Project"
      local hint = "   (o / <C-s>)"
      local line = btn .. hint
      push(line, { key = "submit", kind = "submit" }, {
        { 0, #btn, "DiagnosticOk" },
        { #btn, #line, "Comment" },
      })
    end

    return lines, marks, new_items, new_interactive, new_key_to_line
  end

  local function current_item()
    if not win or not vim.api.nvim_win_is_valid(win) then return nil, nil end
    local lnum = vim.api.nvim_win_get_cursor(win)[1]
    return items[lnum], lnum
  end

  local function snap_to_nearest(lnum)
    if #interactive_lines == 0 then return 1 end
    if items[lnum] then return lnum end
    local best = interactive_lines[1]
    local best_dist = math.abs(lnum - best)
    for _, candidate in ipairs(interactive_lines) do
      local d = math.abs(lnum - candidate)
      if d < best_dist then
        best, best_dist = candidate, d
      end
    end
    return best
  end

  local function set_cursor_line(lnum)
    if not win or not vim.api.nvim_win_is_valid(win) then return end
    local max_l = vim.api.nvim_buf_line_count(buf)
    local target_l = math.max(1, math.min(lnum, max_l))
    snapping = true
    pcall(vim.api.nvim_win_set_cursor, win, { target_l, 2 })
    snapping = false
  end

  local function refocus()
    if not closed and win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_set_current_win, win)
    end
  end

  local function render(preserve_key)
    if closed or not vim.api.nvim_buf_is_valid(buf) then return end
    local keep_key = preserve_key
    local saved_view = nil
    if win and vim.api.nvim_win_is_valid(win) then
      saved_view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
      if not keep_key then
        local cur = items[vim.api.nvim_win_get_cursor(win)[1]]
        keep_key = cur and cur.key or nil
      end
    end

    local width = compute_dimensions(1)
    local lines, marks, new_items, new_interactive, new_key_to_line = build_lines(width)
    local _, height, row, col = compute_dimensions(#lines)

    items = new_items
    interactive_lines = new_interactive
    key_to_line = new_key_to_line

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false

    vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
    for _, m in ipairs(marks) do
      local lnum, cs, ce, hl = m[1], m[2], m[3], m[4]
      local line_len = #(lines[lnum] or "")
      if cs < ce and cs < line_len then
        pcall(vim.api.nvim_buf_set_extmark, buf, NS, lnum - 1, cs, {
          end_col = math.min(ce, line_len),
          hl_group = hl,
        })
      end
    end

    local win_cfg = {
      relative = "editor",
      row = row,
      col = col,
      width = width,
      height = height,
      style = "minimal",
      border = "rounded",
      title = " dexrs — Open Project ",
      title_pos = "center",
      footer = build_footer(width),
      footer_pos = "center",
    }

    if not win or not vim.api.nvim_win_is_valid(win) then
      win = vim.api.nvim_open_win(buf, true, win_cfg)
      vim.wo[win].cursorline = true
      vim.wo[win].wrap = false
      vim.wo[win].number = false
      vim.wo[win].relativenumber = false
      vim.wo[win].signcolumn = "no"
    else
      vim.api.nvim_win_set_config(win, win_cfg)
    end

    local target_line = (keep_key and key_to_line[keep_key]) or interactive_lines[1] or 1
    if saved_view then
      local max_l = math.max(1, #lines)
      local clamped_l = math.max(1, math.min(target_line, max_l))
      saved_view.lnum = clamped_l
      saved_view.col = 2
      local top = math.max(1, math.min(saved_view.topline or 1, max_l))
      if top > clamped_l then
        top = clamped_l
      end
      saved_view.topline = top
      snapping = true
      pcall(vim.api.nvim_win_call, win, function()
        vim.fn.winrestview(saved_view)
      end)
      snapping = false
    else
      set_cursor_line(target_line)
    end
  end

  local function close()
    if closed then return end
    closed = true
    pcall(vim.api.nvim_del_augroup_by_id, augroup)
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    if prev_win and vim.api.nvim_win_is_valid(prev_win) then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
  end

  local function submit()
    if closed then return end
    local opts = M.build_open_opts(state)
    save_session(state)
    close()
    if callbacks.on_submit then
      callbacks.on_submit(opts)
    end
    return opts
  end

  local function move(delta)
    if #interactive_lines == 0 or not win or not vim.api.nvim_win_is_valid(win) then return end
    local cur = vim.api.nvim_win_get_cursor(win)[1]
    local idx = 1
    for i, l in ipairs(interactive_lines) do
      if l == cur then
        idx = i
        break
      elseif l > cur then
        idx = delta > 0 and (i - 1) or i
        break
      else
        idx = i
      end
    end
    local next_idx = math.max(1, math.min(#interactive_lines, idx + delta))
    set_cursor_line(interactive_lines[next_idx])
  end

  local function select_field(key)
    local lnum = key_to_line[key]
    if lnum then
      set_cursor_line(lnum)
      return true
    end
    return false
  end

  local function expand_at_cursor(mode)
    -- mode: "toggle" | "expand" | "collapse"
    local item = current_item()
    if not item then return end

    if item.kind == "target" then
      state.target = state.target == "kotlin" and "java" or "kotlin"
      render(item.key)
      return
    elseif item.kind == "verify" then
      local step = mode == "collapse" and -1 or 1
      state.verify = cycle_verify(state.verify, step)
      render(item.key)
      return
    elseif item.kind == "plugin" then
      local id = item.plugin.id
      if mode == "expand" then
        state.expanded_plugins[id] = true
      elseif mode == "collapse" then
        state.expanded_plugins[id] = false
      else
        state.expanded_plugins[id] = not state.expanded_plugins[id]
      end
      render(item.key)
      return
    elseif item.kind == "plugin_option" then
      if mode == "expand" and item.option.kind == "choice" and item.option.choices then
        local vals = state.plugin_values[item.plugin.id]
        vals[item.option.name] = cycle_list(item.option.choices, vals[item.option.name], 1)
        render(item.key)
      elseif mode == "collapse" or mode == "toggle" then
        local id = item.plugin.id
        state.expanded_plugins[id] = false
        render("plugin:" .. id)
      end
      return
    end
  end

  local function toggle_at_cursor()
    local item = current_item()
    if not item then return end

    if item.kind == "submit" then
      submit()
      return
    elseif item.kind == "target" then
      state.target = state.target == "kotlin" and "java" or "kotlin"
      render(item.key)
      return
    elseif item.kind == "verify" then
      state.verify = cycle_verify(state.verify, 1)
      render(item.key)
      return
    elseif item.kind == "bool" then
      state[item.field] = not state[item.field]
      render(item.key)
      return
    elseif item.kind == "path" then
      local prompt = item.field == "mapping_file"
          and "Mapping file (ProGuard / Tiny v2 / JOBF): "
        or "Project sidecar file (.dexrs-project.json): "
      local default_val = state[item.field]
      if (not default_val or default_val == "") and item.field == "mapping_file" and detected_mapping then
        default_val = detected_mapping
      end
      vim.ui.input({ prompt = prompt, default = default_val or "", completion = "file" }, function(input)
        if closed then return end
        refocus()
        if input == nil then return end
        state[item.field] = vim.trim(input)
        render(item.key)
      end)
      return
    elseif item.kind == "plugin" then
      local id = item.plugin.id
      local next_enabled = not state.enabled_plugins[id]
      state.enabled_plugins[id] = next_enabled
      if next_enabled then
        state.expanded_plugins[id] = true
      end
      render(item.key)
      return
    elseif item.kind == "plugin_option" then
      local p = item.plugin
      local opt = item.option
      local vals = state.plugin_values[p.id]
      if opt.kind == "bool" then
        vals[opt.name] = not vals[opt.name]
        render(item.key)
      elseif opt.kind == "choice" then
        vals[opt.name] = cycle_list(opt.choices, vals[opt.name], 1)
        render(item.key)
      elseif opt.kind == "int" then
        local range_str = (opt.min ~= nil and opt.max ~= nil) and string.format(" [%d..%d]", opt.min, opt.max) or ""
        vim.ui.input({
          prompt = string.format("%s.%s%s: ", p.id, opt.name, range_str),
          default = tostring(vals[opt.name]),
        }, function(input)
          if closed then return end
          refocus()
          if input == nil then return end
          local trimmed = vim.trim(input)
          if not trimmed:match("^%-?%d+$") then
            util.notify("Expected integer for " .. p.id .. "." .. opt.name, vim.log.levels.WARN)
            return
          end
          local num = tonumber(trimmed)
          if not num then
            util.notify("Invalid integer for " .. p.id .. "." .. opt.name, vim.log.levels.WARN)
            return
          end
          if (opt.min ~= nil and num < opt.min) or (opt.max ~= nil and num > opt.max) then
            util.notify(
              string.format("%s.%s must be in range %d..%d", p.id, opt.name, opt.min or 0, opt.max or 0),
              vim.log.levels.WARN
            )
            return
          end
          vals[opt.name] = num
          render(item.key)
        end)
      else
        vim.ui.input({
          prompt = string.format("%s.%s: ", p.id, opt.name),
          default = tostring(vals[opt.name] or ""),
        }, function(input)
          if closed then return end
          refocus()
          if input == nil then return end
          vals[opt.name] = input
          render(item.key)
        end)
      end
      return
    end
  end

  local function reset_at_cursor()
    local item = current_item()
    if not item then return end

    if item.kind == "path" then
      state[item.field] = ""
      render(item.key)
    elseif item.kind == "plugin_option" then
      state.plugin_values[item.plugin.id][item.option.name] = item.option.default
      render(item.key)
    elseif item.kind == "plugin" then
      local p = item.plugin
      local had_custom = count_custom_options(state, p) > 0
      for _, opt in ipairs(p.options or {}) do
        state.plugin_values[p.id][opt.name] = opt.default
      end
      if not had_custom then
        state.enabled_plugins[p.id] = false
      end
      render(item.key)
    elseif item.kind == "verify" then
      state.verify = "default"
      render(item.key)
    elseif item.kind == "target" then
      local def = (config.options.lsp and config.options.lsp.target) or "kotlin"
      state.target = def == "java" and "java" or "kotlin"
      render(item.key)
    elseif item.kind == "bool" then
      if item.field == "export_all" then
        state.export_all = (config.options.lsp and config.options.lsp.export_all == true) or false
      else
        state[item.field] = false
      end
      render(item.key)
    end
  end

  local function reset_all()
    local fresh = M.default_state(state.path, state.plugins)
    for k, v in pairs(fresh) do
      state[k] = v
    end
    render("target")
  end

  -- Initial render & window creation
  render("target")

  -- Keymaps
  local map_opts = { buffer = buf, nowait = true, silent = true }
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, vim.tbl_extend("force", map_opts, { desc = desc }))
  end

  map("j", function() move(1) end, "dexrs form: next field")
  map("<Down>", function() move(1) end, "dexrs form: next field")
  map("k", function() move(-1) end, "dexrs form: previous field")
  map("<Up>", function() move(-1) end, "dexrs form: previous field")
  map("<Space>", toggle_at_cursor, "dexrs form: toggle/edit field")
  map("<CR>", toggle_at_cursor, "dexrs form: toggle/edit field")
  map("<Tab>", function() expand_at_cursor("toggle") end, "dexrs form: toggle plugin options")
  map("l", function() expand_at_cursor("expand") end, "dexrs form: expand plugin / cycle")
  map("h", function() expand_at_cursor("collapse") end, "dexrs form: collapse plugin / cycle")
  map("x", reset_at_cursor, "dexrs form: clear/reset field")
  map("<BS>", reset_at_cursor, "dexrs form: clear/reset field")
  map("R", reset_all, "dexrs form: reset all to defaults")
  map("o", submit, "dexrs form: confirm and open")
  map("<C-s>", submit, "dexrs form: confirm and open")

  local function cancel()
    if closed then return end
    close()
    if callbacks.on_cancel then
      callbacks.on_cancel()
    end
  end
  map("q", cancel, "dexrs form: cancel")
  map("<Esc>", cancel, "dexrs form: cancel")

  if callbacks.on_plain then
    map("p", function()
      if closed then return end
      close()
      callbacks.on_plain()
    end, "dexrs form: open raw file")
  end

  -- Keep cursor on interactive rows even on mouse click / G / gg
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = augroup,
    buffer = buf,
    callback = function()
      if closed or snapping or not win or not vim.api.nvim_win_is_valid(win) then return end
      local lnum = vim.api.nvim_win_get_cursor(win)[1]
      if not items[lnum] then
        set_cursor_line(snap_to_nearest(lnum))
      end
    end,
  })

  -- Recompute dimensions & recenter cleanly when editor is resized
  vim.api.nvim_create_autocmd("VimResized", {
    group = augroup,
    callback = function()
      if closed or not win or not vim.api.nvim_win_is_valid(win) then return end
      render()
    end,
  })

  -- Treat external window close (:q / :close / nvim_win_close) as cancel
  vim.api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    pattern = tostring(win),
    once = true,
    callback = function()
      if closed then return end
      closed = true
      pcall(vim.api.nvim_del_augroup_by_id, augroup)
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
      if callbacks.on_cancel then
        callbacks.on_cancel()
      end
    end,
  })

  return {
    buf = buf,
    win = win,
    state = state,
    close = close,
    cancel = cancel,
    render = render,
    move = move,
    toggle_at_cursor = toggle_at_cursor,
    reset_at_cursor = reset_at_cursor,
    expand_at_cursor = expand_at_cursor,
    select_field = select_field,
    submit = submit,
  }
end

return M
