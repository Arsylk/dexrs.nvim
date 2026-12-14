-- Native Snacks.nvim (and vim.ui.select fallback) pickers for `dexrs lsp` (v0.2.0+).
local config = require("dexrs.config")
local context = require("dexrs.context")
local lsp = require("dexrs.lsp")
local util = require("dexrs.util")
local M = {}

local function snacks()
  if config.options.picker ~= "select" then
    local ok, picker = pcall(require, "snacks.picker")
    if ok then return picker end
  end
end

local last_src_root = nil

--- Best-effort map from a DEX descriptor (`Lpkg/Cls$Inner;->...`) to an already-exported file
--- under `src_root`, enabling instant Snacks file previews without triggering decompilation.
---@param src_root? string
---@param descriptor? string
---@return string?
local function exported_file_for_descriptor(src_root, descriptor)
  if not src_root or src_root == "" or not descriptor or descriptor == "" then return nil end
  local cls = descriptor:match("^L([^;]+);")
  if not cls then return nil end
  local pkg, simple = cls:match("^(.*)/([^/]+)$")
  local top = (simple or cls):match("^([^$]+)") or (simple or cls)
  local stem = pkg and (pkg .. "/" .. top) or top
  for _, ext in ipairs({ ".kt", ".java" }) do
    local cand = vim.fs.joinpath(src_root, stem .. ext)
    if vim.uv.fs_stat(cand) then
      return cand
    end
  end
  return nil
end

---@return string?
local function active_src_root()
  local active = lsp.active_project()
  local root = active and active.summary and active.summary.srcRoot
  if type(root) == "string" and root ~= "" then
    return root
  end
  return last_src_root
end

