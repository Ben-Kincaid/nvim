-- Cached, batched gitignore checks for oil.nvim.
--
-- oil calls view_options.is_hidden_file once per directory entry. Doing
-- filesystem work there gets multiplied by the number of entries, and running
-- `git check-ignore` (or `vim.fn.glob`) once per entry makes large worktrees
-- unusably slow, especially on WSL's 9p mounts.
--
-- This resolves every entry in a directory with a single `git check-ignore`
-- call and caches the result.

local uv = vim.uv or vim.loop
local M = {}

local CACHE_TTL_NS = 30 * 1e9
local cache = {}

local function is_git_repo(dir)
  return vim.fs.find(".git", { upward = true, path = dir, limit = 1 })[1] ~= nil
end

---@param dir string
---@param names string[]
---@return table<string, boolean>
local function check_ignore(dir, names)
  if #names == 0 then
    return {}
  end

  local proc
  local ok = pcall(function()
    proc = vim.system(
      { "git", "-C", dir, "check-ignore", "--stdin", "-z" },
      { stdin = table.concat(names, "\0") .. "\0", text = false }
    )
  end)
  if not ok or not proc then
    return {}
  end

  local wait_ok, result = pcall(function()
    return proc:wait(2000)
  end)
  if not wait_ok or not result then
    return {}
  end

  -- 0 = at least one ignored path, 1 = none, 128 = not a repo/fatal.
  if result.code == 128 then
    return {}
  end

  local ignored = {}
  for path in ((result.stdout or ""):gmatch("[^%z]+")) do
    ignored[path] = true
  end
  return ignored
end

---Whether `name` inside `dir` is excluded by git's ignore rules.
---@param dir string
---@param name string
---@return boolean
function M.is_ignored(dir, name)
  if name == "." or name == ".." then
    return false
  end

  -- vim.system() and vim.fs.find() are not allowed in a fast event context.
  if vim.in_fast_event() then
    return false
  end

  local now = uv.hrtime()
  local entry = cache[dir]
  if entry and now - entry.at <= CACHE_TTL_NS and entry.seen[name] then
    return entry.ignored[name] == true
  end

  if not entry or now - entry.at > CACHE_TTL_NS then
    entry = { at = now, repo = is_git_repo(dir), seen = {}, ignored = {} }
    cache[dir] = entry
  end

  if not entry.repo then
    entry.seen[name] = true
    return false
  end

  -- Resolve the whole directory at once so rendering N entries costs one git
  -- call rather than N.
  local names = {}
  local scan_ok = pcall(function()
    for child in vim.fs.dir(dir) do
      names[#names + 1] = child
      entry.seen[child] = true
    end
  end)
  if not scan_ok then
    return false
  end
  entry.ignored = check_ignore(dir, names)

  return entry.ignored[name] == true
end

---Drop cached ignore rules (e.g. after .gitignore is edited).
function M.clear()
  cache = {}
end

vim.api.nvim_create_autocmd("BufWritePost", {
  group = vim.api.nvim_create_augroup("bkincaid_gitignore_cache", { clear = true }),
  pattern = ".gitignore",
  callback = function()
    M.clear()
  end,
})

return M
