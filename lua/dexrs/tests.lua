-- Headless end-to-end smoke tests for pure-Lua dexrs.nvim + native `dexrs lsp`.
local M = {}

local function assert_eq(got, want, label)
  if got ~= want then
    error(string.format("%s: got %s, want %s", label, vim.inspect(got), vim.inspect(want)))
  end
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
  local lsp = require("dexrs.lsp")
  local context = require("dexrs.context")
  assert(type(dexrs.setup) == "function", "dexrs.setup missing")
  assert(type(dexrs.run) == "function", "dexrs.run missing")
  assert(type(dexrs.complete) == "function", "dexrs.complete missing")

  local completions = dexrs.complete("", "Dexrs ", 6)
  assert(vim.tbl_contains(completions, "open"), "missing :Dexrs open")
  assert(vim.tbl_contains(completions, "packages"), "missing :Dexrs packages")
  assert(vim.tbl_contains(completions, "resources"), "missing :Dexrs resources")
  assert(vim.tbl_contains(completions, "manifest"), "missing :Dexrs manifest")
  assert(vim.tbl_contains(completions, "smali"), "missing :Dexrs smali")
  assert(vim.tbl_contains(completions, "ir"), "missing :Dexrs ir")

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

  local opened, open_res, open_err = false, nil, nil
  lsp.open_project(apk_path, { target = "kotlin" }, function(res, err)
    open_res, open_err, opened = res, err, true
  end)
  assert(vim.wait(15000, function() return opened end, 25), "timeout opening " .. apk_path)
  assert(not open_err and open_res, "open_project failed: " .. tostring(open_err))
  assert((open_res.classCount or 0) > 0, "expected >0 classes")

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

  print(string.format(
    "dexrs.nvim live LSP tests passed (%s: %d classes, %d packages, %d resources)",
    apk_path, open_res.classCount or 0, pkgs.total or 0, info.resourceCount or 0
  ))
  return true
end

return M
