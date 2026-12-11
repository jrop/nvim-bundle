--- The content-addressed module format: how a module's hash is computed, and
--- the two files that `fs` storage writes, a registry file per module and a
--- shim per dependency. Every function here works on strings, so `build`
--- (which hashes modules) and `deps` (which writes and verifies files) agree on
--- one definition.
---
--- A module's hash is taken over its canonical text, in which every linked
--- require reads `require '__nvim_bundle_registry__.<hash>'`. For example, a
--- registry file in project `myplug` reads `require 'myplug.vendor.__registry.<hash>'`,
--- and replacing that prefix with the placeholder gives the canonical text
--- back, so one module has one hash in every project and in every bundle.
local M = {}

M.PLACEHOLDER = '__nvim_bundle_registry__'

--- The name of one module's code: 32 hex digits of a sha256. It covers the
--- package the module belongs to, so unrelated libraries that happen to hold
--- the same text never share it, and the module's role, because an entry
--- receives the script's `arg` while a library receives an empty one.
--- @param salt string the module's package
--- @param role 'entry'|'library'
--- @param text string canonical text
--- @return string
function M.hash(salt, role, text)
  return vim.fn.sha256(table.concat({ salt, role, #text, text }, '\n')):sub(1, 32)
end

--- The hash of a require cycle, over every member's canonical text in which
--- the calls between members read `__cycle_<i>`. Member i is then named
--- `hash(salt, role, cycle .. ':' .. i)`.
--- @param members { salt: string, role: 'entry'|'library', text: string }[] sorted by id
--- @return string
function M.cycle_hash(members)
  local parts = {}
  for _, member in ipairs(members) do
    parts[#parts + 1] = table.concat({ member.salt, member.role, #member.text, member.text }, '\n')
  end
  return vim.fn.sha256(table.concat(parts, '\n'))
end

--- @param prefix string
--- @param hash string
--- @return string
function M.require_text(prefix, hash) return ("require '%s.%s'"):format(prefix, hash) end

--- Replace one prefix of the registry's require paths with another, e.g., a
--- project's `myplug.vendor.__registry` with the placeholder.
--- @param text string
--- @param from string
--- @param to string
--- @return string
function M.reprefix(text, from, to)
  local escaped = vim.pesc("'" .. from .. '.')
  return (text:gsub(escaped, function() return "'" .. to .. '.' end))
end

--- The hashes that `text` requires through the registry prefix `prefix`.
--- @param text string
--- @param prefix string
--- @return string[]
function M.refs(text, prefix)
  local found = {}
  for hash in text:gmatch(vim.pesc("'" .. prefix .. '.') .. "(%x+)'") do
    found[#found + 1] = hash
  end
  return found
end

--------------------------------------------------------------------------------
-- Registry files
--------------------------------------------------------------------------------

--- Every registry file caches its module in `package.loaded` under the same
--- key that a bundle uses, so an unbundled project and a bundle share one
--- instance of the same code. The loader is generic for the same reason as a
--- bundle's: it carries the module's return type through to `require`.
---
--- A registry file can also be the script, i.e. the file `arg[0]` names: the
--- shim points `arg[0]` at its entry's file, and a script that starts itself
--- again, as test.nvim's workers do, runs that file directly. Then the loader
--- does two things that a bundle does:
--- 1. It puts `.` on the runtimepath, so `require` finds the other registry
---    files under `./lua`.
--- 2. A require of the module while the script still runs it, e.g. a spec that
---    requires its own test runner, runs the body again with an empty `arg`,
---    instead of failing as a require cycle.
local LOADER = [[
---@diagnostic disable
local __loading = package.loaded['nvim-bundle/1'] or {}
package.loaded['nvim-bundle/1'] = __loading
local __source = debug.getinfo(1, 'S').source:sub(2)
local __main = arg and arg[0] and vim.uv.fs_realpath(arg[0]) == vim.uv.fs_realpath(__source)
---@generic T
---@param load fun(arg: string[], ...): T
---@return T
local function __load(load, arg, ...)
  local key = 'nvim-bundle/1:%s'
  local cached = package.loaded[key]
  if cached == __loading then
    if __main then return load({}, ...) end
    error("loop or previous error loading module '" .. key .. "'", 2)
  end
  if cached ~= nil then return cached end
  package.loaded[key] = __loading
  if __main then vim.opt.rtp:prepend '.' end
  local value = load(arg, ...)
  if value == nil then value = true end
  package.loaded[key] = value
  return value
end
return __load(function(arg, ...)
]]
local FOOTER = 'end, arg, ...)\n'

--- @class nvim-bundle.registry.Module
--- @field hash string
--- @field salt string the package, which the file records as `src`
--- @field cycle? string `<cycle hash>:<i>` for a member of a require cycle
--- @field filenames string[] the sources that produced it, sorted
--- @field text string canonical text

--- The file `__registry/<hash>.lua` for `module` in a registry whose requires
--- start with `prefix`.
--- @param module nvim-bundle.registry.Module
--- @param prefix string
--- @return string
function M.render(module, prefix)
  local lines = { '-- src=' .. module.salt }
  if module.cycle then lines[#lines + 1] = '-- cycle=' .. module.cycle end
  for _, filename in ipairs(module.filenames) do
    lines[#lines + 1] = '-- filename=' .. filename
  end
  local header = table.concat(lines, '\n') .. '\n' .. LOADER:format(module.hash)
  return header .. M.reprefix(module.text, M.PLACEHOLDER, prefix) .. FOOTER
end

--- @class nvim-bundle.registry.File
--- @field salt string
--- @field cycle? string
--- @field filenames string[]
--- @field hash string the hash its loader caches under
--- @field body string the module's text, with the file's own prefix

--- Read a file that `render` wrote, or return nil for any other file.
--- @param content string
--- @return nvim-bundle.registry.File?
function M.parse(content)
  local salt = content:match '^%-%- src=([^\n]*)\n'
  if not salt then return nil end
  local pos = #'-- src=' + #salt + 2
  local cycle = content:match('^%-%- cycle=([^\n]*)\n', pos)
  if cycle then pos = pos + #'-- cycle=' + #cycle + 1 end
  local filenames = {}
  while true do
    local filename = content:match('^%-%- filename=([^\n]*)\n', pos)
    if not filename then break end
    filenames[#filenames + 1] = filename
    pos = pos + #'-- filename=' + #filename + 1
  end
  local hash = content:match("^.-local key = 'nvim%-bundle/1:(%x+)'\n", pos)
  if not hash or content:sub(pos, pos + #LOADER:format(hash) - 1) ~= LOADER:format(hash) then
    return nil
  end
  local body_start = pos + #LOADER:format(hash)
  if content:sub(-#FOOTER) ~= FOOTER then return nil end
  return {
    salt = salt,
    cycle = cycle,
    filenames = filenames,
    hash = hash,
    body = content:sub(body_start, #content - #FOOTER),
  }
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
local ENTRY_SHIM = [[
---@diagnostic disable
-- Generated by nvim-bundle; do not edit.
local __source = debug.getinfo(1, 'S').source
if
  arg
  and arg[0]
  and __source:sub(1, 1) == '@'
  and vim.fn.fnamemodify(__source:sub(2), ':p') == vim.fn.fnamemodify(arg[0], ':p')
then
  arg[0] = vim.fs.dirname(__source:sub(2)) .. '/__registry/%s.lua'
  return dofile(arg[0])
end
return %s
]]

local TABLE_SHIM = [[
---@diagnostic disable
-- Generated by nvim-bundle; do not edit.
return {
%s}
]]

--- The shim `vendor/<alias>.lua` for a dependency whose entry is `entry`, or,
--- without an entry, a table of loaders keyed by module id, as a registry
--- bundle returns.
--- @param prefix string
--- @param entry string? the entry's hash
--- @param ids table<string, string>? module id -> hash, without an entry
--- @return string
function M.shim(prefix, entry, ids)
  if entry then return ENTRY_SHIM:format(entry, M.require_text(prefix, entry)) end
  local loaders = {}
  for id, hash in pairs(ids or {}) do
    loaders[#loaders + 1] = ('  [%q] = function() return %s end,\n'):format(
      id,
      M.require_text(prefix, hash)
    )
  end
  table.sort(loaders)
  local lines = loaders
  return TABLE_SHIM:format(table.concat(lines))
end

--- The hash a lock records for an `fs` dependency: its shim, which names
--- every module it reaches through their hashes.
--- @param salt string
--- @param shim string
--- @param prefix string
--- @return string
function M.root(salt, shim, prefix)
  return vim.fn.sha256(salt .. '\n' .. M.reprefix(shim, prefix, M.PLACEHOLDER)):sub(1, 32)
end

--------------------------------------------------------------------------------
-- Verification
--------------------------------------------------------------------------------

--- Whether every file in `files` has the name its content hashes to. A module
--- outside any cycle is checked on its own; the members of a cycle are
--- checked together, by hashing the cycle again from their texts.
--- @param files table<string, nvim-bundle.registry.File> hash -> parsed file
--- @param prefix string the registry prefix the files were written with
--- @return boolean
function M.verify(files, prefix)
  local cycles = {}
  for hash, file in pairs(files) do
    if file.hash ~= hash then return false end
    local text = M.reprefix(file.body, prefix, M.PLACEHOLDER)
    if not file.cycle then
      if M.hash(file.salt, 'library', text) ~= hash then return false end
    else
      local cycle, index = file.cycle:match '^(%x+):(%d+)$'
      if not cycle then return false end
      if M.hash(file.salt, 'library', file.cycle) ~= hash then return false end
      cycles[cycle] = cycles[cycle] or {}
      cycles[cycle][tonumber(index)] = { hash = hash, salt = file.salt, text = text }
    end
  end
  for cycle, members in pairs(cycles) do
    local placed = {}
    for i, member in ipairs(members) do
      local text = member.text
      for j, other in ipairs(members) do
        text = text:gsub(
          vim.pesc("'" .. M.PLACEHOLDER .. '.' .. other.hash .. "'"),
          "'" .. M.PLACEHOLDER .. '.__cycle_' .. j .. "'"
        )
      end
      placed[i] = { salt = member.salt, role = 'library', text = text }
    end
    if #placed ~= vim.tbl_count(members) or M.cycle_hash(placed) ~= cycle then return false end
  end
  return true
end

return M
