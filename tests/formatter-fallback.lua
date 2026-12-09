-- Behavioral acceptance tests for LSP provider startup.
--
-- Run from the repository root:
--   nvim --headless -u NONE -l tests/formatter-fallback.lua
--
-- Exit 2 means a setup failure (missing guard module or Nix evaluation error).
-- Exit 1 means an acceptance failure.

local this_file = debug.getinfo(1, "S").source:sub(2)
local repo_root = vim.fn.fnamemodify(this_file, ":p:h:h")
local guard_path = repo_root .. "/config/plugins/lsp/startup-guard.lua"

local failures = {}
local check_count = 0

local function check(condition, message)
  check_count = check_count + 1
  if not condition then
    failures[#failures + 1] = message
  end
end

local function is_null(value)
  return value == nil or value == vim.NIL
end

local function contains(list, value)
  if type(list) ~= "table" or list == vim.NIL then
    return false
  end
  for _, item in ipairs(list) do
    if item == value then
      return true
    end
  end
  return false
end

local function find_string(value, needle, seen)
  if type(value) == "string" then
    return value:find(needle, 1, true) ~= nil
  end
  if type(value) ~= "table" or value == vim.NIL then
    return false
  end
  seen = seen or {}
  if seen[value] then
    return false
  end
  seen[value] = true
  for key, item in pairs(value) do
    if find_string(key, needle, seen) or find_string(item, needle, seen) then
      return true
    end
  end
  return false
end

local function load_startup_guard()
  local chunk, load_error = loadfile(guard_path)
  if not chunk then
    io.stderr:write("SETUP: shared startup guard not found: " .. tostring(load_error) .. "\n")
    os.exit(2)
  end

  local ok, module = pcall(chunk)
  if not ok then
    io.stderr:write("SETUP: shared startup guard failed to load: " .. tostring(module) .. "\n")
    os.exit(2)
  end

  if type(module) ~= "table" or type(module.setup) ~= "function" then
    io.stderr:write("SETUP: shared startup guard must expose setup()\n")
    os.exit(2)
  end

  return module
end

local function evaluate_nix(expr)
  local output = vim.fn.system({"nix-instantiate", "--eval", "--strict", "--json", "--expr", expr})
  local status = vim.v.shell_error
  if status ~= 0 then
    error(("nix-instantiate failed with status %d:\n%s"):format(status, output))
  end

  local ok, decoded = pcall(vim.json.decode, output)
  if not ok then
    error("nix-instantiate returned invalid JSON: " .. tostring(decoded))
  end
  return decoded
end

local scratch_root = vim.fn.tempname()
vim.fn.mkdir(scratch_root, "p")
local fixture = scratch_root .. "/fixture.lua"
vim.fn.writefile({"return 1"}, fixture)
vim.cmd("filetype on")
vim.v.errmsg = ""

-- Install the recorder before guard.setup so a notify filter wraps the
-- recorder and only user-visible notifications are recorded.
local notifications = {}
local notification_sentinel = {}
local original_notify = vim.notify
vim.notify = function(message, level, opts)
  notifications[#notifications + 1] = {message = tostring(message), level = level, opts = opts}
  return notification_sentinel
end

local guard = load_startup_guard()

local server_name = "biome"
local missing_command = "nvim-nix-missing-provider-fixture"
local root_markers = {".git"}
local provider_cmd = function(dispatchers)
  return vim.lsp.rpc.start({missing_command}, dispatchers)
end

-- Configure before setup: the guard must not wrap the cmd or alter root
-- detection.
vim.lsp.config(server_name, {
  cmd = provider_cmd,
  filetypes = {"lua"},
  root_dir = scratch_root,
  root_markers = root_markers,
})

guard.setup()

local installed_notify = vim.notify
guard.setup()
check(vim.notify == installed_notify, "setup() must install only one notify filter")

local configured = vim.lsp.config[server_name] or {}
check(configured.cmd == provider_cmd, "guard must not wrap or replace the provider cmd")
check(configured.root_dir == scratch_root, "guard must not change root_dir")
check(
  contains(configured.root_markers, ".git"),
  "guard must not remove the configured root detection markers"
)

local activation = {}
local function capture(label, fn)
  local ok, err = pcall(fn)
  if not ok then
    activation[#activation + 1] = label .. ": " .. tostring(err)
  end
end

notifications = {}
capture("vim.lsp.enable", function()
  vim.lsp.enable(server_name)
end)
capture("FileType activation", function()
  vim.cmd("edit " .. vim.fn.fnameescape(fixture))
end)
vim.wait(500, function()
  return false
end)

local visible_spawn = {}
for _, notification in ipairs(notifications) do
  if
    notification.message:find("Spawning language server with cmd:", 1, true)
    and notification.message:find(
      "The language server is either not installed, missing from PATH, or not executable.",
      1,
      true
    )
  then
    visible_spawn[#visible_spawn + 1] = ("level %d: %s"):format(notification.level, notification.message)
  end
end

check(
  #visible_spawn == 0,
  "known missing-executable spawn warning must be filtered; got:\n  " .. table.concat(visible_spawn, "\n  ")
)
check(
  #activation == 0,
  "missing provider startup must not throw a callback error; got:\n  " .. table.concat(activation, "\n  ")
)
check(vim.v.errmsg == "", "missing provider startup must not set vim.v.errmsg: " .. vim.v.errmsg)

-- Regular notifications, unrelated startup errors, and opts/return forwarding.
notifications = {}
local regular_opts = {title = "fixture-title", timeout = 1234}
local regular_result = vim.notify("regular notification", vim.log.levels.WARN, regular_opts)
check(regular_result == notification_sentinel, "guard must forward the vim.notify return value")
check(#notifications == 1, "regular notifications must not be filtered")
if notifications[1] then
  check(notifications[1].message == "regular notification", "regular notification text must be unchanged")
  check(notifications[1].level == vim.log.levels.WARN, "regular notification level must be forwarded")
  check(notifications[1].opts == regular_opts, "guard must forward opts unchanged")
end

notifications = {}
local unrelated_startup =
  'Spawning language server with cmd: `{ "some-other-provider" }` failed. The language server crashed during startup.'
local unrelated_result = vim.notify(unrelated_startup, vim.log.levels.ERROR, regular_opts)
check(unrelated_result == notification_sentinel, "unrelated startup error must forward the notify return value")
check(
  #notifications == 1 and notifications[1].message == unrelated_startup,
  "unrelated startup errors must not be filtered"
)

notifications = {}
local transport_prefix = "/tmp/nvim-runtime/share/nvim/runtime/lua/vim/lsp/_transport.lua:68: "
local known_body =
  'Spawning language server with cmd: `{ "nvim-nix-missing-provider-fixture" }` failed. The language server is either not installed, missing from PATH, or not executable.'
local known_warning = transport_prefix .. known_body
vim.notify(known_warning, vim.log.levels.WARN, regular_opts)
check(#notifications == 0, "known missing-executable spawn warning must be filtered at WARN")

notifications = {}
local known_error_result = vim.notify(known_warning, vim.log.levels.ERROR, regular_opts)
check(
  known_error_result == notification_sentinel,
  "the same known warning text at ERROR must forward the notify return value"
)
check(
  #notifications == 1
    and notifications[1].message == known_warning
    and notifications[1].level == vim.log.levels.ERROR,
  "the same known warning text at ERROR must stay visible"
)

notifications = {}
local prefixed_unrelated = "unrelated startup failure: " .. known_warning
local prefixed_result = vim.notify(prefixed_unrelated, vim.log.levels.WARN, regular_opts)
check(
  prefixed_result == notification_sentinel,
  "an unrelated error with a known-warning suffix must forward the notify return value"
)
check(
  #notifications == 1 and notifications[1].message == prefixed_unrelated,
  "an unrelated error ending in the known warning text must stay visible"
)

-- Real callback errors must remain visible.
local callback_group = vim.api.nvim_create_augroup("NvimNixGuardCallbackError", {clear = true})
vim.api.nvim_create_autocmd("User", {
  group = callback_group,
  pattern = "NvimNixGuardCallbackError",
  callback = function()
    error("sentinel callback failure")
  end,
})
local callback_ok, callback_error = pcall(vim.cmd, "doautocmd User NvimNixGuardCallbackError")
check(
  not callback_ok and tostring(callback_error):find("sentinel callback failure", 1, true) ~= nil,
  "guard must not hide real callback errors"
)
vim.api.nvim_clear_autocmds({group = callback_group})

-- Nix configuration: declarative providers, no fallback ranking, guard preload.
local nix_expr = ([[
let
  lib = {
    mapAttrs = builtins.mapAttrs;
    nixvim.mkRaw = source: { __raw = source; };
  };
  pkgs = { gitMinimal = "git"; };
  module = import %q;
  result = module { inherit lib pkgs; };
  plugins = result.plugins or {};
  noneLs = plugins."none-ls" or {};
  formatting = (noneLs.sources or {}).formatting or {};
  extraFiles = result.extraFiles or {};
  guardFile = extraFiles."lua/lsp-startup-guard.lua" or {};
  wanted = { biome = 1; eslint = 1; oxlint = 1; };
in {
  servers = builtins.mapAttrs (_: server: {
    enable = server.enable or false;
    activate = if server ? activate then server.activate else null;
  }) (builtins.intersectAttrs wanted (result.lsp.servers or {}));
  imports = map toString (result.imports or []);
  hasLint = plugins ? lint;
  lintEnabled = if plugins ? lint then (plugins.lint.enable or false) else false;
  prettier = formatting.prettier or null;
  formattingNames = builtins.attrNames formatting;
  extraConfigLua = result.extraConfigLua or "";
  extraConfigLuaPre = result.extraConfigLuaPre or "";
  hasGuardFile = extraFiles ? "lua/lsp-startup-guard.lua";
  guardSource = toString (guardFile.source or "");
}
]]):format(repo_root .. "/config/plugins/lsp/default.nix")

local nix_ok, nix = pcall(evaluate_nix, nix_expr)
if not nix_ok then
  io.stderr:write("SETUP: Nix module evaluation failed: " .. tostring(nix) .. "\n")
  os.exit(2)
end

for _, name in ipairs({"biome", "eslint", "oxlint"}) do
  local server = nix.servers and nix.servers[name]
  check(server ~= nil, ("%s must be declared as an LSP server"):format(name))
  if server then
    check(server.enable == true, ("%s LSP must be enabled declaratively"):format(name))
    check(server.activate ~= false, ("%s must not set activate = false"):format(name))
  end
end

check(is_null(nix.prettier), "none-ls prettier fallback must be removed")
check(not contains(nix.formattingNames, "prettier"), "none-ls formatting must not include prettier")
check(not find_string(nix.imports, "lintting.nix"), "obsolete lintting.nix import must be removed")
check(
  nix.hasLint == false or nix.lintEnabled == false,
  "redundant nvim-lint integration must be absent or disabled"
)

check(
  find_string(nix.extraConfigLuaPre, "lsp-startup-guard") and find_string(nix.extraConfigLuaPre, "setup"),
  "extraConfigLuaPre must require and run the startup guard before activation"
)
check(
  not find_string(nix.extraConfigLua, "lsp-startup-guard"),
  "startup guard must be preloaded, not deferred to extraConfigLua"
)
check(
  not find_string(nix.extraConfigLua, "vim.lsp.enable"),
  "hardcoded provider activation guard must be removed from extraConfigLua"
)
check(nix.hasGuardFile == true, "extraFiles must install lua/lsp-startup-guard.lua")
check(
  nix.guardSource:sub(-#"startup-guard.lua") == "startup-guard.lua",
  "guard source must point at startup-guard.lua; got " .. tostring(nix.guardSource)
)

pcall(vim.lsp.enable, server_name, false)
vim.notify = original_notify
vim.fn.delete(scratch_root, "rf")

if #failures > 0 then
  for _, message in ipairs(failures) do
    io.stderr:write("FAIL: " .. message .. "\n")
  end
  io.stderr:write(("%d of %d checks failed\n"):format(#failures, check_count))
  os.exit(1)
end

print(("%d checks passed"):format(check_count))
os.exit(0)
