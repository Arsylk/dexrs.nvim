-- Interactive sandbox method evaluator (`:Dexrs eval` / LSP `dexrs/eval`, v0.6.0+).
local lsp = require("dexrs.lsp")
local util = require("dexrs.util")
local M = {}

local function notify_error(err)
  util.notify(err, vim.log.levels.ERROR)
end

local function warn(msg)
  util.notify(msg, vim.log.levels.WARN)
end

--- Build a concise, buffer-name-safe short label from a full DEX method descriptor.
--- Example: `"Lcom/foo/Bar;->decrypt(I)Ljava/lang/String;"` -> `"Bar.decrypt"`
---@param method string
---@return string
local function short_method_name(method)
  local raw = tostring(method or "method")
  local cls, rest = raw:match("^(.-)%->(.+)$")
  local name
  if cls and rest then
    local simple_cls = cls:gsub("^L", ""):gsub(";$", ""):match("([^/%.]+)$") or cls
    local mname = rest:match("^([^%(]+)") or rest
    name = simple_cls .. "." .. mname
  else
    name = raw
  end
  return (name:gsub("[^%w_%.%-<>]", "_"))
end

--- Return true when a DEX method descriptor declares at least one parameter.
--- Example: `"La/B;->foo()V"` -> false; `"La/B;->foo(I)V"` -> true.
---@param descriptor string
---@return boolean
function M.method_has_params(descriptor)
  if type(descriptor) ~= "string" then return false end
  local params = descriptor:match("%->[^%(]+%(([^%)]*)%)")
  if not params then
    params = descriptor:match("%(([^%)]*)%)")
  end
  return params ~= nil and params ~= ""
end

--- Parse a single scalar token from comma-separated interactive input.
---@param token string
---@return any
local function parse_scalar_token(token)
  local s = vim.trim(token)
  if s == "null" then return vim.NIL end
  if s == "true" then return true end
  if s == "false" then return false end
  -- Quoted string ("..." or '...')
  local first, last = s:sub(1, 1), s:sub(-1)
  if #s >= 2 and first == '"' and last == '"' then
    local ok, decoded = pcall(vim.json.decode, s)
    if ok then return decoded end
    return s:sub(2, -2)
  end
  if #s >= 2 and first == "'" and last == "'" then
    return s:sub(2, -2)
  end
  -- Hex integer (0x... / -0x...)
  local neg, hex = s:match("^(%-?)0[xX](%x+)$")
  if hex then
    local n = tonumber(hex, 16)
    if n then return neg == "-" and -n or n end
  end
  -- Decimal integer or float
  if s:match("^%-?%d+$") or s:match("^%-?%d+%.%d+$") or s:match("^%-?%d+[eE][%+%-]?%d+$") then
    local n = tonumber(s)
    if n ~= nil then return n end
  end
  return s
end