--- Smart previewer for Dexrs Snacks pickers: uses Snacks' built-in file preview whenever the
--- target file has been materialized on disk (e.g. via `export_all = true` or prior open),
--- and otherwise shows a clean summary instead of a missing-file error.
local function dexrs_preview(ctx)
  local item = ctx.item
  if item then
    local src_root = active_src_root()
    if not item.file and item.descriptor and src_root then
      local found = exported_file_for_descriptor(src_root, item.descriptor)
      if found then
        item.file = found
      end
    end
    if item.file and vim.uv.fs_stat(item.file) then
      return require("snacks.picker.preview").file(ctx)
    end
  end
  local lines = {}
  if item then
    if item.text and item.text ~= "" then
      lines[#lines + 1] = item.text
    end
    if item.descriptor and item.descriptor ~= "" then
      lines[#lines + 1] = ""
      lines[#lines + 1] = "Descriptor: " .. item.descriptor
    end
    if item.file and item.file ~= "" then
      lines[#lines + 1] = "Cache path: " .. item.file
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "(Not yet materialized on disk — press <CR> to decompile, or run :Dexrs export-all)"
  end
  ctx.preview:set_lines(lines)
end

local function pick(picker, opts, tag)
  opts.format = opts.format or "text"
  opts.layout = opts.layout or { preset = "ivy" }
  if opts.preview == nil then
    opts.preview = dexrs_preview
  end
  opts.confirm = opts.confirm or function(p, item)
    p:close()
    if item and item.dexrs_loc then
      context.jump(item.dexrs_loc, nil, tag)
    elseif item and item.on_confirm then
      item.on_confirm(item)
    end
  end
  return picker.pick(opts)
end

--- Fetch the active project's materialized `srcRoot` directory (async).
---@param cb fun(src_root?: string, status?: table)
function M.with_src_root(cb)
  lsp.request(nil, "dexrs/status", {}, function(st, err)
    if err or not st then return cb(nil, nil) end
    local summary = st.summary or st
    local root = summary and summary.srcRoot
    if root and root ~= "" then
      last_src_root = root
    end
    cb(root, st)
  end)
end

--- Browse all exported files under `srcRoot` using Snacks `files` (or `:edit <srcRoot>` fallback).
function M.files()
  M.with_src_root(function(src_root, st)
    if not src_root or src_root == "" then
      return util.notify("No active dexrs project (run :Dexrs open <apk>)", vim.log.levels.WARN)
    end
    vim.fn.mkdir(src_root, "p")
    local summary = st and (st.summary or st)
    local proj_name = (summary and summary.name) or (lsp.active_project() and lsp.active_project().name)
    local title = proj_name and ("Dexrs exported files [" .. proj_name .. "]") or "Dexrs exported files"
    local picker = snacks()
    if picker and picker.files then
      picker.files({ cwd = src_root, title = title })
    else
      vim.cmd.edit(vim.fn.fnameescape(src_root))
    end
  end)
end

--- Live-grep across all exported files under `srcRoot` using Snacks `grep`.
---@param initial_query? string
function M.grep(initial_query)
  M.with_src_root(function(src_root, st)
    if not src_root or src_root == "" then
      return util.notify("No active dexrs project (run :Dexrs open <apk>)", vim.log.levels.WARN)
    end
    vim.fn.mkdir(src_root, "p")
    local summary = st and (st.summary or st)
    local proj_name = (summary and summary.name) or (lsp.active_project() and lsp.active_project().name)
    local title = proj_name and ("Dexrs grep [" .. proj_name .. "]") or "Dexrs grep (exported src/)"
    local picker = snacks()
    if picker and picker.grep then
      picker.grep({
        cwd = src_root,
        search = (initial_query and initial_query ~= "") and initial_query or nil,
        title = title,
      })
    else
      util.notify("Snacks picker is required for :Dexrs grep (exported dir: " .. src_root .. ")", vim.log.levels.INFO)
    end
  end)
end

--- Jump to an LSP `Location` (or `WorkspaceSymbol` via `workspaceSymbol/resolve`).
---@param loc table
---@param tag? string
local function jump_lsp_location(loc, tag)
  if not loc or not loc.uri then return end
  local file = vim.uri_to_fname(loc.uri)
  local range = loc.range or {}
  local start = range.start or { line = 0, character = 0 }
  context.jump({
    file = file,
    lnum = (start.line or 0) + 1,
    col = start.character or 0,
    exact = true,
  }, nil, tag)
end

--- Best-effort extract the owning `projectId` of an LSP `WorkspaceSymbol`.
---@param sym table
---@param known_list? table[]
---@return string?
local function symbol_project_id(sym, known_list)
  if type(sym) ~= "table" then return nil end
  if type(sym.data) == "table" then
    local dpid = sym.data.projectId or sym.data.project_id
    if type(dpid) == "string" and dpid ~= "" then return dpid end
  end
  local uri = sym.location and sym.location.uri
  if type(uri) ~= "string" or uri == "" then return nil end
  local fname = vim.uri_to_fname(uri)
  local proj_root = context.cache_project_root(fname)
  if proj_root then
    return vim.fs.basename(proj_root)
  end
  for _, p in ipairs(known_list or {}) do
    local sroot = p.srcRoot
    if type(sroot) == "string" and sroot ~= "" and vim.startswith(fname, sroot) then
      return p.projectId or p.id
    end
  end
  return nil
end

--- Resolve a DEX class or method descriptor to a materialized location and jump to it.
---@param descriptor string
---@param tag? string
function M.jump_to_descriptor(descriptor, tag)
  if not descriptor or descriptor == "" then return end
  local cls = descriptor:match("^(L[^;]+;)") or descriptor
  local query = descriptor:find("->", 1, true) and descriptor or cls
  lsp.request(nil, "workspace/symbol", { query = query }, function(syms, err)
    if err or type(syms) ~= "table" or #syms == 0 then
      -- Fallback: search by class descriptor if exact method lookup missed.
      if query ~= cls then
        return M.jump_to_descriptor(cls, tag)
      end
      return util.notify("Could not resolve symbol: " .. descriptor, vim.log.levels.WARN)
    end
    local active_id = lsp.active_project_id()
    local known = lsp.known_projects()
    local chosen = syms[1]
    local fallback_with_loc = nil
    for _, s in ipairs(syms) do
      local has_loc = s.location and s.location.uri
      if active_id and symbol_project_id(s, known) == active_id then
        chosen = s
        if has_loc then break end
      elseif has_loc and not fallback_with_loc then
        fallback_with_loc = s
      end
    end
    if not (active_id and symbol_project_id(chosen, known) == active_id) and fallback_with_loc then
      chosen = fallback_with_loc
    end
    lsp.request(nil, "workspaceSymbol/resolve", chosen, function(resolved, rerr)
      if rerr or not resolved or not resolved.location then
        if chosen.location and chosen.location.uri then
          return jump_lsp_location(chosen.location, tag)
        end
        return util.notify("Could not materialize " .. descriptor .. ": " .. (rerr or "unknown"), vim.log.levels.ERROR)
      end
      jump_lsp_location(resolved.location, tag or resolved.name)
    end)
  end)
end

--- Symbol kind filter map (LSP SymbolKind integers).
local KIND_ALLOW = {
  classes = { [5] = true, [10] = true, [11] = true, [23] = true }, -- Class, Enum, Interface, Struct
  methods = { [6] = true, [9] = true, [12] = true }, -- Method, Constructor, Function
  fields = { [7] = true, [8] = true, [14] = true, [22] = true }, -- Property, Field, Constant, EnumMember
}

local KIND_TAG = {
  [5] = "class", [6] = "method", [7] = "prop", [8] = "field", [9] = "ctor",
  [10] = "enum", [11] = "iface", [12] = "fn", [14] = "const", [22] = "enum", [23] = "struct",
}

--- Open a fast native `workspace/symbol` + `workspaceSymbol/resolve` picker.
---@param kind? 'classes'|'methods'|'fields'|'all'
---@param initial_query? string
function M.symbols(kind, initial_query)
  kind = kind or "all"
  local allow = KIND_ALLOW[kind]
  local title = "Dexrs " .. kind .. " (LSP)"
  local function show(query)
    local lsp_query = query or ""
    if lsp_query:find("%.", 1, false) and not lsp_query:find("/", 1, true) then
      lsp_query = lsp_query:gsub("%.", "/")
    end
    lsp.request(nil, "workspace/symbol", { query = lsp_query }, function(syms, err)
      if err then return util.notify(err, vim.log.levels.ERROR) end
      local active_id = lsp.active_project_id()
      local known = lsp.known_projects()
      local multi = #known > 1
      local proj_names = {}
      for _, p in ipairs(known) do
        local pid = p.projectId or p.id
        if pid then
          proj_names[pid] = (p.name and p.name ~= "") and p.name
            or (p.inputPath and vim.fs.basename(p.inputPath))
            or pid:sub(1, 8)
        end
      end
      local active_items = {}
      local other_items = {}
      for _, s in ipairs(syms or {}) do
        if not allow or allow[s.kind] then
          local ktag = KIND_TAG[s.kind] or "sym"
          local container = s.containerName and s.containerName ~= "" and ("  " .. s.containerName) or ""
          local loc = s.location
          local file = (loc and loc.uri) and vim.uri_to_fname(loc.uri) or nil
          if file and not last_src_root then
            local proj_root = context.cache_project_root(file)
            if proj_root then
              last_src_root = vim.fs.joinpath(proj_root, "src")
            end
          end
          local pos = nil
          if loc and loc.range and loc.range.start then
            local line = (loc.range.start.line or 0) + 1
            local col = loc.range.start.character or 0
            if line > 1 or col > 0 then
              pos = { line, col }
            end
          end
          local spid = symbol_project_id(s, known)
          local ptag = ""
          if multi and spid then
            ptag = "  [" .. (proj_names[spid] or spid:sub(1, 8)) .. "]"
          end
          local entry = {
            text = string.format("[%s] %s%s%s", ktag, s.name or "", container, ptag),
            file = file,
            pos = pos,
            descriptor = (s.data and s.data.descriptor) or nil,
            symbol = s,
            on_confirm = function(it)
              lsp.request(nil, "workspaceSymbol/resolve", it.symbol, function(resolved, rerr)
                if rerr or not resolved or not resolved.location then
                  if it.symbol.location and it.symbol.location.uri then
                    return jump_lsp_location(it.symbol.location, it.symbol.name)
                  end
                  return util.notify("Resolve failed: " .. (rerr or "no location"), vim.log.levels.ERROR)
                end
                jump_lsp_location(resolved.location, resolved.name)
              end)
            end,
          }
          if multi and active_id and spid == active_id then
            active_items[#active_items + 1] = entry
          else
            other_items[#other_items + 1] = entry
          end
        end
      end
      local items = active_items
      for _, it in ipairs(other_items) do
        items[#items + 1] = it
      end
      if #items == 0 then
        return util.notify("No matching " .. kind .. (query ~= "" and (" for `" .. query .. "`") or ""))
      end
      local picker = snacks()
      if picker then
        pick(picker, { title = title .. " (" .. #items .. ")", items = items })
      else
        vim.ui.select(items, { prompt = title, format_item = function(i) return i.text end }, function(it)
          if it and it.on_confirm then it.on_confirm(it) end
        end)
      end
    end)
  end

  if initial_query ~= nil then
    show(initial_query)
  else
    -- Empty query immediately returns ranked top classes/symbols in < 6ms.
    show("")
  end
end

--- Interactive package tree & live filter picker (`dexrs/listPackages`, `<C-x>` exclude, `<C-p>` presets, `<C-r>` reset).
---@param opts? { prefix?: string, depth?: integer, include_excluded?: boolean }
function M.packages(opts)
  opts = opts or {}
  lsp.request(nil, "dexrs/listPackages", {
    prefix = opts.prefix,
    depth = opts.depth,
    includeExcluded = opts.include_excluded ~= false,
    limit = 1000,
  }, function(res, err)
    if err then return util.notify(err, vim.log.levels.ERROR) end
    local stats = res.stats or {}
    local title = string.format(
      "Dexrs packages (%d/%d classes visible)  [<CR> classes | <C-x> exclude | <C-p> presets | <C-r> reset]",
      stats.allowedClasses or 0,
      stats.totalClasses or 0
    )
    local items = {}
    for _, p in ipairs(res.packages or {}) do
      local mark = p.excluded and "[x]" or (p.partiallyExcluded and "[-]" or "[ ]")
      local name = (p.name and p.name ~= "") and p.name or "<default>"
      items[#items + 1] = {
        text = string.format(
          "%s %-52s  %4d/%-4d cls  %5d meth%s",
          mark, name, p.visibleClassCount or 0, p.classCount or 0, p.methodCount or 0,
          (p.kotlinCount or 0) > 0 and ("  kt:" .. p.kotlinCount) or ""
        ),
        pkg = p,
        on_confirm = function(it)
          local pkg_q = (it.pkg.name or ""):gsub("%.", "/")
          M.symbols("classes", pkg_q)
        end,
      }
    end
    if #items == 0 then
      return util.notify("No packages found in project")
    end
    local picker = snacks()
    if picker then
      pick(picker, {
        title = title,
        items = items,
        actions = {
          dexrs_exclude = function(p, item)
            if not item or not item.pkg or not item.pkg.name or item.pkg.name == "" then return end
            lsp.request(nil, "dexrs/addExcludePackage", { package = item.pkg.name }, function(fres, ferr)
              if ferr then return util.notify(ferr, vim.log.levels.ERROR) end
              local st = fres.stats or {}
              util.notify(string.format("Excluded %s (%d/%d classes visible)", item.pkg.name, st.allowedClasses or 0, st.totalClasses or 0))
              p:close()
              M.packages(opts)
            end)
          end,
          dexrs_presets = function(p)
            p:close()
            M.presets(function() M.packages(opts) end)
          end,
          dexrs_reset = function(p)
            lsp.request(nil, "dexrs/setFilters", { reset = true }, function(_, ferr)
              if ferr then return util.notify(ferr, vim.log.levels.ERROR) end
              util.notify("Reset dexrs package filters")
              p:close()
              M.packages(opts)
            end)
          end,
        },
        win = {
          input = {
            keys = {
              ["<C-x>"] = { "dexrs_exclude", mode = { "n", "i" }, desc = "Exclude package" },
              ["<C-p>"] = { "dexrs_presets", mode = { "n", "i" }, desc = "Toggle filter presets" },
              ["<C-r>"] = { "dexrs_reset", mode = { "n", "i" }, desc = "Reset all filters" },
            },
          },
          list = {
            keys = {
              ["<C-x>"] = { "dexrs_exclude", desc = "Exclude package" },
              ["<C-p>"] = { "dexrs_presets", desc = "Toggle filter presets" },
              ["<C-r>"] = { "dexrs_reset", desc = "Reset all filters" },
            },
          },
        },
      })
    else
      vim.ui.select(items, { prompt = title, format_item = function(i) return i.text end }, function(it)
        if it and it.on_confirm then it.on_confirm(it) end
      end)
    end
  end)
end

--- Interactive package filter preset picker (`dexrs/getFilters` + `dexrs/togglePreset`).
---@param on_done? fun()
function M.presets(on_done)
  lsp.request(nil, "dexrs/getFilters", {}, function(res, err)
    if err then return util.notify(err, vim.log.levels.ERROR) end
    local items = {}
    for _, preset in ipairs(res.builtinPresets or {}) do
      local mark = preset.active and "[ON] " or "[OFF]"
      items[#items + 1] = {
        text = string.format("%s %-14s  %s", mark, preset.id, preset.description or ""),
        preset_id = preset.id,
        on_confirm = function(it)
          lsp.request(nil, "dexrs/togglePreset", { presetId = it.preset_id }, function(tres, terr)
            if terr then return util.notify(terr, vim.log.levels.ERROR) end
            local st = tres.stats or {}
            util.notify(string.format(
              "Preset `%s` -> %s (%d/%d classes visible)",
              it.preset_id, tres.active and "ON" or "OFF", st.allowedClasses or 0, st.totalClasses or 0
            ))
            if on_done then on_done() else M.presets() end
          end)
        end,
      }
    end
    items[#items + 1] = {
      text = "[RST] reset          Clear all active presets, include, and exclude rules",
      on_confirm = function()
        lsp.request(nil, "dexrs/setFilters", { reset = true }, function(_, rerr)
          if rerr then return util.notify(rerr, vim.log.levels.ERROR) end
          util.notify("Reset all package filters")
          if on_done then on_done() end
        end)
      end,
    }
    local stats = res.stats or {}
    local title = string.format(
      "Dexrs filter presets (%s, %d/%d classes visible)",
      res.appPackage or "no manifest pkg",
      stats.allowedClasses or 0,
      stats.totalClasses or 0
    )
    local picker = snacks()
    if picker then
      pick(picker, { title = title, items = items })
    else
      vim.ui.select(items, { prompt = title, format_item = function(i) return i.text end }, function(it)
        if it and it.on_confirm then it.on_confirm(it) end
      end)
    end
  end)
end

--- Search DEX + decrypted strings (`dexrs/searchStrings`; prefix query with `re:` for regex or `glob:` for glob).
---@param raw_query? string
---@param opts? { match_mode?: string, include_decrypted?: boolean, ignore_filters?: boolean }
function M.strings(raw_query, opts)
  opts = opts or {}
  local function run(q)
    if not q or q == "" then return end
    local mode = opts.match_mode or "contains"
    local query = q
    if vim.startswith(q, "re:") then
      mode, query = "regex", q:sub(4)
    elseif vim.startswith(q, "glob:") then
      mode, query = "glob", q:sub(6)
    elseif vim.startswith(q, "exact:") then
      mode, query = "exact", q:sub(7)
    end
    lsp.request(nil, "dexrs/searchStrings", {
      query = query,
      matchMode = mode,
      includeDecrypted = opts.include_decrypted or false,
      ignoreFilters = opts.ignore_filters or false,
      limit = 200,
    }, function(res, err)
      if err then return util.notify(err, vim.log.levels.ERROR) end
      local items = {}
      local dex_items = (res.dexStrings and res.dexStrings.items) or res.items or {}
      for _, m in ipairs(dex_items) do
        local preview = (m.value or ""):gsub("[\r\n\t]+", " "):sub(1, 100)
        local sites = m.sites or {}
        if #sites == 0 then
          items[#items + 1] = {
            text = string.format('[pool] "%s"', preview),
          }
        else
          for _, site in ipairs(sites) do
            local at = (site.at and site.at ~= vim.NIL and site.at) or (site.offset and site.offset ~= vim.NIL and site.offset) or "0x0"
            items[#items + 1] = {
              text = string.format('%s @%s  "%s"', site.methodDescriptor or "", at, preview),
              descriptor = site.methodDescriptor,
              on_confirm = function(it) M.jump_to_descriptor(it.descriptor) end,
            }
          end
        end
      end
      for _, dm in ipairs(res.decryptedStrings or {}) do
        local preview = (dm.value or ""):gsub("[\r\n\t]+", " "):sub(1, 100)
        local at = (dm.at and dm.at ~= vim.NIL and dm.at) or (dm.offset and dm.offset ~= vim.NIL and dm.offset) or "0x0"
        items[#items + 1] = {
          text = string.format('[decrypted] %s @%s  "%s"', dm.methodDescriptor or "", at, preview),
          descriptor = dm.methodDescriptor,
          on_confirm = function(it) M.jump_to_descriptor(it.descriptor) end,
        }
      end
      if #items == 0 then
        return util.notify(("No strings matched `%s` (%s)"):format(query, mode))
      end
      local title = string.format("Dexrs strings [%s]: %s (%d hits)", mode, query, #items)
      local picker = snacks()
      if picker then
        pick(picker, { title = title, items = items })
      else
        vim.ui.select(items, { prompt = title, format_item = function(i) return i.text end }, function(it)
          if it and it.on_confirm then it.on_confirm(it) end
        end)
      end
    end)
  end

  if raw_query and raw_query ~= "" then
    run(raw_query)
  else
    vim.ui.input({ prompt = "Search strings (substring, or prefix re: / glob: / exact:): " }, run)
  end
end

--- Search numeric & byte-array constants (`dexrs/searchConstants`).
--- Accepts: `0xCAFEBABE`, `-42`, `100..200`, `f32:3.14`, `f64:2.718`, or `hex:637c777b`.
---@param raw_query? string
function M.constants(raw_query)
  local function run(q)
    if not q or vim.trim(q) == "" then return end
    q = vim.trim(q)
    local params = { limit = 200 }
    if vim.startswith(q, "hex:") then
      params.hex = vim.trim(q:sub(5))
    elseif vim.startswith(q, "f32:") then
      params.float32 = tonumber(vim.trim(q:sub(5)))
      params.epsilon = 1e-5
    elseif vim.startswith(q, "f64:") then
      params.float64 = tonumber(vim.trim(q:sub(5)))
      params.epsilon = 1e-9
    elseif q:find("%.%.") then
      local lo, hi = q:match("^(.+)%.%.(.+)$")
      params.min = vim.trim(lo or "")
      params.max = vim.trim(hi or "")
    else
      params.value = q
    end
    lsp.request(nil, "dexrs/searchConstants", params, function(res, err)
      if err then return util.notify(err, vim.log.levels.ERROR) end
      local items = {}
      for _, it in ipairs(res.items or {}) do
        local has_off = it.offset and it.offset ~= vim.NIL
        local has_boff = it.byteOffset and it.byteOffset ~= vim.NIL
        local loc = has_off and (" @" .. tostring(it.offset)) or (has_boff and (" +" .. tostring(it.byteOffset)) or "")
        items[#items + 1] = {
          text = string.format("[%s] %s%s  = %s", it.kind or "const", it.memberDescriptor or it.classDescriptor or "", loc, (it.valueDisplay and it.valueDisplay ~= vim.NIL and it.valueDisplay) or ""),
          descriptor = it.memberDescriptor or it.classDescriptor,
          on_confirm = function(x) M.jump_to_descriptor(x.descriptor) end,
        }
      end
      if #items == 0 then
        return util.notify("No constant matches for `" .. q .. "`")
      end
      local title = string.format("Dexrs constants: %s (%d%s)", q, res.total or #items, res.truncated and "+" or "")
      local picker = snacks()
      if picker then
        pick(picker, { title = title, items = items })
      else
        vim.ui.select(items, { prompt = title, format_item = function(i) return i.text end }, function(it)
          if it and it.on_confirm then it.on_confirm(it) end
        end)
      end
    end)
  end

  if raw_query and raw_query ~= "" then
    run(raw_query)
  else
    vim.ui.input({ prompt = "Search constant (e.g. 0x67452301, 100..200, f32:3.14, hex:637c777b): " }, run)
  end
end

--- Find call sites invoking defined or external framework methods (`dexrs/findCalls`).
---@param class_pat? string
---@param method_pat? string
function M.calls(class_pat, method_pat)
  local function run(cls, meth)
    if (not cls or cls == "") and (not meth or meth == "") then return end
    lsp.request(nil, "dexrs/findCalls", {
      classPattern = (cls and cls ~= "") and cls or nil,
      methodPattern = (meth and meth ~= "") and meth or nil,
      limit = 200,
    }, function(res, err)
      if err then return util.notify(err, vim.log.levels.ERROR) end
      local items = {}
      for _, s in ipairs(res.items or {}) do
        items[#items + 1] = {
          text = string.format("%s @%s  ->  %s [%s]", s.callerDescriptor or "", s.offset or "", s.calleeDescriptor or "", s.invokeKind or ""),
          descriptor = s.callerDescriptor,
          on_confirm = function(it) M.jump_to_descriptor(it.descriptor) end,
        }
      end
      if #items == 0 then
        return util.notify("No call sites matched")
      end
      local title = string.format("Dexrs calls (%d sites across %d targets)", res.total or #items, res.matchedTargets or 0)
      local picker = snacks()
      if picker then
        pick(picker, { title = title, items = items })
      else
        vim.ui.select(items, { prompt = title, format_item = function(i) return i.text end }, function(it)
          if it and it.on_confirm then it.on_confirm(it) end
        end)
      end
    end)
  end

  if (class_pat and class_pat ~= "") or (method_pat and method_pat ~= "") then
    run(class_pat, method_pat)
  else
    vim.ui.input({ prompt = "Callee class pattern (e.g. javax.crypto.Cipher, optional): " }, function(cls)
      if cls == nil then return end
      vim.ui.input({ prompt = "Callee method pattern (e.g. doFinal, optional): " }, function(meth)
        if meth == nil then return end
        run(vim.trim(cls), vim.trim(meth))
      end)
    end)
  end
end

--- Find shortest directed call paths (`dexrs/findCallPath`).
---@param from? string
---@param to? string
function M.call_path(from, to)
  local function run(src, dst)
    if not src or src == "" or not dst or dst == "" then return end
    lsp.request(nil, "dexrs/findCallPath", {
      from = src,
      to = dst,
      maxDepth = 10,
      maxPaths = 5,
      includeOverrides = true,
    }, function(res, err)
      if err then return util.notify(err, vim.log.levels.ERROR) end
      local paths = res.paths or {}
      if #paths == 0 then
        return util.notify(string.format("No call path found from `%s` to `%s` (visited %d nodes)", src, dst, res.visitedNodes or 0), vim.log.levels.WARN)
      end
      local items = {}
      for pidx, p in ipairs(paths) do
        local steps = p.steps or {}
        if #steps == 0 then
          items[#items + 1] = {
            text = string.format("[path %d, 0 hops] %s == %s", pidx, src, dst),
            descriptor = src,
            on_confirm = function(it) M.jump_to_descriptor(it.descriptor) end,
          }
        else
          for sidx, st in ipairs(steps) do
            items[#items + 1] = {
              text = string.format("[path %d, hop %d/%d] %s @%s -> %s", pidx, sidx, #steps, st.callerDescriptor or "", st.offset or "", st.calleeDescriptor or ""),
              descriptor = st.callerDescriptor,
              on_confirm = function(it) M.jump_to_descriptor(it.descriptor) end,
            }
          end
        end
      end
      local title = string.format("Dexrs call path (%d paths, %d visited): %s -> %s", #paths, res.visitedNodes or 0, src, dst)
      local picker = snacks()
      if picker then
        pick(picker, { title = title, items = items })
      else
        vim.ui.select(items, { prompt = title, format_item = function(i) return i.text end }, function(it)
          if it and it.on_confirm then it.on_confirm(it) end
        end)
      end
    end)
  end

  if from and from ~= "" and to and to ~= "" then
    run(from, to)
  else
    vim.ui.input({ prompt = "Call path FROM (class or method descriptor): ", default = from or "" }, function(src)
      if not src or vim.trim(src) == "" then return end
      vim.ui.input({ prompt = "Call path TO (e.g. javax.crypto.Cipher->doFinal or class): ", default = to or "" }, function(dst)
        if not dst or vim.trim(dst) == "" then return end
        run(vim.trim(src), vim.trim(dst))
      end)
    end)
  end
end

--- Browse fallback/hollowed methods via native `dexrs/fallbacks`.
---@param scope? string
function M.fallbacks_lsp(scope)
  lsp.request(nil, "dexrs/fallbacks", {
    scope = scope or "cached",
    limit = 200,
  }, function(res, err)
    if err then return util.notify(err, vim.log.levels.ERROR) end
    local list = res.items or {}
    if #list == 0 then
      return util.notify(string.format("No fallback methods in scope `%s` (scanned %d/%d units)", scope or "cached", res.scannedUnits or 0, res.totalUnits or 0))
    end
    local items = {}
    for _, fb in ipairs(list) do
      local reason = (fb.reasons and fb.reasons[1]) or fb.verifierRejected or (fb.hollowed and "hollowed" or "")
      items[#items + 1] = {
        text = string.format("[T%s%s] %s  (%s)", tostring(fb.tier or "?"), fb.hollowed and " hollowed" or "", fb.descriptor or "", reason),
        descriptor = fb.descriptor,
        on_confirm = function(it) M.jump_to_descriptor(it.descriptor) end,
      }
    end
    local title = string.format("Dexrs fallbacks (%d of %d)", #items, res.total or #items)
    local picker = snacks()
    if picker then
      pick(picker, { title = title, items = items })
    else
      vim.ui.select(items, { prompt = title, format_item = function(i) return i.text end }, function(it)
        if it and it.on_confirm then it.on_confirm(it) end
      end)
    end
  end)
end

--- Search `resources.arsc` entries via `dexrs/searchResources`.
---@param query? string
---@param type_filter? string
function M.resources(query, type_filter)
  local function run(q)
    if q == nil then return end
    q = vim.trim(q)
    lsp.request(nil, "dexrs/searchResources", {
      query = q,
      typeFilter = (type_filter and type_filter ~= "") and type_filter or nil,
      limit = 200,
    }, function(res, err)
      if err then return util.notify(err, vim.log.levels.ERROR) end
      local list = res.items or {}
      if #list == 0 then return util.notify("No matching resources.arsc entries for: " .. q) end
      local items = {}
      for _, r in ipairs(list) do
        local hex = r.id or r.hex or ""
        local val = (r.value and r.value ~= "") and (" = " .. tostring(r.value)) or ""
        local ref = r.qualified or ("@" .. tostring(r.type or "?") .. "/" .. tostring(r.name or "?"))
        items[#items + 1] = {
          text = string.format("%s  %s%s", tostring(hex), ref, val),
          hex = hex,
          ref = ref,
          value = r.value,
          on_confirm = function(it)
            local summary = it.hex .. " -> " .. it.ref .. (it.value and (" = " .. tostring(it.value)) or "")
            vim.fn.setreg("+", it.hex)
            util.notify("Copied " .. summary)
          end,
        }
      end
      local title = string.format("Dexrs resources: %s (%d of %d)", q ~= "" and q or "*", #items, res.total or #items)
      local picker = snacks()
      if picker then
        pick(picker, { title = title, items = items })
      else
        vim.ui.select(items, { prompt = title, format_item = function(i) return i.text end }, function(it)
          if it and it.on_confirm then it.on_confirm(it) end
        end)
      end
    end)
  end

  if query ~= nil and query ~= "" then
    run(query)
  else
    vim.ui.input({ prompt = "Search resources.arsc (name, @type/name, or value; empty = all): " }, run)
  end
end

--- Interactive multi-project picker (`dexrs/listProjects`).
--- Supports switching the active default project (`<CR>`), closing (`<C-x>` / `d`),
--- reloading (`<C-r>`), and opening an additional project (`<C-o>`).
---@param opts? { action?: 'switch'|'close' }
function M.projects(opts)
  opts = opts or {}
  local is_close_mode = opts.action == "close"
  lsp.list_projects(function(projects, err)
    if err then return util.notify(err, vim.log.levels.ERROR) end
    if not projects or #projects == 0 then
      return util.notify("No open dexrs projects (run :Dexrs open <apk>)")
    end

    local active_id = lsp.active_project_id()
    local items = {}
    for _, p in ipairs(projects) do
      local pid = p.projectId or p.id or ""
      local short_id = #pid > 8 and pid:sub(1, 8) or pid
      local is_active = pid ~= "" and pid == active_id
      local mark = is_active and "●" or "○"
      local name = (type(p.name) == "string" and p.name ~= "") and p.name
        or (type(p.inputPath) == "string" and p.inputPath ~= "" and vim.fs.basename(p.inputPath))
        or pid
      local target = p.target or "?"
      local classes = p.classCount or 0
      local methods = p.methodCount or 0
      local preview_lines = {
        string.format("Name:         %s%s", name, is_active and "  (active)" or ""),
        string.format("Project ID:   %s", pid),
        string.format("Target:       %s", tostring(target)),
        string.format("Input:        %s", tostring(p.inputPath or "")),
        string.format("Src Root:     %s", tostring(p.srcRoot or "")),
        string.format("Classes:      %d", classes),
        string.format("Methods:      %d", methods),
        string.format("Kotlin:       %d", p.kotlinClassCount or 0),
        string.format("Cached Units: %d", p.cachedUnits or 0),
        string.format("Edits Rev:    %d", p.editsRevision or 0),
        string.format("Readiness:    %s", tostring(p.readiness or "ready")),
      }
      items[#items + 1] = {
        text = string.format("%s %-32s [%s]  %5d cls  %6d meth  (%s)", mark, name, target, classes, methods, short_id),
        pid = pid,
        name = name,
        project = p,
        preview = {
          text = table.concat(preview_lines, "\n"),
          loc = false,
        },
        on_confirm = function(it)
          if is_close_mode then
            lsp.close_project(it.pid, function(_, cerr)
              if cerr then return util.notify(cerr, vim.log.levels.ERROR) end
              local next_proj = lsp.active_project()
              local suffix = next_proj and (" — active: " .. (next_proj.name or next_proj.id)) or ""
              util.notify(string.format("Closed dexrs project: %s (%s)%s", it.name, it.pid, suffix))
            end)
          else
            lsp.set_active_project(it.pid, it.project)
            util.notify(string.format("Active dexrs project -> %s (%s)", it.name, it.pid))
          end
        end,
      }
    end

    local title = is_close_mode
        and string.format("Close dexrs project (%d open)  [<CR> close | <C-r> reload | <C-o> open new]", #items)
      or string.format(
        "Dexrs projects (%d open)  [<CR> active | <C-x>/d close | <C-r> reload | <C-o> open new]",
        #items
      )

    local picker = snacks()
    if picker then
      pick(picker, {
        title = title,
        items = items,
        preview = "preview",
        actions = {
          dexrs_close_project = function(p, item)
            if not item or not item.pid or item.pid == "" then return end
            lsp.close_project(item.pid, function(_, cerr)
              if cerr then return util.notify(cerr, vim.log.levels.ERROR) end
              local remaining = lsp.known_projects()
              local next_proj = lsp.active_project()
              local suffix = next_proj and (" — active: " .. (next_proj.name or next_proj.id)) or ""
              util.notify(string.format("Closed dexrs project: %s (%s)%s", item.name, item.pid, suffix))
              p:close()
              if #remaining > 0 then
                M.projects(opts)
              end
            end)
          end,
          dexrs_reload_project = function(p, item)
            if not item or not item.pid or item.pid == "" then return end
            lsp.reload_project(nil, function(_, rerr)
              if rerr then return util.notify(rerr, vim.log.levels.ERROR) end
              util.notify(string.format("Reloaded dexrs project: %s (%s)", item.name, item.pid))
              p:close()
              M.projects(opts)
            end, item.pid)
          end,
          dexrs_open_project = function(p)
            p:close()
            require("dexrs.open").open_path()
          end,
        },
        win = {
          input = {
            keys = {
              ["<C-x>"] = { "dexrs_close_project", mode = { "n", "i" }, desc = "Close project" },
              ["d"] = { "dexrs_close_project", mode = { "n" }, desc = "Close project" },
              ["<C-r>"] = { "dexrs_reload_project", mode = { "n", "i" }, desc = "Reload project" },
              ["<C-o>"] = { "dexrs_open_project", mode = { "n", "i" }, desc = "Open new project" },
            },
          },
          list = {
            keys = {
              ["<C-x>"] = { "dexrs_close_project", desc = "Close project" },
              ["d"] = { "dexrs_close_project", desc = "Close project" },
              ["<C-r>"] = { "dexrs_reload_project", desc = "Reload project" },
              ["<C-o>"] = { "dexrs_open_project", desc = "Open new project" },
            },
          },
        },
      })
    else
      local prompt = is_close_mode and "Close dexrs project:" or "Select active dexrs project:"
      vim.ui.select(items, { prompt = prompt, format_item = function(i) return i.text end }, function(it)
        if it and it.on_confirm then it.on_confirm(it) end
      end)
    end
  end)
end

--- Open the project picker in close mode (used by `:Dexrs close` when multiple projects are open).
function M.close_project_picker()
  return M.projects({ action = "close" })
end

function M.members(_, kind, filter)
  return M.symbols(kind, filter ~= "" and filter or nil)
end

return M
