local M = {}

function M.notify(message, level)
  vim.notify(vim.fn.strtrans(tostring(message)), level or vim.log.levels.INFO, { title = "dexrs.nvim" })
end

function M.progress(title)
  local id
  return function(message, status, percent)
    if require("dexrs.config").options.progress then
      id = vim.api.nvim_echo({ { message } }, false, {
        id = id, kind = "progress", title = title, source = "dexrs.nvim",
        status = status or "running", percent = percent,
      })
    end
  end
end

function M.system(argv, opts, cb)
  local ok, process = pcall(vim.system, argv, opts, vim.schedule_wrap(cb))
  if not ok then
    vim.schedule(function()
      cb({ code = -1, stderr = tostring(process) })
    end)
    return nil
  end
  return process
end

function M.lines(cb)
  local tail = ""
  return function(err, chunk)
    if err then
      return
    end
    if not chunk then
      if tail ~= "" then
        cb(tail)
      end
      return
    end
    local data, start = tail .. chunk, 1
    while true do
      local eol = data:find("\n", start, true)
      if not eol then
        tail = data:sub(start)
        break
      end
      cb(data:sub(start, eol - 1))
      start = eol + 1
    end
  end
end

function M.error(result, action)
  local detail = vim.trim(result.stderr or "")
  return action .. (detail == "" and (" (exit %d)"):format(result.code) or (": " .. detail))
end

function M.absolute(path)
  local abs = vim.fs.abspath(path)
  return vim.uv.fs_realpath(abs) or abs
end

return M
