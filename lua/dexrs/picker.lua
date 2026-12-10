-- Native Snacks.nvim (and vim.ui.select fallback) pickers for dexrs v0.2.0 LSP + legacy exports.
local client = require("dexrs.client")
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

local function pick(picker, opts, tag)
  opts.format = opts.format or "text"
  opts.layout = opts.layout or { preset = "ivy" }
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
    local chosen = syms[1]
    for _, s in ipairs(syms) do
      if s.location and s.location.uri then
        chosen = s
        break
      end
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
    lsp.request(nil, "workspace/symbol", { query = query or "" }, function(syms, err)
      if err then return util.notify(err, vim.log.levels.ERROR) end
      local items = {}
      for _, s in ipairs(syms or {}) do
        if not allow or allow[s.kind] then
          local ktag = KIND_TAG[s.kind] or "sym"
          local container = s.containerName and s.containerName ~= "" and ("  " .. s.containerName) or ""
          items[#items + 1] = {
            text = string.format("[%s] %s%s", ktag, s.name or "", container),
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
        end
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
          M.symbols("classes", it.pkg.name or "")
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
      for _, m in ipairs(res.items or {}) do
        local preview = (m.value or ""):gsub("[\r\n\t]+", " "):sub(1, 100)
        local sites = m.sites or {}
        if #sites == 0 then
          items[#items + 1] = {
            text = string.format('[pool] "%s"', preview),
          }
        else
          for _, site in ipairs(sites) do
            items[#items + 1] = {
              text = string.format('%s @%s  "%s"', site.methodDescriptor or "", site.offset or "0x0", preview),
              descriptor = site.methodDescriptor,
              on_confirm = function(it) M.jump_to_descriptor(it.descriptor) end,
            }
          end
        end
      end
      for _, dm in ipairs(res.decryptedStrings or {}) do
        local preview = (dm.value or ""):gsub("[\r\n\t]+", " "):sub(1, 100)
        items[#items + 1] = {
          text = string.format('[decrypted] %s @%s  "%s"', dm.methodDescriptor or "", dm.offset or "0x0", preview),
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
        local loc = it.offset and (" @" .. it.offset) or (it.byteOffset and (" +" .. it.byteOffset) or "")
        items[#items + 1] = {
          text = string.format("[%s] %s%s  = %s", it.kind or "const", it.memberDescriptor or it.classDescriptor or "", loc, it.valueDisplay or ""),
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

-- ---------------------------------------------------------------------------
-- Legacy `dexrs-nav` list / location pickers (kept for old unpaired exports)
-- ---------------------------------------------------------------------------

local function list_item(root, line)
  local kind, label, path, row, col, id, desc = line:match("^([^\t]+)\t([^\t]*)\t([^\t]+)\t(%d+)\t(%d+)\t(%d+)\t(.*)$")
  if not kind then return end
  local loc = { file = vim.fs.joinpath(root, path), lnum = tonumber(row), col = tonumber(col), exact = true }
  return {
    text = label .. (desc ~= "" and "  " .. desc or ""), file = loc.file, pos = { loc.lnum, loc.col },
    dexrs_loc = loc, kind = kind, id = tonumber(id), descriptor = desc,
  }
end

function M.members(root, kind, filter)
  if lsp.get_client(root, 0) then
    return M.symbols(kind, filter ~= "" and filter or nil)
  end
  local win = vim.api.nvim_get_current_win()
  client.ensure(root, function(s, err)
    if not s then return util.notify(err, vim.log.levels.ERROR) end
    if vim.api.nvim_get_current_win() ~= win then return end
    local args = { "list", "-export", root, "-kind", kind }
    if filter and filter ~= "" then vim.list_extend(args, { "-filter", filter }) end
    local title = "Dexrs " .. kind
    local picker = snacks()
    if picker then
      pick(picker, {
        title = title,
        finder = function(_, ctx)
          return require("snacks.picker.source.proc").proc({
            cmd = s.bin, args = args,
            transform = function(item) return list_item(root, item.text) or false end,
          }, ctx)
        end,
      })
      return
    end
    local limit = config.options.select_limit
    vim.list_extend(args, { "-limit", tostring(limit + 1) })
    local items = {}
    util.system(vim.list_extend({ s.bin }, args), {
      stdout = util.lines(function(line)
        local item = list_item(root, line)
        if item then items[#items + 1] = item end
      end),
    }, function(result)
      if vim.api.nvim_get_current_win() ~= win then return end
      if result.code ~= 0 then return util.notify(util.error(result, "could not list " .. kind), vim.log.levels.ERROR) end
      if #items > limit then
        vim.ui.input({ prompt = "Filter " .. kind .. ": ", default = filter }, function(query)
          if query and query ~= "" then
            if query == filter then
              util.notify("Too many matches; use a narrower filter", vim.log.levels.WARN)
            else
              M.members(root, kind, query)
            end
          end
        end)
      elseif #items == 0 then
        util.notify("No matching " .. kind)
      else
        vim.ui.select(items, { prompt = title, format_item = function(item) return item.text end }, function(item)
          if item then context.jump(item.dexrs_loc) end
        end)
      end
    end)
  end)
end

local function location_text(loc)
  local flag = loc.exact and "" or "[approx] "
  local kind = loc.kind and "[" .. loc.kind .. "] " or ""
  return flag .. kind .. (loc.text or "") .. (loc.note and "  (" .. loc.note .. ")" or "")
end

function M.locations(locs, title, ui, tag)
  local items = {}
  for _, loc in ipairs(locs) do
    if loc.lnum > 0 then
      items[#items + 1] = {
        dexrs_loc = loc, file = loc.file, pos = { loc.lnum, loc.col },
        end_pos = loc.end_lnum and { loc.end_lnum, loc.end_col } or nil,
        text = vim.fs.basename(loc.file) .. ":" .. loc.lnum .. "  " .. location_text(loc),
      }
    end
  end
  if #items == 0 then return util.notify("No locations: " .. title) end
  local picker = (not ui or ui == "picker") and snacks()
  if picker then
    return pick(picker, { title = title, items = items, layout = { preset = "ivy" } }, tag)
  end
  if not ui then
    return vim.ui.select(items, { prompt = title, format_item = function(item) return item.text end }, function(item)
      if item then context.jump(item.dexrs_loc, nil, tag) end
    end)
  end
  local qf = {}
  for i, item in ipairs(items) do
    local l = item.dexrs_loc
    qf[i] = {
      filename = l.file, lnum = l.lnum, col = l.col + 1, text = location_text(l),
      end_lnum = l.end_lnum, end_col = l.end_col and l.end_col + 1,
      user_data = { exact = l.exact, kind = l.kind, note = l.note },
    }
  end
  vim.fn.setqflist({}, " ", { title = title, items = qf })
  if ui == "trouble" then
    local ok, trouble = pcall(require, "trouble")
    if ok then return trouble.open("quickfix") end
  end
  vim.cmd.copen()
end

return M
