-- Headless end-to-end smoke tests for pure-Lua dexrs.nvim + native `dexrs lsp`.
local M = {}

local function assert_eq(got, want, label)
  if got ~= want then
    error(string.format("%s: got %s, want %s", label, vim.inspect(got), vim.inspect(want)))
  end
end

local function find_by_field(list, field, value)
  for _, item in ipairs(list or {}) do
    if item[field] == value then return item end
  end
  return nil
end

local function wait_request(method, params, timeout_ms)
  local lsp = require("dexrs.lsp")
  local done, out_res, out_err = false, nil, nil
  lsp.request(nil, method, params or {}, function(res, err)
    out_res, out_err, done = res, err, true
  end)
  assert(vim.wait(timeout_ms or 15000, function() return done end, 25), "timeout waiting for " .. method)
  assert(not out_err, method .. " failed: " .. tostring(out_err))
  return out_res
end

function M.run(apk_path)
  local dexrs = require("dexrs")
  local config = require("dexrs.config")
  local lsp = require("dexrs.lsp")
  local eval_mod = require("dexrs.eval")
  local context = require("dexrs.context")
  assert(type(dexrs.setup) == "function", "dexrs.setup missing")
  assert(type(dexrs.run) == "function", "dexrs.run missing")
  assert(type(dexrs.complete) == "function", "dexrs.complete missing")
  assert_eq(config.defaults.keys.eval, "e", "default eval key")
  assert_eq(config.defaults.keys.projects, "w", "default projects key")
  assert(type(lsp.commands()["dexrs.eval"]) == "function", "missing dexrs.eval LSP command")

  local completions = dexrs.complete("", "Dexrs ", 6)
  assert(vim.tbl_contains(completions, "open"), "missing :Dexrs open")
  assert(vim.tbl_contains(completions, "open-form"), "missing :Dexrs open-form")
  assert(vim.tbl_contains(completions, "projects"), "missing :Dexrs projects")
  assert(vim.tbl_contains(completions, "use"), "missing :Dexrs use")
  assert(vim.tbl_contains(completions, "close"), "missing :Dexrs close")
  assert(vim.tbl_contains(completions, "packages"), "missing :Dexrs packages")
  assert(vim.tbl_contains(completions, "resources"), "missing :Dexrs resources")
  assert(vim.tbl_contains(completions, "manifest"), "missing :Dexrs manifest")
  assert(vim.tbl_contains(completions, "smali"), "missing :Dexrs smali")
  assert(vim.tbl_contains(completions, "ir"), "missing :Dexrs ir")
  assert(vim.tbl_contains(completions, "eval"), "missing :Dexrs eval")

  local close_comp = dexrs.complete("", "Dexrs close ", 12)
  assert(vim.tbl_contains(close_comp, "all"), "missing 'all' completion for :Dexrs close")

  local eval_flags = dexrs.complete("--", "Dexrs eval --", 13)
  assert(vim.tbl_contains(eval_flags, "--trace"), "missing --trace completion")
  assert(vim.tbl_contains(eval_flags, "--program-only"), "missing --program-only completion")
  assert(vim.tbl_contains(eval_flags, "--runidbg"), "missing --runidbg completion")
  assert(vim.tbl_contains(eval_flags, "--device=pixel8pro"), "missing --device=pixel8pro completion")
  assert(vim.tbl_contains(eval_flags, "--device=pixel5"), "missing --device=pixel5 completion")
  assert(vim.tbl_contains(eval_flags, "--device=s24ultra"), "missing --device=s24ultra completion")
  assert(vim.tbl_contains(eval_flags, "--device=xiaomi14"), "missing --device=xiaomi14 completion")
  assert(vim.tbl_contains(eval_flags, "--no-jdk-helper"), "missing --no-jdk-helper completion")

  -- eval argument parsing & helper unit tests
  assert_eq(eval_mod.method_has_params("La/B;->zero()V"), false, "zero-arg method_has_params")
  assert_eq(eval_mod.method_has_params("La/B;->one(I)Ljava/lang/String;"), true, "one-arg method_has_params")

  local parsed_eval, perr = eval_mod.parse_args({
    "--trace",
    "--program-only",
    "--runidbg",
    "--device=s24ultra",
    "--fuel=250000",
    "--no-jdk-helper",
    "La/B;->dec(I)Ljava/lang/String;",
    '{"args":[7]}',
  })
  assert(not perr and parsed_eval, "eval parse_args failed: " .. tostring(perr))
  assert_eq(parsed_eval.method, "La/B;->dec(I)Ljava/lang/String;", "eval parsed method")
  assert_eq(parsed_eval.opts.traceCalls, true, "eval --trace")
  assert_eq(parsed_eval.opts.traceProgramOnly, true, "eval --program-only")
  assert_eq(parsed_eval.opts.useRunidbg, true, "eval --runidbg")
  assert_eq(parsed_eval.opts.device, "s24ultra", "eval --device")
  assert_eq(parsed_eval.opts.maxFuel, 250000, "eval --fuel")
  assert_eq(parsed_eval.opts.useJdkHelper, false, "eval --no-jdk-helper")
  assert_eq(parsed_eval.args_provided, true, "eval json args_provided")
  assert_eq(parsed_eval.opts.args[1], 7, "eval json args[1]")

  local csv_args, csv_err = eval_mod.parse_input_args('42, "hello, world", true, null')
  assert(not csv_err and csv_args, "parse_input_args csv failed: " .. tostring(csv_err))
  assert_eq(csv_args[1], 42, "csv int")
  assert_eq(csv_args[2], "hello, world", "csv quoted string")
  assert_eq(csv_args[3], true, "csv bool")
  assert_eq(csv_args[4], vim.NIL, "csv null")

  -- eval.format_result unit tests: returned + mutatedStatics + captured_artifacts + trace
  local ret_text = table.concat(eval_mod.format_result("Lcom/demo/Crypto;->decode(I)[B", {
    status = "returned",
    fuelUsed = 1234,
    value = { type = "byte[]", length = 4, hex = "deadbeef" },
    mutatedStatics = {
      { field = "Lcom/demo/Crypto;->KEY:Ljava/lang/String;", value = { type = "String", value = "secret" } },
    },
    captured_artifacts = {
      {
        kind = "dynamic_dex",
        path = "/data/user/0/app/cache/payload.dex",
        size = 8,
        head_hex = "6465780a30333500",
        base64 = "ZGV4CjAzNQA=",
      },
    },
    trace = {
      { depth = 0, method = "Lcom/demo/Crypto;->decode(I)[B", args = "7", outcome = "returned byte[4]" },
      { depth = 1, method = "Lcom/demo/Crypto;->xor([B)[B", args = "byte[4]", outcome = "returned byte[4]" },
    },
  }), "\n")
  assert(ret_text:find("Status:   returned", 1, true), "format_result returned status")
  assert(ret_text:find("Fuel:     1234", 1, true), "format_result fuel")
  assert(ret_text:find("byte[4] hex=deadbeef", 1, true), "format_result byte[] value")
  assert(ret_text:find("KEY:Ljava/lang/String; = \"secret\"", 1, true), "format_result mutatedStatics")
  assert(ret_text:find("[1] dynamic_dex /data/user/0/app/cache/payload.dex (8 bytes, head=6465780a30333500)", 1, true), "format_result captured_artifacts")
  assert(ret_text:find("[0] Lcom/demo/Crypto;->decode(I)[B (7) returned byte[4]", 1, true), "format_result trace depth 0")
  assert(ret_text:find("[1] Lcom/demo/Crypto;->xor([B)[B (byte[4]) returned byte[4]", 1, true), "format_result trace depth 1")

  -- dump_artifact base64 decode round-trip
  local dump_dir = "/tmp/opencode/dexrs-eval-test-" .. tostring(vim.uv.hrtime())
  local dumped_path, dump_err = eval_mod.dump_artifact({
    kind = "dynamic_dex",
    path = "/data/user/0/app/cache/payload.dex",
    size = 8,
    base64 = "ZGV4CjAzNQA=",
  }, 1, dump_dir)
  assert(not dump_err and dumped_path, "dump_artifact failed: " .. tostring(dump_err))
  local fd = assert(vim.uv.fs_open(dumped_path, "r", 420), "open dumped artifact")
  local raw_bytes = vim.uv.fs_read(fd, 16, 0)
  vim.uv.fs_close(fd)
  assert_eq(raw_bytes, "dex\n035\0", "dumped artifact decoded bytes")
  pcall(vim.uv.fs_unlink, dumped_path)
  pcall(vim.uv.fs_rmdir, dump_dir)

  -- eval.format_result unit tests: threw + stackTrace + missing_env
  local threw_text = table.concat(eval_mod.format_result("Lcom/demo/App;->init()V", {
    status = "threw",
    fuelUsed = 88,
    threw = { class = "Ljava/lang/SecurityException;", message = "missing key" },
    stackTrace = {
      "com.demo.App.init(App.java:42)",
      "com.demo.Main.start(Main.java:10)",
    },
    missing_env = {
      {
        kind = "method",
        class = "Landroid/content/Context;",
        name = "getPackageName",
        descriptor = "()Ljava/lang/String;",
        reason = "unmodelled framework method",
        caller = "Lcom/demo/App;->init()V",
        suggested_mock = "--mock Landroid/content/Context;->getPackageName()Ljava/lang/String;=com.demo",
      },
    },
  }), "\n")
  assert(threw_text:find("Status:   threw", 1, true), "format_result threw status")
  assert(threw_text:find("Threw:    Ljava/lang/SecurityException;: missing key", 1, true), "format_result threw detail")
  assert(threw_text:find("at com.demo.App.init(App.java:42)", 1, true), "format_result stackTrace")
  assert(threw_text:find("[method] Landroid/content/Context;->getPackageName()Ljava/lang/String;", 1, true), "format_result missing_env member")
  assert(threw_text:find("suggest: --mock Landroid/content/Context;->getPackageName()Ljava/lang/String;=com.demo", 1, true), "format_result missing_env suggest")

  -- eval.format_result unit test: refused
  local refused_text = table.concat(eval_mod.format_result("Lcom/demo/Loop;->spin()V", {
    status = "refused",
    fuelUsed = 500000,
    refusal = "fuel budget exhausted (500000 steps)",
  }), "\n")
  assert(refused_text:find("Status:   refused", 1, true), "format_result refused status")
  assert(refused_text:find("Refusal:  fuel budget exhausted (500000 steps)", 1, true), "format_result refusal text")

  -- eval scratch buffer options & cmd_env check
  local eval_buf = eval_mod.show_result("Lcom/demo/Loop;->spin()V", {
    status = "refused",
    fuelUsed = 500000,
    refusal = "fuel budget exhausted",
  })
  assert_eq(vim.bo[eval_buf].buftype, "nofile", "eval scratch buftype")
  assert_eq(vim.bo[eval_buf].bufhidden, "wipe", "eval scratch bufhidden")
  assert_eq(vim.bo[eval_buf].modifiable, false, "eval scratch modifiable")
  pcall(vim.api.nvim_win_close, 0, true)
  local env = lsp.cmd_env()
  assert(env == nil or type(env) == "table", "lsp.cmd_env must return table or nil")

  assert_eq(
    context.cache_project_root("/tmp/cache/v1/projects/0123456789abcdef/src/a/B.kt"),
    "/tmp/cache/v1/projects/0123456789abcdef",
    "cache_project_root"
  )

  apk_path = apk_path or vim.env.DEXRS_TEST_APK
  if not apk_path or apk_path == "" or vim.fn.filereadable(apk_path) ~= 1 then
    print("dexrs.nvim unit tests passed (set DEXRS_TEST_APK for live LSP smoke)")
    return true
  end

  local prev_sock = config.options.lsp.socket
  config.options.lsp.socket = false
  local ok_live, err_live = pcall(function()
    local opened, open_res, open_err = false, nil, nil
    lsp.open_project(apk_path, { target = "kotlin" }, function(res, err)
      open_res, open_err, opened = res, err, true
    end)
    assert(vim.wait(15000, function() return opened end, 25), "timeout opening " .. apk_path)
    assert(not open_err and open_res, "open_project failed: " .. tostring(open_err))
    assert((open_res.classCount or 0) > 0, "expected >0 classes")
    local p1_id = open_res.projectId or open_res.id
    assert(type(p1_id) == "string" and p1_id ~= "", "open_project missing projectId")
    assert_eq(lsp.active_project_id(), p1_id, "active_project_id after opening project 1")

    local info = wait_request("dexrs/info", {})
    assert(type(info.resourceCount) == "number", "dexrs/info missing resourceCount")

    local pkgs = wait_request("dexrs/listPackages", { limit = 20 })
    assert(#(pkgs.packages or {}) > 0, "expected >0 packages")

    local manifest = wait_request("dexrs/manifest", {})
    assert(manifest.manifest ~= nil, "expected manifest")

    if info.resourceCount > 0 then
      local res_page = wait_request("dexrs/searchResources", { query = "app_name", limit = 5 })
      assert(#(res_page.items or {}) > 0, "expected matching resources.arsc entry")
    end

    -- Live LSP `dexrs/eval` smoke test: discover a real method via `workspace/symbol` and evaluate it
    local syms = wait_request("workspace/symbol", { query = "toString" })
    local eval_params = nil
    local eval_label = nil
    for _, sym in ipairs(syms or {}) do
      if sym.kind == 6 and type(sym.containerName) == "string" and sym.containerName ~= "" and type(sym.name) == "string" then
        local mname = sym.name:match("^([^%(]+)") or sym.name
        if mname ~= "" and mname ~= "<init>" and mname ~= "<clinit>" then
          eval_params = { class = sym.containerName, name = mname, maxFuel = 50000, useJdkHelper = false }
          eval_label = sym.containerName .. "." .. mname
          break
        end
      end
    end
    assert(eval_params ~= nil, "expected at least one method symbol for live dexrs/eval test")
    local eval_res = wait_request("dexrs/eval", eval_params)
    assert(
      eval_res and (eval_res.status == "returned" or eval_res.status == "void" or eval_res.status == "threw" or eval_res.status == "refused"),
      "unexpected live dexrs/eval response: " .. vim.inspect(eval_res)
    )
    local eval_lines = eval_mod.format_result(eval_label, eval_res)
    assert(#eval_lines >= 4, "expected formatted eval output lines")

    -- Multi-project management live E2E test: open a second DEX alongside `apk_path`
    local second_dex = "/opt/github/dex-rs/fixtures/dex/java-naming.dex"
    assert(vim.fn.filereadable(second_dex) == 1, "missing second fixture DEX: " .. second_dex)
    local opened2, open_res2, open_err2 = false, nil, nil
    lsp.open_project(second_dex, { target = "java" }, function(res, err)
      open_res2, open_err2, opened2 = res, err, true
    end)
    assert(vim.wait(15000, function() return opened2 end, 25), "timeout opening " .. second_dex)
    assert(not open_err2 and open_res2, "open_project (2nd) failed: " .. tostring(open_err2))
    local p2_id = open_res2.projectId or open_res2.id
    assert(type(p2_id) == "string" and p2_id ~= "" and p2_id ~= p1_id, "expected distinct projectId for 2nd project")

    local function wait_list_projects()
      local done, projs, perr = false, nil, nil
      lsp.list_projects(function(list, err)
        projs, perr, done = list, err, true
      end)
      assert(vim.wait(10000, function() return done end, 25), "timeout waiting for lsp.list_projects")
      assert(not perr and type(projs) == "table", "lsp.list_projects failed: " .. tostring(perr))
      return projs
    end

    local projs2 = wait_list_projects()
    assert(#projs2 >= 2, "expected >=2 open projects, got " .. tostring(#projs2))
    assert_eq(lsp.active_project_id(), p2_id, "active project should be newly opened 2nd project")

    local use_comp = dexrs.complete("", "Dexrs use ", 10)
    assert(vim.tbl_contains(use_comp, p1_id), "expected p1_id in :Dexrs use completions")
    assert(vim.tbl_contains(use_comp, p2_id), "expected p2_id in :Dexrs use completions")

    -- Switch active default back to project 1 and verify `dexrs/status` auto-injects p1_id
    local p1_entry = find_by_field(projs2, "projectId", p1_id) or open_res
    local p2_entry = find_by_field(projs2, "projectId", p2_id) or open_res2
    lsp.set_active_project(p1_id, p1_entry)
    local st1 = wait_request("dexrs/status", {})
    local st1_pid = st1.projectId or (st1.summary and st1.summary.projectId)
    assert_eq(st1_pid, p1_id, "dexrs/status must route to active project 1 without explicit projectId")

    -- Switch active default to project 2 and verify `dexrs/status` auto-injects p2_id
    lsp.set_active_project(p2_id, p2_entry)
    local st2 = wait_request("dexrs/status", {})
    local st2_pid = st2.projectId or (st2.summary and st2.summary.projectId)
    assert_eq(st2_pid, p2_id, "dexrs/status must route to active project 2 without explicit projectId")

    -- Close project 2 and verify active_project_id smoothly falls back to project 1
    local closed2, close_res2, close_err2 = false, nil, nil
    lsp.close_project(p2_id, function(res, err)
      close_res2, close_err2, closed2 = res, err, true
    end)
    assert(vim.wait(10000, function() return closed2 end, 25), "timeout waiting for lsp.close_project")
    assert(not close_err2 and close_res2, "lsp.close_project failed: " .. tostring(close_err2))
    assert_eq(lsp.active_project_id(), p1_id, "active_project_id must switch back to p1 after closing p2")

    local projs_after = wait_list_projects()
    assert_eq(#projs_after, 1, "list_projects should have 1 project remaining after closing p2")
    assert_eq(projs_after[1].projectId or projs_after[1].id, p1_id, "remaining project must be p1")

    print(string.format(
      "dexrs.nvim live LSP tests passed (%s: %d classes, %d packages, %d resources, eval %s -> %s, multi-project switch/close OK)",
      apk_path, open_res.classCount or 0, pkgs.total or 0, info.resourceCount or 0, eval_label, tostring(eval_res.status)
    ))
  end)

  config.options.lsp.socket = prev_sock
  for _, c in ipairs(vim.lsp.get_clients({ name = "dexrs" })) do
    c:stop(true)
  end
  vim.wait(1000, function() return #vim.lsp.get_clients({ name = "dexrs" }) == 0 end, 20)
  lsp.set_active_project(nil)

  if not ok_live then
    error(err_live)
  end
  return true
end

function M.run_form_tests()
  local config = require("dexrs.config")
  local form = require("dexrs.form")
  local lsp = require("dexrs.lsp")
  local dexrs = require("dexrs")

  -- 0. Command completion checks
  local subcmds = dexrs.complete("", "Dexrs ", 6)
  assert(vim.tbl_contains(subcmds, "open"), "missing :Dexrs open")
  assert(vim.tbl_contains(subcmds, "open-form"), "missing :Dexrs open-form")
  local target_comp = dexrs.complete("k", "Dexrs open app.apk k", 20)
  assert(vim.tbl_contains(target_comp, "kotlin"), "expected kotlin completion for :Dexrs open <path> <target>")

  -- 1. Parse live `<dexrs> plugins` output
  local bin = lsp.dexrs_bin()
  local proc = vim.system({ bin, "plugins" }, { text = true }):wait(5000)
  assert_eq(proc.code, 0, "dexrs plugins exit code")
  local parsed = form.parse_plugins_output(proc.stdout)
  assert(#parsed >= 3, "expected at least 3 plugins from `dexrs plugins`")

  local cfg_deobf = find_by_field(parsed, "id", "cfg-deobf")
  assert(cfg_deobf, "missing cfg-deobf plugin")
  assert(cfg_deobf.version ~= "", "missing cfg-deobf version")
  local opt_opaque = find_by_field(cfg_deobf.options, "name", "opaque-predicates")
  assert(opt_opaque, "missing cfg-deobf.opaque-predicates")
  assert_eq(opt_opaque.kind, "bool", "opaque-predicates kind")
  assert_eq(opt_opaque.default, true, "opaque-predicates default")
  assert(opt_opaque.doc ~= "", "opaque-predicates doc")

  local opt_unflatten = find_by_field(cfg_deobf.options, "name", "unflatten")
  assert(opt_unflatten, "missing cfg-deobf.unflatten")
  assert_eq(opt_unflatten.kind, "bool", "unflatten kind")
  assert_eq(opt_unflatten.default, true, "unflatten default")

  local opt_fuel = find_by_field(cfg_deobf.options, "name", "max-fuel")
  assert(opt_fuel, "missing cfg-deobf.max-fuel")
  assert_eq(opt_fuel.kind, "int", "max-fuel kind")
  assert_eq(opt_fuel.default, 500000, "max-fuel default")
  assert_eq(opt_fuel.min, 0, "max-fuel min")
  assert_eq(opt_fuel.max, 2147483647, "max-fuel max")

  local smart_naming = find_by_field(parsed, "id", "smart-naming")
  assert(smart_naming, "missing smart-naming plugin")
  assert(find_by_field(smart_naming.options, "name", "impl-naming"), "missing smart-naming.impl-naming")
  assert(find_by_field(smart_naming.options, "name", "infer-method-names"), "missing smart-naming.infer-method-names")

  local str_decrypt = find_by_field(parsed, "id", "string-decrypt")
  assert(str_decrypt, "missing string-decrypt plugin")
  local opt_min_sdk = find_by_field(str_decrypt.options, "name", "min-sdk")
  assert(opt_min_sdk, "missing string-decrypt.min-sdk")
  assert_eq(opt_min_sdk.kind, "int", "min-sdk kind")
  assert_eq(opt_min_sdk.default, 1, "min-sdk default")
  assert_eq(opt_min_sdk.min, 1, "min-sdk min")
  assert_eq(opt_min_sdk.max, 1000, "min-sdk max")

  local opt_cipher = find_by_field(str_decrypt.options, "name", "cipher")
  assert(opt_cipher, "missing string-decrypt.cipher")
  assert_eq(opt_cipher.kind, "str", "cipher kind")
  assert_eq(opt_cipher.default, "AES/ECB/PKCS5Padding", "cipher default")

  local opt_dec_cls = find_by_field(str_decrypt.options, "name", "decryptor-class")
  assert(opt_dec_cls, "missing string-decrypt.decryptor-class")
  assert_eq(opt_dec_cls.kind, "str", "decryptor-class kind")
  assert_eq(opt_dec_cls.default, "", "decryptor-class default")

  local discovered = form.discover_plugins(true)
  assert_eq(#discovered, #parsed, "discover_plugins count")

  -- 1b. Synthetic parse_plugins_output edge cases:
  --     - `(not compiled into this build)` skipped
  --     - `no plugin is compiled into this build` returns {}
  --     - Choice `<a|b|c>` parsed with kind="choice" and choices={"a","b","c"}
  --     - Unescaped quotes & backslashes in default strings preserved verbatim
  local empty_parsed = form.parse_plugins_output("cfg-deobf (not compiled into this build)\nno plugin is compiled into this build\n")
  assert_eq(#empty_parsed, 0, "no compiled plugins output parses to {}")

  local mixed_output = table.concat({
    "my-plugin 1.2.3",
    "  -P my-plugin.mode=<fast|balanced|thorough>  (default: balanced)",
    "      analysis depth mode",
    '  -P my-plugin.pattern=<text>  (default: "a\\"b\\\\c")',
    "      literal backslash and quote pattern",
    "cfg-deobf (not compiled into this build)",
    "smart-naming (not compiled into this build)",
  }, "\n")
  local mixed_parsed = form.parse_plugins_output(mixed_output)
  assert_eq(#mixed_parsed, 1, "not-compiled lines skipped")
  assert_eq(mixed_parsed[1].id, "my-plugin", "compiled plugin parsed")
  local mode_opt = find_by_field(mixed_parsed[1].options, "name", "mode")
  assert(mode_opt, "choice option parsed")
  assert_eq(mode_opt.kind, "choice", "choice option kind")
  assert_eq(mode_opt.default, "balanced", "choice option default")
  assert_eq(table.concat(mode_opt.choices or {}, ","), "fast,balanced,thorough", "choice options list")
  local pat_opt = find_by_field(mixed_parsed[1].options, "name", "pattern")
  assert(pat_opt, "string option parsed")
  assert_eq(pat_opt.kind, "str", "string option kind")
  assert_eq(pat_opt.default, 'a\\"b\\\\c', "unquote_default preserves literal quotes and backslashes")

  -- Test rendering empty plugins list and cycling Choice option in UI
  local empty_handle = form.open("/tmp/opencode/empty.apk", { fresh = true, plugins = {} })
  local empty_text = table.concat(vim.api.nvim_buf_get_lines(empty_handle.buf, 0, -1, false), "\n")
  assert(empty_text:find("(no plugins compiled into this build)", 1, true), "empty plugins notice rendered")
  empty_handle.close()

  local choice_handle = form.open("/tmp/opencode/choice.apk", { fresh = true, plugins = mixed_parsed })
  assert(choice_handle.select_field("plugin:my-plugin"), "select my-plugin")
  choice_handle.toggle_at_cursor() -- enable & expand
  assert(choice_handle.select_field("opt:my-plugin.mode"), "select choice option")
  assert_eq(choice_handle.state.plugin_values["my-plugin"]["mode"], "balanced", "choice initial default")
  choice_handle.toggle_at_cursor()
  assert_eq(choice_handle.state.plugin_values["my-plugin"]["mode"], "thorough", "choice cycle 1")
  choice_handle.toggle_at_cursor()
  assert_eq(choice_handle.state.plugin_values["my-plugin"]["mode"], "fast", "choice cycle 2 wrap")
  choice_handle.close()

  -- 2. Test form.build_open_opts
  local state = form.default_state("/tmp/app.apk", parsed)
  local def_opts = form.build_open_opts(state)
  assert_eq(def_opts.target, "kotlin", "default target")
  assert_eq(def_opts.verify, nil, "default verify omitted")
  assert_eq(def_opts.rename_short, false, "default rename_short")
  assert_eq(def_opts.no_tidy, false, "default no_tidy")
  assert_eq(def_opts.compose_plain, false, "default compose_plain")
  assert_eq(def_opts.export_all, false, "default export_all")
  assert_eq(#def_opts.plugins, 0, "default plugins empty")
  assert_eq(next(def_opts.plugin_options), nil, "default plugin_options empty")
  assert_eq(def_opts.mapping_file, nil, "default mapping_file nil")
  assert_eq(def_opts.project_file, nil, "default project_file nil")

  -- Modify fields, enable cfg-deobf with 2 custom options, and modify a disabled plugin option
  state.target = "kotlin"
  state.verify = "report"
  state.rename_short = true
  state.no_tidy = true
  state.compose_plain = true
  state.export_all = true
  state.mapping_file = "/tmp/proguard.txt"
  state.project_file = "/tmp/sidecar.dexrs-project.json"
  state.enabled_plugins["cfg-deobf"] = true
  state.plugin_values["cfg-deobf"]["unflatten"] = false
  state.plugin_values["cfg-deobf"]["max-fuel"] = 12345
  -- Leave opaque-predicates at default (true)
  -- Modify disabled plugin option (must NOT be emitted)
  state.plugin_values["string-decrypt"]["min-sdk"] = 29

  local opts = form.build_open_opts(state)
  assert_eq(opts.target, "kotlin", "modified target")
  assert_eq(opts.verify, "report", "modified verify")
  assert_eq(opts.rename_short, true, "modified rename_short")
  assert_eq(opts.no_tidy, true, "modified no_tidy")
  assert_eq(opts.compose_plain, true, "modified compose_plain under kotlin")
  assert_eq(opts.export_all, true, "modified export_all")
  assert_eq(opts.mapping_file, "/tmp/proguard.txt", "modified mapping_file")
  assert_eq(opts.project_file, "/tmp/sidecar.dexrs-project.json", "modified project_file")
  assert_eq(#opts.plugins, 1, "one enabled plugin")
  assert_eq(opts.plugins[1], "cfg-deobf", "enabled plugin id")
  assert_eq(opts.plugin_options["cfg-deobf.unflatten"], "false", "custom bool plugin option")
  assert_eq(opts.plugin_options["cfg-deobf.max-fuel"], "12345", "custom int plugin option")
  assert_eq(opts.plugin_options["cfg-deobf.opaque-predicates"], nil, "untouched default option omitted")
  assert_eq(opts.plugin_options["string-decrypt.min-sdk"], nil, "disabled plugin option omitted")

  -- Switching target to java suppresses compose_plain
  state.target = "java"
  local java_opts = form.build_open_opts(state)
  assert_eq(java_opts.compose_plain, false, "compose_plain suppressed for java")

  -- 3. Interactive floating form UI lifecycle in headless Neovim
  form.clear_session()
  local submitted_opts = nil
  local handle = form.open("/tmp/opencode/demo.apk", {
    fresh = true,
    plugins = parsed,
    on_submit = function(o)
      submitted_opts = o
    end,
    on_plain = function() end,
  })
  assert(vim.api.nvim_win_is_valid(handle.win), "form floating window should be valid")
  assert(vim.api.nvim_buf_is_valid(handle.buf), "form buffer should be valid")

  -- Cursor starts at target; toggle kotlin -> java
  handle.toggle_at_cursor()
  assert_eq(handle.state.target, "java", "UI toggle target")

  -- Move down to verify and cycle default -> enforce -> report
  handle.move(1)
  handle.toggle_at_cursor()
  assert_eq(handle.state.verify, "enforce", "UI cycle verify 1")
  handle.toggle_at_cursor()
  assert_eq(handle.state.verify, "report", "UI cycle verify 2")

  -- Move down to rename_short and toggle true
  handle.move(1)
  handle.toggle_at_cursor()
  assert_eq(handle.state.rename_short, true, "UI toggle rename_short")

  -- Jump to cfg-deobf plugin row and toggle ON (must auto-expand!)
  assert(handle.select_field("plugin:cfg-deobf"), "select cfg-deobf row")
  handle.toggle_at_cursor()
  assert_eq(handle.state.enabled_plugins["cfg-deobf"], true, "UI enable cfg-deobf")
  assert_eq(handle.state.expanded_plugins["cfg-deobf"], true, "UI auto-expand cfg-deobf")

  -- Jump to cfg-deobf.unflatten option row, toggle OFF, verify custom badge, reset, toggle OFF again
  assert(handle.select_field("opt:cfg-deobf.unflatten"), "select unflatten option row")
  handle.toggle_at_cursor()
  assert_eq(handle.state.plugin_values["cfg-deobf"]["unflatten"], false, "UI toggle plugin bool option")
  local buf_text = table.concat(vim.api.nvim_buf_get_lines(handle.buf, 0, -1, false), "\n")
  assert(buf_text:find("(1 custom)", 1, true), "expected (1 custom) badge in form buffer")

  handle.reset_at_cursor()
  assert_eq(handle.state.plugin_values["cfg-deobf"]["unflatten"], true, "UI reset single option to default")
  handle.toggle_at_cursor()
  assert_eq(handle.state.plugin_values["cfg-deobf"]["unflatten"], false, "UI re-toggle option")

  -- Test integer option range placement ([min..max] before doc), range validation, and refocus after vim.ui.input
  assert(handle.select_field("opt:cfg-deobf.max-fuel"), "select max-fuel option row")
  local fuel_line = vim.api.nvim_buf_get_lines(
    handle.buf,
    vim.api.nvim_win_get_cursor(handle.win)[1] - 1,
    vim.api.nvim_win_get_cursor(handle.win)[1],
    false
  )[1]
  local range_pos = fuel_line:find("[0..2147483647]", 1, true)
  local doc_pos = fuel_line:find("maximum fuel", 1, true)
  assert(range_pos and doc_pos and range_pos < doc_pos, "expected [min..max] compactly before doc comment: " .. fuel_line)

  local other_win = vim.api.nvim_list_wins()[1]
  if other_win == handle.win then
    vim.cmd("split")
    other_win = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(handle.win)
  end
  local orig_ui_input = vim.ui.input
  local next_input = nil
  vim.ui.input = function(_, cb)
    -- Simulate vim.ui.input stealing focus to another window before invoking callback
    if vim.api.nvim_win_is_valid(other_win) then
      vim.api.nvim_set_current_win(other_win)
    end
    cb(next_input)
  end
  local ok_inp, err_inp = pcall(function()
    next_input = nil -- cancel
    handle.toggle_at_cursor()
    assert_eq(vim.api.nvim_get_current_win(), handle.win, "refocus form win after vim.ui.input cancel")
    next_input = "-5"
    handle.toggle_at_cursor()
    assert_eq(handle.state.plugin_values["cfg-deobf"]["max-fuel"], 500000, "negative int rejected")
    assert_eq(vim.api.nvim_get_current_win(), handle.win, "refocus form win after range error")
    next_input = "notanint"
    handle.toggle_at_cursor()
    assert_eq(handle.state.plugin_values["cfg-deobf"]["max-fuel"], 500000, "non-int rejected")
    assert_eq(vim.api.nvim_get_current_win(), handle.win, "refocus form win after non-int error")
    next_input = "42000"
    handle.toggle_at_cursor()
    assert_eq(handle.state.plugin_values["cfg-deobf"]["max-fuel"], 42000, "valid int accepted")
    assert_eq(vim.api.nvim_get_current_win(), handle.win, "refocus form win after valid int")
    -- Test collapse from option row via expand_at_cursor("collapse")
    handle.expand_at_cursor("collapse")
    assert_eq(handle.state.expanded_plugins["cfg-deobf"], false, "collapse from option row")
    -- Test mapping_file edit & clear with reset_at_cursor
    assert(handle.select_field("mapping_file"), "select mapping_file row")
    next_input = "/tmp/opencode/fake-map.txt"
    handle.toggle_at_cursor()
    assert_eq(handle.state.mapping_file, "/tmp/opencode/fake-map.txt", "mapping_file updated")
    assert_eq(vim.api.nvim_get_current_win(), handle.win, "refocus form win after path edit")
    handle.reset_at_cursor()
    assert_eq(handle.state.mapping_file, "", "mapping_file cleared with x")
  end)
  vim.ui.input = orig_ui_input
  if not ok_inp then error(err_inp) end

  -- Test viewport scroll preservation across render() when scrolled down
  assert(handle.select_field("plugin:string-decrypt"), "select string-decrypt row")
  handle.toggle_at_cursor() -- enable & expand (21 options -> exceeds default 24-line headless height)
  assert(handle.select_field("opt:string-decrypt.trust-statics"), "select bottom option trust-statics")
  local view_before = vim.api.nvim_win_call(handle.win, vim.fn.winsaveview)
  if view_before.topline > 1 then
    handle.toggle_at_cursor()
    local view_after = vim.api.nvim_win_call(handle.win, vim.fn.winsaveview)
    assert_eq(view_after.topline, view_before.topline, "viewport topline preserved across render()")
    handle.toggle_at_cursor() -- restore default
  end
  -- Disable & collapse string-decrypt again so submitted state stays unchanged
  assert(handle.select_field("plugin:string-decrypt"), "re-select string-decrypt")
  handle.toggle_at_cursor()
  handle.expand_at_cursor("collapse")

  -- Submit form and verify callback + cleanup + closed guard preventing double submit/cancel
  handle.submit()
  assert(not vim.api.nvim_win_is_valid(handle.win), "form window should be closed after submit")
  assert(not vim.api.nvim_buf_is_valid(handle.buf), "form buffer should be wiped after submit")
  assert(submitted_opts ~= nil, "on_submit should have been invoked")
  -- Calling submit() or cancel() again after close must be a no-op
  local prev_sub = submitted_opts
  submitted_opts = nil
  handle.submit()
  assert_eq(submitted_opts, nil, "double submit must be prevented by closed guard")
  submitted_opts = prev_sub
  assert_eq(submitted_opts.target, "java", "submitted target")
  assert_eq(submitted_opts.verify, "report", "submitted verify")
  assert_eq(submitted_opts.rename_short, true, "submitted rename_short")
  assert_eq(submitted_opts.plugins[1], "cfg-deobf", "submitted plugin")
  assert_eq(submitted_opts.plugin_options["cfg-deobf.unflatten"], "false", "submitted plugin option")
  assert_eq(submitted_opts.plugin_options["cfg-deobf.max-fuel"], "42000", "submitted int plugin option")

  -- 3b. Test external window close triggers on_cancel exactly once, and double cancel is guarded
  local cancel_count = 0
  local ext_handle = form.open("/tmp/opencode/ext-close.apk", {
    fresh = true,
    plugins = parsed,
    on_cancel = function()
      cancel_count = cancel_count + 1
    end,
  })
  assert(vim.api.nvim_win_is_valid(ext_handle.win), "ext_handle win valid")
  vim.api.nvim_win_close(ext_handle.win, true)
  assert_eq(cancel_count, 1, "external nvim_win_close must invoke on_cancel once")
  ext_handle.cancel()
  ext_handle.submit()
  assert_eq(cancel_count, 1, "subsequent cancel/submit must be no-op after external close")

  local cancel_count2 = 0
  local can_handle = form.open("/tmp/opencode/cancel-guard.apk", {
    fresh = true,
    plugins = parsed,
    on_cancel = function()
      cancel_count2 = cancel_count2 + 1
    end,
  })
  can_handle.cancel()
  can_handle.cancel()
  assert_eq(cancel_count2, 1, "double cancel must invoke on_cancel only once")

  -- 3c. Test BufReadCmd placeholder protection & cleanup on cancel and external :q
  local open_mod = require("dexrs.open")
  vim.fn.mkdir("/tmp/opencode", "p")
  local dummy_dex = "/tmp/opencode/dexrs-placeholder-" .. tostring(vim.uv.hrtime()) .. ".dex"
  vim.fn.writefile({ "DEX_ORIGINAL_BYTES_12345" }, dummy_dex)
  local prev_open_bin = config.options.open_binary
  config.options.open_binary = "ask"

  local ok_ph, err_ph = pcall(function()
    local ph_buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(ph_buf, dummy_dex)
    vim.api.nvim_win_set_buf(0, ph_buf)

    local captured_handle = nil
    local orig_form_open = form.open
    form.open = function(p, cbs)
      captured_handle = orig_form_open(p, vim.tbl_extend("force", cbs or {}, { fresh = true, plugins = parsed }))
      return captured_handle
    end

    local ok_h, err_h = pcall(function()
      open_mod.handle({ buf = ph_buf, match = dummy_dex })
      -- Synchronous guard checks immediately after BufReadCmd
      assert_eq(vim.bo[ph_buf].buftype, "nofile", "placeholder buftype must be nofile")
      assert_eq(vim.bo[ph_buf].bufhidden, "wipe", "placeholder bufhidden must be wipe")
      assert_eq(vim.bo[ph_buf].swapfile, false, "placeholder swapfile must be false")
      assert_eq(vim.bo[ph_buf].modifiable, false, "placeholder modifiable must be false")
      assert_eq(vim.bo[ph_buf].readonly, true, "placeholder readonly must be true")
      assert_eq(vim.b[ph_buf].dexrs_placeholder, true, "placeholder marker set")

      -- Wait for scheduled form.open
      assert(vim.wait(2000, function() return captured_handle ~= nil end, 10), "form did not open for BufReadCmd")
      assert(vim.api.nvim_win_is_valid(captured_handle.win), "BufReadCmd form window valid")

      -- Close form externally via nvim_win_close -> must invoke on_cancel -> must wipe placeholder buf
      vim.api.nvim_win_close(captured_handle.win, true)
      assert(not vim.api.nvim_buf_is_valid(ph_buf), "placeholder buffer must be wiped on external form close")
      -- Original file on disk must be untouched
      assert_eq(vim.fn.readfile(dummy_dex)[1], "DEX_ORIGINAL_BYTES_12345", "file on disk untouched")

      -- Second check: open_binary = "ask" with explicit cancel
      captured_handle = nil
      local ph_buf2 = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(ph_buf2, dummy_dex)
      vim.api.nvim_win_set_buf(0, ph_buf2)
      open_mod.handle({ buf = ph_buf2, match = dummy_dex })
      assert(vim.wait(2000, function() return captured_handle ~= nil end, 10), "second form did not open")
      captured_handle.cancel()
      assert(not vim.api.nvim_buf_is_valid(ph_buf2), "placeholder buffer must be wiped on cancel()")

      -- Third check: pressing plain (`on_plain`) restores writable normal buffer & loads file cleanly
      captured_handle = nil
      local ph_buf3 = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(ph_buf3, dummy_dex)
      vim.api.nvim_win_set_buf(0, ph_buf3)
      open_mod.handle({ buf = ph_buf3, match = dummy_dex })
      assert(vim.wait(2000, function() return captured_handle ~= nil end, 10), "third form did not open")
      vim.api.nvim_feedkeys("p", "mx", false)
      assert(vim.api.nvim_buf_is_valid(ph_buf3), "plain buffer remains valid")
      assert_eq(vim.b[ph_buf3].dexrs_placeholder, nil, "dexrs_placeholder cleared on plain")
      assert_eq(vim.bo[ph_buf3].buftype, "", "buftype cleared on plain")
      assert_eq(vim.bo[ph_buf3].bufhidden, "", "bufhidden cleared on plain")
      assert_eq(vim.bo[ph_buf3].modifiable, true, "modifiable restored on plain")
      assert_eq(vim.bo[ph_buf3].readonly, false, "readonly cleared on plain")
      assert_eq(vim.bo[ph_buf3].modified, false, "modified stays false on plain")
      assert_eq(vim.api.nvim_buf_get_lines(ph_buf3, 0, 1, false)[1], "DEX_ORIGINAL_BYTES_12345", "plain loaded file")
      pcall(vim.api.nvim_buf_delete, ph_buf3, { force = true })
    end)
    form.open = orig_form_open
    if not ok_h then error(err_h) end
  end)
  config.options.open_binary = prev_open_bin
  pcall(vim.uv.fs_unlink, dummy_dex)
  if not ok_ph then error(err_ph) end

  -- Verify session persistence keeps settings except mapping_file / project_file
  local handle2 = form.open("/tmp/opencode/second.apk", { plugins = parsed })
  assert_eq(handle2.state.target, "java", "persisted target")
  assert_eq(handle2.state.verify, "report", "persisted verify")
  assert_eq(handle2.state.rename_short, true, "persisted rename_short")
  assert_eq(handle2.state.enabled_plugins["cfg-deobf"], true, "persisted plugin")
  assert_eq(handle2.state.mapping_file, "", "mapping_file resets per target")
  assert_eq(handle2.state.project_file, "", "project_file resets per target")
  handle2.close()
  assert(not vim.api.nvim_win_is_valid(handle2.win), "second form window closed")
  form.clear_session()

  -- 4. Live E2E test with `dexrs lsp`: open java-naming.dex with plugins + -P + mapping_file
  local dex_fixture = "/opt/github/dex-rs/fixtures/dex/java-naming.dex"
  assert(vim.fn.filereadable(dex_fixture) == 1, "missing fixture: " .. dex_fixture)

  vim.fn.mkdir("/tmp/opencode", "p")
  local stamp = tostring(vim.uv.hrtime())
  local map_file = "/tmp/opencode/dexrs-form-test-" .. stamp .. ".mapping.txt"
  local proj_file = "/tmp/opencode/dexrs-form-test-" .. stamp .. ".dexrs-project.json"
  vim.fn.writefile({ "fx.java.naming.RenamedBox -> fx.java.naming.Box:" }, map_file)

  local prev_sock = config.options.lsp.socket
  config.options.lsp.socket = false

  local ok_e2e, err_e2e = pcall(function()
    local done1, res1, err1 = false, nil, nil
    lsp.open_project(dex_fixture, {
      target = "java",
      rename_short = true,
      plugins = { "cfg-deobf" },
      plugin_options = { ["cfg-deobf.unflatten"] = "true" },
      mapping_file = map_file,
      project_file = proj_file,
    }, function(summary, err)
      res1, err1, done1 = summary, err, true
    end)
    assert(vim.wait(20000, function() return done1 end, 25), "timeout waiting for standalone lsp.open_project")
    assert(not err1 and res1, "standalone open_project failed: " .. tostring(err1))
    assert((res1.classCount or 0) > 0, "expected >0 classes in java-naming.dex")
    assert(res1.importedMappings ~= nil, "expected summary.importedMappings from auto importMappings")
    assert((res1.importedMappings.classes_applied or 0) >= 1, "expected >=1 class mapping applied")

    -- Verify settings.dexrs contains strictly runtime settings (no project-open fields)
    local active_client = lsp.get_client(nil, 0)
    assert(active_client, "expected active dexrs LSP client")
    local dexrs_cfg = active_client.config and active_client.config.settings and active_client.config.settings.dexrs or {}
    assert_eq(dexrs_cfg.path, nil, "settings.dexrs must not contain path")
    assert_eq(dexrs_cfg.plugins, nil, "settings.dexrs must not contain plugins")
    assert_eq(dexrs_cfg.pluginOptions, nil, "settings.dexrs must not contain pluginOptions")
    assert_eq(dexrs_cfg.projectFile, nil, "settings.dexrs must not contain projectFile")

    -- Second open on the now-running client exercises the `dexrs/openProject` RPC path too
    local proj_file2 = "/tmp/opencode/dexrs-form-test-" .. stamp .. "-2.dexrs-project.json"
    local done2, res2, err2 = false, nil, nil
    lsp.open_project(dex_fixture, {
      target = "java",
      verify = "off",
      rename_short = true,
      plugins = { "cfg-deobf" },
      plugin_options = { ["cfg-deobf.unflatten"] = "false" },
      mapping_file = map_file,
      project_file = proj_file2,
    }, function(summary, err)
      res2, err2, done2 = summary, err, true
    end)
    assert(vim.wait(20000, function() return done2 end, 25), "timeout waiting for RPC dexrs/openProject")
    assert(not err2 and res2, "RPC open_project failed: " .. tostring(err2))
    assert((res2.classCount or 0) > 0, "expected >0 classes on RPC open_project")
    assert(res2.importedMappings ~= nil, "expected importedMappings on RPC open_project")
    assert((res2.importedMappings.classes_applied or 0) >= 1, "expected >=1 class mapping applied on RPC")
    pcall(vim.uv.fs_unlink, proj_file2)

    -- Third open with nonexistent file must surface real RPC error to cb(nil, err)
    local done3, res3, err3 = false, nil, nil
    lsp.open_project("/tmp/opencode/does-not-exist-" .. stamp .. ".apk", { target = "kotlin" }, function(summary, err)
      res3, err3, done3 = summary, err, true
    end)
    assert(vim.wait(10000, function() return done3 end, 25), "timeout waiting for RPC error")
    assert(res3 == nil and type(err3) == "string" and err3 ~= "", "expected real RPC error on nonexistent file")
  end)

  config.options.lsp.socket = prev_sock
  pcall(vim.uv.fs_unlink, map_file)
  pcall(vim.uv.fs_unlink, proj_file)
  for _, c in ipairs(vim.lsp.get_clients({ name = "dexrs" })) do
    c:stop(true)
  end

  if not ok_e2e then
    error(err_e2e)
  end

  -- 1b. XAPK / APKS / APKM bundle inspector, traversal guard, and cached extraction tests
  local xapk = require("dexrs.xapk")
  assert(xapk.is_bundle("/tmp/app.xapk") == true, "xapk should be recognized")
  assert(xapk.is_bundle("/tmp/app.APKS") == true, "apks should be recognized case-insensitively")
  assert(xapk.is_bundle("/tmp/app.apkm") == true, "apkm should be recognized")
  assert(xapk.is_bundle("/tmp/app.apk") == false, "plain apk is not a split bundle")
  assert(xapk.is_bundle("/tmp/app.zip") == false, "plain zip is not a split bundle")
  assert(xapk.sanitize_entry("com.example.apk") == "com.example.apk")
  assert(xapk.sanitize_entry("splits/base-master.apk") == "splits/base-master.apk")
  assert(xapk.sanitize_entry("../evil.apk") == nil, "must reject .. traversal")
  assert(xapk.sanitize_entry("/etc/passwd") == nil, "must reject absolute paths")
  assert(xapk.sanitize_entry("a\\b.apk") == nil, "must reject backslashes")

  local xapk_sub = dexrs.complete("xa", "Dexrs xa", 8)
  assert(vim.tbl_contains(xapk_sub, "xapk"), "complete missing :Dexrs xapk")

  -- Synthetic .xapk bundle built with python3 zipfile around a valid DEX-bearing APK
  local xapk_path = "/tmp/opencode/dexrs-test-bundle-" .. stamp .. ".xapk"
  local inner_apk_src = apk_path or nil
  local build_xapk_py = table.concat({
    "import json, sys, zipfile",
    "xapk_out, dex_or_apk = sys.argv[1], sys.argv[2]",
    "manifest = {",
    "  'xapk_version': 2,",
    "  'package_name': 'com.example.xapktest',",
    "  'name': 'XapkTest',",
    "  'split_apks': [",
    "    {'file': 'config.arm64_v8a.apk', 'id': 'config.arm64_v8a'},",
    "    {'file': 'com.example.xapktest.apk', 'id': 'base'},",
    "  ],",
    "}",
    "with zipfile.ZipFile(xapk_out, 'w') as z:",
    "  z.writestr('manifest.json', json.dumps(manifest))",
    "  z.writestr('config.arm64_v8a.apk', b'PK\\x05\\x06' + b'\\x00' * 18)",
    "  if dex_or_apk.endswith('.apk'):",
    "    z.write(dex_or_apk, 'com.example.xapktest.apk')",
    "  else:",
    "    import io",
    "    buf = io.BytesIO()",
    "    with zipfile.ZipFile(buf, 'w') as inner:",
    "      inner.write(dex_or_apk, 'classes.dex')",
    "    z.writestr('com.example.xapktest.apk', buf.getvalue())",
  }, "\n")
  local xapk_seed = inner_apk_src or "/opt/github/dex-rs/fixtures/dex/java-naming.dex"
  local mk = vim.system({ "python3", "-c", build_xapk_py, xapk_path, xapk_seed }):wait()
  assert(mk.code == 0, "failed to create synthetic xapk: " .. tostring(mk.stderr))

  local xinfo, xerr, xdone = nil, nil, false
  xapk.inspect(xapk_path, function(info, err)
    xinfo, xerr, xdone = info, err, true
  end)
  assert(vim.wait(5000, function() return xdone end, 15), "timeout waiting for xapk.inspect")
  assert(not xerr and xinfo, "xapk.inspect failed: " .. tostring(xerr))
  assert(xinfo.base and xinfo.base.entry == "com.example.xapktest.apk", "expected manifest base APK first")
  assert(xinfo.apks[1].kind == "base" and xinfo.apks[2].kind == "config", "expected [base] before [config]")
  assert(xinfo.non_config_count == 1 and xinfo.config_count == 1, "expected 1 base + 1 config")

  local ex1, ex1_err, ex1_cached, ex1_done = nil, nil, nil, false
  xapk.extract_entry(xapk_path, xinfo.base.entry, function(p, err, cached)
    ex1, ex1_err, ex1_cached, ex1_done = p, err, cached, true
  end)
  assert(vim.wait(5000, function() return ex1_done end, 15), "timeout waiting for xapk.extract_entry (1)")
  assert(not ex1_err and ex1 and ex1_cached == false, "1st extract should write fresh file: " .. tostring(ex1_err))
  assert(vim.uv.fs_stat(ex1) ~= nil, "extracted base APK missing on disk")

  local ex2, ex2_err, ex2_cached, ex2_done = nil, nil, nil, false
  xapk.extract_entry(xapk_path, xinfo.base.entry, function(p, err, cached)
    ex2, ex2_err, ex2_cached, ex2_done = p, err, cached, true
  end)
  assert(vim.wait(5000, function() return ex2_done end, 15), "timeout waiting for xapk.extract_entry (2)")
  assert(not ex2_err and ex2 == ex1 and ex2_cached == true, "2nd extract should hit cache")

  local xcache_dir = xapk.cache_dir(xapk_path)
  pcall(vim.uv.fs_unlink, xapk_path)
  if xcache_dir then pcall(vim.fn.delete, xcache_dir, "rf") end

  print("dexrs.nvim form & live E2E tests passed!")
  return true
end

return M