--- Split a comma-separated string while respecting quotes and backslash escapes.
---@param input string
---@return string[]
local function split_csv(input)
  local parts = {}
  local cur = {}
  local quote = nil
  local escape = false
  for i = 1, #input do
    local ch = input:sub(i, i)
    if escape then
      cur[#cur + 1] = ch
      escape = false
    elseif ch == "\\" and quote then
      cur[#cur + 1] = ch
      escape = true
    elseif quote then
      cur[#cur + 1] = ch
      if ch == quote then quote = nil end
    elseif ch == '"' or ch == "'" then
      quote = ch
      cur[#cur + 1] = ch
    elseif ch == "," then
      parts[#parts + 1] = table.concat(cur)
      cur = {}
    else
      cur[#cur + 1] = ch
    end
  end
  parts[#parts + 1] = table.concat(cur)
  return parts
end

--- Parse interactive argument input (empty -> `{}`, JSON array `[...]`, or comma-separated scalars).
---@param input string
---@return table? args, string? err
function M.parse_input_args(input)
  local trimmed = vim.trim(input or "")
  if trimmed == "" then return {}, nil end
  if vim.startswith(trimmed, "[") then
    local ok, decoded = pcall(vim.json.decode, trimmed)
    if not ok then
      return nil, "Invalid JSON args array: " .. tostring(decoded)
    end
    if type(decoded) ~= "table" or not vim.islist(decoded) then
      return nil, "JSON args must be an array (e.g. [1, \"hello\"])"
    end
    return decoded, nil
  end
  local tokens = split_csv(trimmed)
  local out = {}
  for _, tok in ipairs(tokens) do
    out[#out + 1] = parse_scalar_token(tok)
  end
  return out, nil
end

--- Parse `:Dexrs eval` CLI-like arguments & flags.
--- Supported flags:
---   `--trace`, `--program-only`, `--runidbg`, `--device=<preset>`, `--fuel=<N>`, `--no-jdk-helper`
--- Positional args:
---   `[<method_descriptor>] [<json_opts_or_args_array>]`
---@param raw_args? string[]
---@return { method?: string, opts: table, args_provided: boolean }? parsed, string? err
function M.parse_args(raw_args)
  raw_args = raw_args or {}
  local opts = {}
  local positionals = {}
  local i = 1
  while i <= #raw_args do
    local tok = raw_args[i]
    if tok == "--trace" then
      opts.traceCalls = true
    elseif tok == "--program-only" or tok == "--trace-program-only" then
      opts.traceProgramOnly = true
      opts.traceCalls = true
    elseif tok == "--runidbg" then
      opts.useRunidbg = true
    elseif tok == "--no-jdk-helper" then
      opts.useJdkHelper = false
    elseif vim.startswith(tok, "--device=") then
      local val = tok:sub(#"--device=" + 1)
      if val == "" then return nil, "--device requires a preset name (pixel8pro|pixel5|s24ultra|xiaomi14)" end
      opts.device = val
    elseif tok == "--device" then
      i = i + 1
      local val = raw_args[i]
      if not val or val == "" then
        return nil, "--device requires a preset name (pixel8pro|pixel5|s24ultra|xiaomi14)"
      end
      opts.device = val
    elseif vim.startswith(tok, "--fuel=") then
      local val = tonumber(tok:sub(#"--fuel=" + 1))
      if not val or val < 1 or math.floor(val) ~= val then
        return nil, "--fuel requires a positive integer"
      end
      opts.maxFuel = val
    elseif tok == "--fuel" then
      i = i + 1
      local val = tonumber(raw_args[i] or "")
      if not val or val < 1 or math.floor(val) ~= val then
        return nil, "--fuel requires a positive integer"
      end
      opts.maxFuel = val
    elseif vim.startswith(tok, "--") then
      return nil, "Unknown :Dexrs eval flag: " .. tok
    else
      positionals[#positionals + 1] = tok
    end
    i = i + 1
  end

  local method = nil
  local json_raw = nil
  if #positionals > 0 then
    local first = positionals[1]
    if vim.startswith(first, "{") or vim.startswith(first, "[") then
      json_raw = table.concat(positionals, " ")
    else
      method = first
      if #positionals > 1 then
        json_raw = table.concat(positionals, " ", 2)
      end
    end
  end

  local args_provided = false
  if json_raw and vim.trim(json_raw) ~= "" then
    local trimmed = vim.trim(json_raw)
    local ok, decoded = pcall(vim.json.decode, trimmed)
    if not ok then
      return nil, "Invalid JSON in :Dexrs eval: " .. tostring(decoded)
    end
    if vim.startswith(trimmed, "[") then
      if type(decoded) ~= "table" or not vim.islist(decoded) then
        return nil, "JSON arguments must be an array"
      end
      opts.args = decoded
      args_provided = true
    elseif type(decoded) == "table" then
      -- Merge JSON options without clobbering explicit CLI flags unless omitted.
      for k, v in pairs(decoded) do
        if k == "args" then
          opts.args = v
          args_provided = true
        elseif k == "method" and not method then
          method = v
        elseif opts[k] == nil then
          opts[k] = v
        end
      end
    else
      return nil, "JSON options must be a JSON object or argument array"
    end
  end

  return {
    method = method,
    opts = opts,
    args_provided = args_provided,
  }, nil
end

--- Pretty-format a single `dexrs/eval` wire value JSON object or scalar.
---@param v any
---@param depth? integer
---@return string
function M.format_value(v, depth)
  depth = depth or 0
  if v == nil or v == vim.NIL then return "null" end
  if type(v) == "boolean" then return tostring(v) end
  if type(v) == "number" then return tostring(v) end
  if type(v) == "string" then return string.format("%q", v) end
  if type(v) ~= "table" then return tostring(v) end
  if depth > 8 then return "<nested>" end

  local ty = v.type
  if ty == "String" then
    local s = string.format("%q", tostring(v.value or ""))
    if v.truncated then
      s = s .. string.format(" (truncated, length=%s)", tostring(v.length or "?"))
    end
    return s
  elseif ty == "byte[]" then
    local len = v.length or 0
    local hex = tostring(v.hex or "")
    local shown = #hex > 128 and (hex:sub(1, 128) .. "...") or hex
    local suffix = v.truncated and ", truncated" or ""
    return string.format("byte[%s] hex=%s%s", tostring(len), shown, suffix)
  elseif ty == "char[]" then
    local len = v.length or 0
    local s = v.value ~= nil and string.format("%q", tostring(v.value)) or "[]"
    local suffix = v.truncated and " (truncated)" or ""
    return string.format("char[%s] %s%s", tostring(len), s, suffix)
  elseif ty == "char" then
    local cu = v.codeUnit
    if cu ~= nil then
      return string.format("'%s' (0x%04x)", tostring(v.value or ""), tonumber(cu) or 0)
    end
    return string.format("'%s'", tostring(v.value or ""))
  elseif ty == "null" then
    if v.class and v.class ~= "" then
      return string.format("null (%s)", tostring(v.class))
    end
    return "null"
  elseif ty == "Class" then
    return string.format("Class<%s>", tostring(v.value or ""))
  elseif ty == "unknown" then
    return string.format("<unknown: %s>", tostring(v.class or "?"))
  elseif ty == "object" then
    return string.format("object<%s> (%s steps)", tostring(v.class or "?"), tostring(v.steps or 0))
  elseif ty and type(v.values) == "table" then
    local len = v.length or #v.values
    local elems = {}
    local cap = math.min(#v.values, 32)
    for idx = 1, cap do
      elems[idx] = M.format_value(v.values[idx], depth + 1)
    end
    if #v.values > cap or v.truncated then
      elems[#elems + 1] = "..."
    end
    return string.format("%s[%s] [%s]", tostring(ty), tostring(len), table.concat(elems, ", "))
  elseif ty and v.value ~= nil then
    return string.format("%s (%s)", tostring(v.value), tostring(ty))
  end

  return vim.json.encode(v)
end

--- Pure helper: format a `dexrs/eval` result into clean, readable scratch-buffer lines.
--- Supports both the native LSP JSON shape (`fuelUsed`, `threw = { class, message }`, `stackTrace`,
--- `mutatedStatics`, `captured_artifacts`, `missing_env`, `trace`) and snake_case field aliases.
---@param method string
---@param res table
---@return string[]
function M.format_result(method, res)
  res = res or {}
  local status = tostring(res.status or "unknown")
  local fuel = res.fuelUsed
  if fuel == nil then fuel = res.fuel_used end

  local lines = {
    "# dexrs eval",
    "",
    "Method:   " .. tostring(method or ""),
    "Status:   " .. status,
  }
  if fuel ~= nil then
    lines[#lines + 1] = "Fuel:     " .. tostring(fuel)
  end

  if status == "void" then
    lines[#lines + 1] = "Value:    (void)"
  elseif res.value ~= nil and res.value ~= vim.NIL then
    lines[#lines + 1] = "Value:    " .. M.format_value(res.value)
  elseif status == "returned" then
    lines[#lines + 1] = "Value:    null"
  end

  local threw_obj = type(res.threw) == "table" and res.threw or nil
  local threw_class = (threw_obj and threw_obj.class) or res.threw_class
  local threw_msg = (threw_obj and threw_obj.message) or res.threw_message
  if threw_class == vim.NIL then threw_class = nil end
  if threw_msg == vim.NIL then threw_msg = nil end
  if threw_class or threw_msg then
    local detail = tostring(threw_class or "Throwable")
    if threw_msg and tostring(threw_msg) ~= "" then
      detail = detail .. ": " .. tostring(threw_msg)
    end
    lines[#lines + 1] = "Threw:    " .. detail
  end

  local refusal = res.refusal
  if refusal ~= nil and refusal ~= vim.NIL and tostring(refusal) ~= "" then
    lines[#lines + 1] = "Refusal:  " .. tostring(refusal)
  end

  local stack_trace = res.stackTrace or res.stack_trace
  if type(stack_trace) == "table" and #stack_trace > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Stack Trace"
    for _, frame in ipairs(stack_trace) do
      lines[#lines + 1] = "  at " .. tostring(frame)
    end
    if res.stackTraceTruncated or res.stack_trace_truncated then
      lines[#lines + 1] = "  ... (truncated)"
    end
  end

  local mutated = res.mutatedStatics or res.mutated_statics
  if type(mutated) == "table" and #mutated > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Mutated Statics (" .. #mutated .. ")"
    for _, change in ipairs(mutated) do
      lines[#lines + 1] = string.format("  %s = %s", tostring(change.field or "?"), M.format_value(change.value))
    end
    if res.mutatedStaticsTruncated or res.mutated_statics_truncated then
      lines[#lines + 1] = "  ... (truncated)"
    end
  end

  local artifacts = res.captured_artifacts or res.capturedArtifacts
  if type(artifacts) == "table" and #artifacts > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Captured Artifacts (" .. #artifacts .. ")  [press 'd' to dump]"
    for idx, art in ipairs(artifacts) do
      local kind = tostring(art.kind or "artifact")
      local path = tostring(art.path or "")
      local size = art.size or 0
      local head = tostring(art.head_hex or art.headHex or "")
      local tag = ""
      if type(art.base64) == "string" and art.base64 ~= "" then
        tag = " [inline]"
      elseif art.base64_truncated or art.base64Truncated then
        tag = " [b64 truncated]"
      end
      lines[#lines + 1] = string.format(
        "  [%d] %s %s (%s bytes, head=%s)%s",
        idx,
        kind,
        path,
        tostring(size),
        head,
        tag
      )
    end
    if res.captured_artifacts_truncated or res.capturedArtifactsTruncated then
      lines[#lines + 1] = "  ... (truncated)"
    end
  end

  local missing = res.missing_env or res.missingEnv
  if type(missing) == "table" and #missing > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Missing Environment (" .. #missing .. ")"
    for _, item in ipairs(missing) do
      local kind = tostring(item.kind or "missing")
      local cls = tostring(item.class or "")
      local name = tostring(item.name or "")
      local desc = tostring(item.descriptor or "")
      local sep = (desc ~= "" and not vim.startswith(desc, "(")) and ":" or ""
      local target = cls ~= "" and string.format("%s->%s%s%s", cls, name, sep, desc) or name
      local caller = (item.caller and item.caller ~= vim.NIL and item.caller ~= "")
        and (" (from " .. tostring(item.caller) .. ")")
        or ""
      local reason = tostring(item.reason or "")
      lines[#lines + 1] = string.format("  [%s] %s%s: %s", kind, target, caller, reason)
      local sug = item.suggested_mock or item.suggest
      if sug and sug ~= vim.NIL and tostring(sug) ~= "" then
        local sug_str = tostring(sug)
        lines[#lines + 1] = "    suggest: " .. sug_str
      end
    end
    if res.missingEnvTruncated or res.missing_env_truncated then
      lines[#lines + 1] = "  ... (truncated)"
    end
  end

  local trace = res.trace
  if type(trace) == "table" and #trace > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Trace (" .. #trace .. ")"
    for _, entry in ipairs(trace) do
      local depth = tonumber(entry.depth) or 0
      local indent = string.rep("  ", math.min(math.max(depth, 0), 16))
      lines[#lines + 1] = string.format(
        "  %s[%d] %s (%s) %s",
        indent,
        depth,
        tostring(entry.method or ""),
        tostring(entry.args or ""),
        tostring(entry.outcome or "")
      )
    end
  end

  return lines
end

--- Sanitize a captured artifact path into a flat filename safe to write into a chosen directory.
---@param art table
---@param idx integer
---@return string
local function artifact_filename(art, idx)
  local raw = tostring(art.path or "")
  local base = vim.fs.basename(raw):gsub("[^%w%.%-%_]", "_")
  base = base:gsub("^%.+", "")
  if base == "" then
    local ext = (art.kind == "dynamic_dex") and ".dex" or ".bin"
    base = string.format("artifact_%02d%s", idx, ext)
  elseif art.kind == "dynamic_dex" and not base:match("%.dex$") and not base:match("%.apk$") and not base:match("%.jar$") then
    base = base .. ".dex"
  end
  return base
end

--- Decode a single inline base64 artifact and write it to `dir/<filename>`.
---@param art table
---@param idx integer
---@param dir string
---@return string? out_path, string? err
function M.dump_artifact(art, idx, dir)
  if type(art) ~= "table" or type(art.base64) ~= "string" or art.base64 == "" then
    return nil, "Artifact has no inline base64 payload"
  end
  local ok_dec, raw = pcall(vim.base64.decode, art.base64)
  if not ok_dec or type(raw) ~= "string" then
    return nil, "Failed to decode artifact base64: " .. tostring(raw)
  end
  local abs_dir = util.absolute(vim.fn.expand(vim.trim(dir)))
  vim.fn.mkdir(abs_dir, "p")
  local out_path = vim.fs.joinpath(abs_dir, artifact_filename(art, idx))
  local fd, open_err = vim.uv.fs_open(out_path, "w", 384) -- 0600
  if not fd then
    return nil, "Failed to open " .. out_path .. ": " .. tostring(open_err)
  end
  local _, write_err = vim.uv.fs_write(fd, raw, 0)
  vim.uv.fs_close(fd)
  if write_err then
    return nil, "Failed to write " .. out_path .. ": " .. tostring(write_err)
  end
  return out_path, nil
end

--- Interactive prompt to dump one of the inline captured artifacts from an eval result.
---@param artifacts table[]
local function prompt_dump_artifacts(artifacts)
  local dumpable = {}
  for idx, art in ipairs(artifacts or {}) do
    if type(art.base64) == "string" and art.base64 ~= "" then
      dumpable[#dumpable + 1] = { idx = idx, art = art }
    end
  end
  if #dumpable == 0 then
    return warn("No inline base64 artifacts available to dump (payloads >256 KiB require `dexrs eval --dump-artifacts`)")
  end

  local function do_dump(chosen)
    if not chosen then return end
    vim.ui.input({
      prompt = "Dump artifact to directory: ",
      default = "/tmp/opencode",
      completion = "dir",
    }, function(dir)
      if not dir or vim.trim(dir) == "" then return end
      local out_path, err = M.dump_artifact(chosen.art, chosen.idx, dir)
      if err then return notify_error(err) end
      util.notify(string.format("Dumped %s -> %s (%s bytes)", chosen.art.kind or "artifact", out_path, tostring(chosen.art.size or "?")))
      if chosen.art.kind == "dynamic_dex" or (out_path and (out_path:match("%.dex$") or out_path:match("%.apk$"))) then
        vim.ui.select({ "Yes — :Dexrs open " .. vim.fs.basename(out_path), "No" }, {
          prompt = "Open dumped dynamic_dex in dexrs?",
        }, function(choice)
          if choice and vim.startswith(choice, "Yes") then
            require("dexrs.open").open_path(out_path)
          end
        end)
      end
    end)
  end

  if #dumpable == 1 then
    do_dump(dumpable[1])
  else
    vim.ui.select(dumpable, {
      prompt = "Select artifact to dump:",
      format_item = function(item)
        return string.format(
          "[%d] %s %s (%s bytes)",
          item.idx,
          tostring(item.art.kind or "artifact"),
          tostring(item.art.path or ""),
          tostring(item.art.size or 0)
        )
      end,
    }, do_dump)
  end
end

--- Render a `dexrs/eval` result in a scratch buffer (`dexrs://eval/<short_name>`).
---@param method string
---@param res table
---@return integer buf
function M.show_result(method, res)
  local title = "dexrs://eval/" .. short_method_name(method)
  local existing = vim.fn.bufnr(title)
  if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
    pcall(vim.api.nvim_buf_delete, existing, { force = true })
  end

  local buf = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_buf_set_name, buf, title)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"

  local lines = M.format_result(method, res)
  vim.bo[buf].modifiable = true
  vim.bo[buf].readonly = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true

  local artifacts = (res and (res.captured_artifacts or res.capturedArtifacts)) or {}
  vim.b[buf].dexrs_eval_artifacts = artifacts

  vim.keymap.set("n", "q", function()
    if #vim.api.nvim_tabpage_list_wins(0) > 1 then
      pcall(vim.api.nvim_win_close, 0, true)
    else
      pcall(vim.cmd, "bwipeout!")
    end
  end, { buffer = buf, silent = true, nowait = true, desc = "Close dexrs eval view" })

  vim.keymap.set("n", "d", function()
    prompt_dump_artifacts(vim.b[buf].dexrs_eval_artifacts or {})
  end, { buffer = buf, silent = true, nowait = true, desc = "Dump captured dexrs eval artifact" })

  vim.cmd("botright vsplit")
  vim.api.nvim_win_set_buf(0, buf)
  return buf
end

--- Best-effort extraction of enclosing method descriptor when cursor is in a Smali scratch buffer.
---@param ctx table
---@return string?
local function method_from_smali_buf(ctx)
  if not (ctx and ctx.smali and ctx.smali.descriptor and ctx.buf and vim.api.nvim_buf_is_valid(ctx.buf)) then
    return nil
  end
  local row = (ctx.pos and ctx.pos[1]) or 1
  local lines = vim.api.nvim_buf_get_lines(ctx.buf, 0, row, false)
  for idx = #lines, 1, -1 do
    local line = lines[idx]
    if line:match("^%s*%.end%s+method") and idx < row then
      return nil
    end
    if line:match("^%s*%.method%s+") then
      local sig = line:match("([^%s]+%([^%)]*%)[^%s]+)%s*$")
      if sig then
        return ctx.smali.descriptor .. "->" .. sig
      end
    end
  end
  return nil
end

--- Execute `dexrs/eval` against the active LSP client and display the formatted result.
---@param ctx table?
---@param method string
---@param opts table
local function execute_eval(ctx, method, opts)
  local params = vim.deepcopy(opts or {})
  params.method = method
  -- Avoid sending empty Lua table `{}` for `args` (Neovim may encode empty tables as JSON `{}`).
  if type(params.args) == "table" and #params.args == 0 then
    params.args = nil
  end

  util.notify("Evaluating " .. short_method_name(method) .. "...")
  lsp.request(ctx and ctx.root, "dexrs/eval", params, function(res, err)
    if err then return notify_error("dexrs/eval failed: " .. tostring(err)) end
    if not res then return warn("Empty dexrs/eval response") end
    M.show_result(method, res)
  end, ctx and ctx.buf)
end

--- Run interactive sandbox evaluation (`:Dexrs eval`).
---@param ctx table?
---@param args? string[]
function M.run(ctx, args)
  local parsed, parse_err = M.parse_args(args)
  if not parsed then
    return notify_error(parse_err)
  end

  local function with_method(desc)
    if not desc or vim.trim(desc) == "" then return end
    desc = vim.trim(desc)
    if not parsed.args_provided and M.method_has_params(desc) then
      vim.ui.input({
        prompt = string.format(
          "Args for %s (JSON array or comma-separated scalars, default []): ",
          short_method_name(desc)
        ),
      }, function(input)
        if input == nil then return end
        local parsed_args, err = M.parse_input_args(input)
        if not parsed_args then return notify_error(err) end
        parsed.opts.args = parsed_args
        execute_eval(ctx, desc, parsed.opts)
      end)
    else
      execute_eval(ctx, desc, parsed.opts)
    end
  end

  local function prompt_method()
    vim.ui.input({
      prompt = "DEX method descriptor (e.g. Lpkg/Cls;->m()V): ",
    }, with_method)
  end

  if parsed.method then
    return with_method(parsed.method)
  end

  -- Try Smali buffer detection first if in a Smali scratch view
  if ctx and ctx.smali then
    local smali_desc = method_from_smali_buf(ctx)
    if smali_desc then
      return with_method(smali_desc)
    end
    return prompt_method()
  end

  -- Query `dexrs/ir` at cursor to resolve the enclosing DEX method descriptor
  if ctx and ctx.file and ctx.uri and ctx.request then
    lsp.request(ctx.root, "dexrs/ir", {
      textDocument = { uri = ctx.uri },
      position = { line = ctx.request.line, character = ctx.request.col },
    }, function(res, err)
      if not err and res and type(res.descriptor) == "string" and res.descriptor ~= "" then
        with_method(res.descriptor)
      else
        prompt_method()
      end
    end, ctx.buf)
  else
    prompt_method()
  end
end

return M
