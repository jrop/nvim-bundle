--- The files that `fs` storage writes: one registry file per module of each
--- dependency, named after where its source came from, and a shim per
--- dependency. Every function here works on strings, so `build` (which links
--- modules) and `deps` (which writes them) agree on one definition.
---
--- A module's text names the modules it requires by their registry names
--- behind a placeholder prefix, e.g. `require '__nvim_bundle_registry__.<name>'`,
--- because one build of a dependency is written into any project, and each
--- project's registry has its own prefix, e.g. `myplug.vendor`.
local M = {}

M.PLACEHOLDER = '__nvim_bundle_registry__'

--------------------------------------------------------------------------------
-- Paths
--------------------------------------------------------------------------------

--- One folder or file name in the registry. `require` reads `.` as `/`, so
--- `.` becomes `+`, and every other character outside `[A-Za-z0-9_-]` is
--- percent-encoded, so no two names encode alike. For example, `img.nvim`
--- becomes `img+nvim`, and `a+b` becomes `a%2Bb`.
--- @param segment string
--- @return string
local function encode(segment)
  return (
    segment:gsub('[^%w_%-]', function(char)
      if char == '.' then return '+' end
      return ('%%%02X'):format(char:byte())
    end)
  )
end

--- The folder that holds a dependency's modules at one commit: its URL without
--- the scheme, one folder per segment, with the commit after the last one. For
--- example, `https://github.com/jrop/img.nvim` at `701d339208b7…` is
--- `github+com/jrop/img+nvim@701d339208b7`. A URL without a host, such as
--- `file:///src/dep`, starts with its scheme instead: `file/src/dep@…`.
--- @param url string the canonical URL
--- @param commit string
--- @return string
function M.folder(url, commit)
  local scheme, rest = url:match '^(%a[%w+.-]*)://(.*)$'
  local segments = vim.split(rest or url, '/', { trimempty = true })
  if scheme and rest and vim.startswith(rest, '/') then table.insert(segments, 1, scheme) end
  segments = vim.tbl_map(encode, segments)
  segments[#segments] = segments[#segments] .. '@' .. commit:sub(1, 12)
  return table.concat(segments, '/')
end

--- The registry path of the source file `rel`, a path below the source root.
--- @param folder string
--- @param rel string
--- @return string
function M.module_path(folder, rel)
  local segments = vim.split(rel:gsub('%.lua$', ''), '/')
  return folder .. '/' .. table.concat(vim.tbl_map(encode, segments), '/') .. '.lua'
end

--- The registry path of a dependency's table of loaders, for a dependency
--- without an entry. An encoded source path never holds a bare `@`, so no
--- module shares it.
--- @param folder string
--- @return string
function M.index_path(folder) return folder .. '/@index.lua' end

--- The name that `require` finds the module at `path` under, below the
--- registry's prefix. It follows the module id: Neovim finds `dep/init.lua`
--- as `dep`, unless a `dep.lua` shadows it, and then the id is `dep.init`.
--- @param path string
--- @param id string the module's id
--- @return string
function M.name(path, id)
  local name = path:gsub('%.lua$', ''):gsub('/', '.')
  if vim.endswith(name, '.init') and not vim.endswith(id, 'init') then
    name = name:sub(1, -#'.init' - 1)
  end
  return name
end

--- @param prefix string
--- @param name string
--- @return string
function M.require_text(prefix, name) return ("require '%s.%s'"):format(prefix, name) end

--- Replace one prefix of the registry's require paths with another, e.g. the
--- placeholder with a project's `myplug.vendor`.
--- @param text string
--- @param from string
--- @param to string
--- @return string
function M.reprefix(text, from, to)
  local escaped = vim.pesc("'" .. from .. '.')
  return (text:gsub(escaped, function() return "'" .. to .. '.' end))
end

--- The registry names that `text` requires through the prefix `prefix`.
--- @param text string
--- @param prefix string
--- @return string[]
function M.refs(text, prefix)
  local found = {}
  for name in text:gmatch(vim.pesc("'" .. prefix .. '.') .. "([^']+)'") do
    found[#found + 1] = name
  end
  return found
end

--------------------------------------------------------------------------------
-- Registry files
--------------------------------------------------------------------------------

--- @class nvim-bundle.registry.Module
--- @field path string below the registry
--- @field name string what `require` finds it under, below the registry's prefix
--- @field key string what `package.loaded` caches it under, after `nvim-bundle/2:`
--- @field text string its linked source, with the placeholder prefix

--- A registry file keeps the module's code on its source lines, so an error
--- reports the line of the source file: the loader fits on line 1, before the
--- module's first line, and the module's code is the function it calls.
--- emmylua drops the module's type when that function is a local passed in,
--- but keeps it when the function is written inline, and a one-line loader
--- has no room for `---@generic` lines, so an inline cast to a generic
--- function type carries the module's return type through to `require`.
---
--- The loader caches the module in `package.loaded` under its source's
--- repository, commit, and path, so every registry that holds it shares one
--- instance.
---
--- A registry file can also be the script, i.e. the file `arg[0]` names: the
--- shim points `arg[0]` at its entry's file, and a script that starts itself
--- again, as test.nvim's workers do, runs that file directly. Only the script
--- receives `arg`; every other module receives an empty table, as plugin code
--- in Neovim does, so a library's main guard never passes. The script's loader
--- also does two things that a bundle does:
--- 1. It puts `.` on the runtimepath, so `require` finds the other registry
---    files under `./lua`.
--- 2. A require of the module while the script still runs it, e.g. a spec that
---    requires its own test runner, runs the body again with an empty `arg`,
---    instead of failing as a require cycle.
---
--- `vim.uv.fs_realpath` returns nil for a path that does not exist, so the
--- file's own path must resolve, or two missing paths would compare equal.
local LOADER = table.concat({
  "local __loading = package.loaded['nvim-bundle/2'] or {}",
  "package.loaded['nvim-bundle/2'] = __loading",
  "local __path = vim.uv.fs_realpath(debug.getinfo(1, 'S').source:sub(2))",
  'local __main = __path ~= nil and arg ~= nil and arg[0] ~= nil'
    .. ' and vim.uv.fs_realpath(arg[0]) == __path',
  'local __load = (function(key, body, ...)',
  'local cached = package.loaded[key]',
  'if cached == __loading then',
  'if __main then return body({}, ...) end',
  [[error("loop or previous error loading module '" .. key .. "'", 2)]],
  'end',
  'if cached ~= nil then return cached end',
  'package.loaded[key] = __loading',
  "if __main then vim.opt.rtp:prepend '.' end",
  'local value = body(__main and arg or {}, ...)',
  'if value == nil then value = true end',
  'package.loaded[key] = value',
  'return value',
  'end) --[[@as fun<T>(key: string, body: fun(arg: string[], ...): T, ...): T]]',
  'return __load(%q, function(arg, ...) ',
}, ' ')
local FOOTER = 'end, ...)\n---@diagnostic disable\n'

--- The registry file for `module` in a registry whose requires start with
--- `prefix`.
--- @param module nvim-bundle.registry.Module
--- @param prefix string
--- @return string
function M.render(module, prefix)
  return LOADER:format('nvim-bundle/2:' .. module.key)
    .. M.reprefix(module.text, M.PLACEHOLDER, prefix)
    .. FOOTER
end

--- The text of a dependency's table of loaders, keyed by module id, as a
--- registry bundle returns.
--- @param names table<string, string> module id -> registry name
--- @return string
function M.index(names)
  local loaders = {}
  for id, name in pairs(names) do
    loaders[#loaders + 1] = ('  [%q] = function() return %s end,\n'):format(
      id,
      M.require_text(M.PLACEHOLDER, name)
    )
  end
  table.sort(loaders)
  return 'return {\n' .. table.concat(loaders) .. '}\n'
end

--------------------------------------------------------------------------------
-- Shims
--------------------------------------------------------------------------------

--- A shim that runs as the main script, e.g. `nvim --clean -l
--- lua/myplug/vendor/dep.lua`, points `arg[0]` at the entry's registry file
--- and runs that file, because the entry's main guard compares its own path
--- with `arg[0]`. It runs the file with `dofile`, not `require`, so a later
--- `require` of the entry is not a loop to Lua. A shim that is only required
--- changes nothing.
---
--- emmylua types an untyped `dofile` as `any`, which erases the module's type
--- for every caller, so `__as` gives the `dofile` result the type of the
--- `require` that the function in its first argument would make; that
--- function never runs.
local SHIM = [[
---@diagnostic disable
-- Generated by nvim-bundle; do not edit.
---@generic T
---@param _ fun(): T
---@return T
local function __as(_, value) return value end
local __source = debug.getinfo(1, 'S').source
if
  arg
  and arg[0]
  and __source:sub(1, 1) == '@'
  and vim.fn.fnamemodify(__source:sub(2), ':p') == vim.fn.fnamemodify(arg[0], ':p')
then
  arg[0] = vim.fs.dirname(__source:sub(2)) .. '/%s'
  return __as(function() return %s end, dofile(arg[0]))
end
return %s
]]

--- The shim `vendor/<alias>.lua`, which returns `module`: the dependency's
--- entry, or its table of loaders.
--- @param prefix string
--- @param module nvim-bundle.registry.Module
--- @return string
function M.shim(prefix, module)
  local require_main = M.require_text(prefix, module.name)
  return SHIM:format(module.path, require_main, require_main)
end

return M
