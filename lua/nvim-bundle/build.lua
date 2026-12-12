--- The bundler core: discover a source tree, map files to module ids, run the
--- source transforms, and emit one bundle. It lives apart from the CLI so that
--- `install` can build dependencies without requiring the CLI module, which is
--- still loading while it runs a command.
local dto = require 'nvim-bundle.dto'
local files = require 'nvim-bundle.files'
local registry = require 'nvim-bundle.registry'
local transform = require 'nvim-bundle.transform'

local M = {}

--- The source root when none is given, which `install` also applies to a
--- dependency's checkout.
M.DEFAULT_ROOT = 'lua'

local function path_exists(path) return vim.uv.fs_stat(path) ~= nil end

--- @param msg string
--- @return never
local function die(msg) error('nvim-bundle: ' .. msg, 0) end

--- @class nvim-bundle.build.BuildResult
--- @field out string
--- @field entry? string the returned module id, or nil for a registry
--- @field modules integer

--- The one package under a source root, which names a registry bundle and a
--- vendored dependency. Both `foo.lua` and `foo/` name the same package, so they
--- count once. Callers know how the user should resolve an ambiguous root, so
--- they supply the `hint` for the error.
--- @param root string
--- @param hint string
--- @return string
function M.package_name(root, hint)
  local names = {}
  for entry, kind in vim.fs.dir(root) do
    local name = kind == 'directory' and entry or entry:match '^(.+)%.lua$'
    if name then names[name] = true end
  end
  local found = vim.tbl_keys(names)
  table.sort(found)
  if #found ~= 1 then
    local detail = #found == 0 and 'none' or table.concat(found, ', ')
    die(('cannot name the package under %s (found: %s); %s'):format(root, detail, hint))
  end
  return found[1]
end

local function compile_excludes(globs)
  local patterns = {}
  for _, glob in ipairs(globs) do
    local ok, pattern = pcall(vim.glob.to_lpeg, glob)
    if not ok then die(('invalid --exclude glob %q: %s'):format(glob, pattern)) end
    patterns[#patterns + 1] = pattern
  end
  return patterns
end

local function is_excluded(file, patterns)
  for _, pattern in ipairs(patterns) do
    -- Match both the path from the cwd and the path relative to the source
    -- root, so "lua/vendor/**" and "vendor/**" both work.
    if pattern:match(file.path) or pattern:match(file.rel) then return true end
  end
  return false
end

local function list_lua_files(root, patterns)
  local found = {}
  -- math.huge is unbounded, but emmylua types `depth` as integer.
  --- @diagnostic disable-next-line: param-type-mismatch
  for rel, kind in vim.fs.dir(root, { depth = math.huge }) do
    if kind == 'file' and rel:sub(-4) == '.lua' then
      local file = { rel = rel, path = root .. '/' .. rel }
      if not is_excluded(file, patterns) then found[#found + 1] = file end
    end
  end
  table.sort(found, function(a, b) return a.rel < b.rel end)
  return found
end

local function module_id(root, rel)
  local stem = rel:gsub('%.lua$', '')
  if stem == 'init' then return 'init' end
  local parent = stem:match '^(.*)/init$'
  if parent then
    local parent_id = parent:gsub('/', '.')
    -- Match Neovim's lookup order: lua/foo.lua shadows lua/foo/init.lua for
    -- require 'foo', so the init file is reachable as foo.init in that case.
    if path_exists(root .. '/' .. parent .. '.lua') then return parent_id .. '.init' end
    return parent_id
  end
  return (stem:gsub('/', '.'))
end

local function read_source(path)
  local f, err = io.open(path, 'rb')
  if not f then die(('cannot read %s: %s'):format(path, err)) end
  local src = f:read '*a'
  f:close()
  src = src:gsub('^\239\187\191', '') -- UTF-8 BOM
  src = src:gsub('^#![^\n]*\n', '') -- shebang
  if src == '' or src:sub(-1) ~= '\n' then src = src .. '\n' end
  -- Compile at build time so syntax errors name the source file, not the
  -- generated bundle.
  local chunk, load_err = loadstring(src, '@' .. path)
  if not chunk then die(('syntax error in %s: %s'):format(path, load_err)) end
  return src
end

--- The modules grouped into require cycles, i.e. the strongly connected
--- components of the graph of linked requires, each component after every
--- component it requires. A module outside any cycle is a component of one.
--- @param ids string[]
--- @param links table<string, table<string, true>> module id -> ids it calls
--- @return string[][] # the components, each sorted by id
local function require_cycles(ids, links)
  local index, low, on_stack, stack, order = {}, {}, {}, {}, {}
  local visited = 0
  local function visit(id)
    visited = visited + 1
    index[id], low[id] = visited, visited
    stack[#stack + 1] = id
    on_stack[id] = true
    for linked in pairs(links[id]) do
      if not index[linked] then
        visit(linked)
        low[id] = math.min(low[id], low[linked])
      elseif on_stack[linked] then
        low[id] = math.min(low[id], index[linked])
      end
    end
    if low[id] ~= index[id] then return end
    local component = {}
    repeat
      local member = table.remove(stack)
      on_stack[member] = nil
      component[#component + 1] = member
    until member == id
    table.sort(component)
    order[#order + 1] = component
  end
  for _, id in ipairs(ids) do
    if not index[id] then visit(id) end
  end
  return order
end

--- @class nvim-bundle.build.Source
--- @field id string
--- @field path string names the module in an error
--- @field rel string its path below the source root
--- @field src string

--- The name of one module's code in a bundle: 32 hex digits of a sha256. It
--- covers the package the module belongs to, so unrelated libraries that
--- happen to hold the same text never share it, and the module's role,
--- because an entry receives the script's `arg` while a library receives an
--- empty one.
--- @param salt string the module's package
--- @param role 'entry'|'library'
--- @param text string canonical text
--- @return string
local function hash(salt, role, text)
  return vim.fn.sha256(table.concat({ salt, role, #text, text }, '\n')):sub(1, 32)
end

--- The hash of a require cycle, over every member's canonical text in which
--- the calls between members read `__cycle_<i>`. Member i is then named
--- `hash(salt, role, cycle .. ':' .. i)`.
--- @param members { salt: string, role: 'entry'|'library', text: string }[] sorted by id
--- @return string
local function cycle_hash(members)
  local parts = {}
  for _, member in ipairs(members) do
    parts[#parts + 1] = table.concat({ member.salt, member.role, #member.text, member.text }, '\n')
  end
  return vim.fn.sha256(table.concat(parts, '\n'))
end

--- @class nvim-bundle.build.Links
--- @field hashes table<string, string> module id -> hash
--- @field salts table<string, string> module id -> the package that salted it
--- @field cycles table<string, string> module id -> `<cycle hash>:<i>`, for cycle members
--- @field canonical table<string, string> module id -> canonical text
--- @field links table<string, table<string, true>> module id -> ids it calls
--- @field relink fun(id: string, link: fun(hash: string, args: string): string): string

--- Link every module and name each one after a hash of its code, not its id,
--- so the same code gets the same name in every bundle.
--- For example, two identical files `pkg/x.lua` and `pkg/y.lua` get one hash,
--- so `require 'pkg.x'` and `require 'pkg.y'` return one value.
---
--- The hash covers the module's canonical text, in which each linked require
--- reads `require '__nvim_bundle_registry__.<hash>'`, naming the module it
--- calls by that module's hash, so it covers theirs as well: a `canvas` that calls a different `canvas.color`
--- gets a different hash. So each module is hashed after the modules it calls.
--- A require cycle has no member to hash first, so its members, sorted by id,
--- are linked to each other as `__cycle_<i>`, and the cycle is hashed as one
--- text; member i is then named after that hash and its position.
--- @param sources nvim-bundle.build.Source[]
--- @param roles table<string, 'entry'|'library'> module id -> role; library when absent
--- @param define table<string, string>
--- @param salt string? every module's package; else the first segment of its id
--- @return nvim-bundle.build.Links
local function link_modules(sources, roles, define, salt)
  local keys, order, by_id = {}, {}, {}
  -- The first link only finds which modules each one calls, so every module
  -- can share one placeholder key until it has a hash.
  for _, source in ipairs(sources) do
    keys[source.id] = '_'
    order[#order + 1] = source.id
    by_id[source.id] = source
  end
  --- @param key string
  --- @return string
  local function canonical_call(key) return registry.require_text(registry.PLACEHOLDER, key) end
  --- @param id string
  --- @param render? fun(key: string, args: string): string how a linked require reads
  --- @return string text, table<string, true> links
  local function link(id, render)
    --- @type nvim-bundle.transform.Build
    local build = { keys_by_id = keys, define = define, link = render or canonical_call }
    return transform.run(by_id[id].src, by_id[id].path, build)
  end
  --- @param id string
  --- @return 'entry'|'library'
  local function role(id) return roles[id] or 'library' end
  --- @param id string
  --- @return string
  local function salt_of(id) return salt or id:match '^[^.]*' or id end

  local links = {}
  for _, id in ipairs(order) do
    local _, linked = link(id)
    links[id] = linked
  end

  --- @type table<string, string>, table<string, string>, table<string, string>
  local hashes, cycles, canonical = {}, {}, {}
  for _, component in ipairs(require_cycles(order, links)) do
    local first = component[1] --[[@as string]]
    if #component == 1 and not links[first][first] then
      canonical[first] = link(first)
      hashes[first] = hash(salt_of(first), role(first), canonical[first])
    else
      for i, id in ipairs(component) do
        keys[id] = '__cycle_' .. i
      end
      local members = {}
      for _, id in ipairs(component) do
        members[#members + 1] = { salt = salt_of(id), role = role(id), text = (link(id)) }
      end
      local cycle = cycle_hash(members)
      for i, id in ipairs(component) do
        cycles[id] = cycle .. ':' .. i
        hashes[id] = hash(salt_of(id), role(id), cycles[id])
      end
    end
    for _, id in ipairs(component) do
      keys[id] = hashes[id]
    end
    if not canonical[first] then
      for _, id in ipairs(component) do
        canonical[id] = link(id)
      end
    end
  end

  local salts = {}
  for _, id in ipairs(order) do
    salts[id] = salt_of(id)
  end
  return {
    hashes = hashes,
    salts = salts,
    cycles = cycles,
    canonical = canonical,
    links = links,
    relink = function(id, render) return (link(id, render)) end,
  }
end

--- @param files { rel: string, path: string }[]
--- @param ids table<string, string> path -> module id
--- @return nvim-bundle.build.Source[]
local function read_sources(files, ids)
  return vim.tbl_map(
    function(file)
      return { id = ids[file.path], path = file.path, rel = file.rel, src = read_source(file.path) }
    end,
    files
  )
end

--- The output records no path, so the same tree produces the same bytes from
--- any checkout, which is what lets a vendored dependency be pinned by hash.
--- @param sources nvim-bundle.build.Source[]
--- @param entry_id string? the returned module, or nil for a registry
--- @param bin boolean?
--- @param define table<string, string>
--- @param salt string?
--- @return string
local function generate(sources, entry_id, bin, define, salt)
  local linked = link_modules(sources, entry_id and { [entry_id] = 'entry' } or {}, define, salt)
  local hashes = linked.hashes
  --- @param id string
  --- @return string
  local function cache_key(id) return 'nvim-bundle/1:' .. hashes[id] end
  local function bundle_call(hash, args) return ('__mods._%s(%s)'):format(hash, args) end

  local out = {}
  local function emit(line) out[#out + 1] = line end
  if bin then
    emit '#!/usr/bin/env -S nvim --clean -l'
    emit '-- vim: set ft=lua:'
  end
  emit '-- Generated by nvim-bundle; do not edit.'
  emit('-- returns: ' .. (entry_id or 'registry'))
  emit 'local __mods = {}'
  -- One loader owns caching and cycle detection for every module, the way
  -- `require` owns `package.loaded`: a module that returns nothing is cached
  -- as `true`, and a module still loading holds a marker. The generic `T`
  -- carries each module's return type through the loader, which the type
  -- checker could not infer from a cache it sees assigned only later.
  --
  -- Each module is cached in `package.loaded` under `nvim-bundle/1:<hash>`,
  -- and the hash names its code (see `link_modules`). So a second execution
  -- of the same file, and any other bundle that holds the same module, reuses
  -- its value. The marker is shared too, so one bundle recognizes a module
  -- that another is still loading. The `/1` names this protocol, which
  -- bundles from other nvim-bundle releases must agree on to share modules.
  emit "local __LOADING = package.loaded['nvim-bundle/1'] or {}"
  emit "package.loaded['nvim-bundle/1'] = __LOADING"
  emit 'local __loaded = package.loaded'
  emit '---@generic T'
  emit '---@param key string'
  emit '---@param name string? the module id the caller asked for'
  emit '---@param load fun(...): T'
  emit '---@return T'
  emit 'local function __load(key, name, load, ...)'
  emit '  local cached = __loaded[key]'
  emit '  if cached == __LOADING then'
  emit [[    error("loop or previous error loading module '" .. tostring(name) .. "'", 2)]]
  emit '  end'
  emit '  if cached ~= nil then return cached end'
  emit '  __loaded[key] = __LOADING'
  emit '  local value = load(...)'
  emit '  if value == nil then value = true end'
  emit '  __loaded[key] = value'
  emit '  return value'
  emit 'end'

  -- Identical modules share a field, so each field is emitted once, by the
  -- first module that has it.
  local unique, emitted = {}, {}
  for _, source in ipairs(sources) do
    if not emitted[hashes[source.id]] then
      emitted[hashes[source.id]] = true
      unique[#unique + 1] = source.id
    end
  end
  for _, id in ipairs(unique) do
    local field, src, key = '_' .. hashes[id], linked.relink(id, bundle_call), cache_key(id)

    emit ''
    if id == entry_id then
      -- The entry's body is a named function, because the bundle's last line
      -- calls it without the cache when the file runs again. It takes `arg` as
      -- a parameter, so each caller decides whether the entry is the script.
      -- The wrapper still never changes, so pcall/xpcall can infer the
      -- module's return type through it.
      emit '---@param arg string[]'
      emit 'local function __entry(arg, ...)'
      emit(src)
      emit 'end'
      emit(
        ('__mods.%s = function(...) return __load(%q, (...), __entry, arg, ...) end'):format(
          field,
          key
        )
      )
    else
      emit(('__mods.%s = function(...)'):format(field))
      emit(('  return __load(%q, (...), function(...)'):format(key))
      -- Every module shares the bundle's source path, so a library's main
      -- guard (its source compared with `arg[0]`) would pass when the bundle
      -- runs. Only the entry can be the script, so every other module sees
      -- `arg` as plain plugin code in Neovim does: an empty table. The local
      -- shadows the global lexically, which also covers a check made after
      -- loading and every module of a nested bundle.
      emit '---@type string[]'
      emit 'local arg = {}'
      emit(src)
      emit '  end, ...)'
      emit 'end'
    end
  end

  -- Returning the entry's value makes requiring the bundle behave like
  -- requiring the entry source, and executing a bin bundle lets the entry's own
  -- main guard decide whether to run.
  --
  -- An entry already in the cache means an earlier execution of this file ran
  -- it, so this execution is a `require` of a file that has already run, such
  -- as a spec requiring the CLI that runs it. `require` on unbundled source
  -- evaluates the file again but reuses every library from `package.loaded`,
  -- so the bundle evaluates the entry again with the shared libraries. The
  -- entry then sees an empty `arg`, as a library does, so its main guard does
  -- not start the CLI a second time.
  if entry_id then
    emit ''
    emit(('if __loaded[%q] ~= nil then return __entry({}, ...) end'):format(cache_key(entry_id)))
    emit(('return __mods._%s(%q)'):format(hashes[entry_id], entry_id))
    return table.concat(out, '\n')
  end

  -- The returned table maps module ids to lazy loaders. Each loader calls the
  -- bundled module function, so creating the table evaluates nothing.
  emit ''
  emit 'return {'
  for _, source in ipairs(sources) do
    local id = source.id
    emit(('  [%q] = function() return __mods._%s(%q) end,'):format(id, hashes[id], id))
  end
  emit '}'
  return table.concat(out, '\n')
end

--- The modules under `root`, read and checked: no two files share a module
--- id, `entry` is among them, and the Lua parser that linking needs exists.
--- @param root string
--- @param exclude string[]
--- @param entry string?
--- @return nvim-bundle.build.Source[]
local function discover(root, exclude, entry)
  if not path_exists(root) then die('source root not found: ' .. root) end
  local files = list_lua_files(root, compile_excludes(exclude))

  local ids = {}
  local by_id = {}
  for _, file in ipairs(files) do
    local id = module_id(root, file.rel)
    local other = by_id[id]
    if other then
      die(('module id collision: %s and %s both map to %s'):format(other, file.path, id))
    end
    by_id[id] = file.path
    ids[file.path] = id
  end

  -- Module ids already encode Neovim's lookup order, so the entry is found by
  -- id, and an excluded or absent file is simply not among them.
  if entry and not by_id[entry] then
    die(('module %q is not in the bundle (no such file under %s, or excluded)'):format(entry, root))
  end

  -- 0.10 returns no value from language.add on success, while newer versions
  -- return true, so exercise the parser instead of checking the return value.
  local has_parser = pcall(function()
    vim.treesitter.language.add 'lua'
    local parser = vim.treesitter.get_string_parser('return 1\n', 'lua')
    parser:parse()
  end)
  if not has_parser then die 'Neovim Lua parser is required for static require resolution' end

  return read_sources(files, ids)
end

--- `opts.entry` is the module the bundle returns; without one, the bundle
--- returns a registry. The options are validated because this is the public
--- Lua API, so a caller's typo must fail rather than be ignored.
--- @param opts nvim-bundle.dto.BuildOptions
--- @return nvim-bundle.build.BuildResult
function M.build(opts)
  opts = dto.check(dto.BuildOptions, opts, 'build options') --[[@as nvim-bundle.dto.BuildOptions]]
  local root = (opts.root or M.DEFAULT_ROOT):gsub('/+$', '')
  if opts.bin and not opts.entry then
    die '--bin needs an entry (for example: nvim-bundle build mycli --bin)'
  end
  -- A registry returns no single module, so its default file is named after
  -- the root's one package.
  local out = opts.out or ('dist/%s.lua'):format(opts.entry or M.package_name(root, 'pass --out'))
  local sources = discover(root, opts.exclude or {}, opts.entry)

  local out_abs = vim.fs.normalize(vim.fn.fnamemodify(out, ':p'))
  local root_abs = vim.fs.normalize(vim.fn.fnamemodify(root, ':p'))
  if out_abs:sub(1, #root_abs + 1) == root_abs .. '/' then
    die('--out must be outside the source root (' .. root .. ')')
  end

  local content = generate(sources, opts.entry, opts.bin, opts.define or {}, opts.salt)
  local chunk, err = loadstring(content, '@' .. out)
  if not chunk then die('generated bundle has a syntax error: ' .. err) end
  files.write(out, content)
  if opts.bin then
    local ok, chmod_err = vim.uv.fs_chmod(out, 493)
    if not ok then die(('cannot make %s executable: %s'):format(out, tostring(chmod_err))) end
  end
  return { out = out, entry = opts.entry, modules = #sources }
end

--- @class nvim-bundle.build.LinkOptions
--- @field root string
--- @field exclude string[]
--- @field entry? string
--- @field folder string where the registry keeps this package at this commit
--- @field key string what each module's cache key starts with: `<url>@<commit>`
--- @field extern table<string, string> module id -> registry name, for vendored modules built apart

--- @class nvim-bundle.build.Linked
--- @field modules table<string, nvim-bundle.registry.Module> registry name -> module
--- @field entry? string the entry's registry name
--- @field names table<string, string> module id -> registry name, for every module under the root

--- Link the tree under `root` into one registry module per source file, as
--- `fs` storage writes them, instead of one bundle. Each require of another
--- module names that module's registry name, e.g. `require 'dep.util'` becomes
--- `require '__nvim_bundle_registry__.<folder>.dep.util'`. `modules` holds what
--- the entry reaches, or every module without an entry.
--- @param opts nvim-bundle.build.LinkOptions
--- @return nvim-bundle.build.Linked
function M.link(opts)
  local sources = discover(opts.root:gsub('/+$', ''), opts.exclude, opts.entry)
  local paths, names, keys = {}, {}, vim.deepcopy(opts.extern)
  for _, source in ipairs(sources) do
    paths[source.id] = registry.module_path(opts.folder, source.rel)
    names[source.id] = registry.name(paths[source.id], source.id)
    keys[source.id] = names[source.id]
  end
  --- @type nvim-bundle.transform.Build
  local build = {
    keys_by_id = keys,
    define = {},
    link = function(name) return registry.require_text(registry.PLACEHOLDER, name) end,
  }

  local by_id, texts, links = {}, {}, {}
  for _, source in ipairs(sources) do
    by_id[source.id] = source
    texts[source.id], links[source.id] = transform.run(source.src, source.path, build)
  end
  local reached, pending = {}, opts.entry and { opts.entry } or vim.tbl_keys(by_id)
  while #pending > 0 do
    local id = table.remove(pending)
    if by_id[id] and not reached[id] then
      reached[id] = true
      vim.list_extend(pending, vim.tbl_keys(links[id]))
    end
  end

  local modules = {}
  for id in pairs(reached) do
    modules[names[id]] = {
      path = paths[id],
      name = names[id],
      key = opts.key .. ':' .. by_id[id].rel,
      text = texts[id],
    }
  end
  return { modules = modules, entry = opts.entry and names[opts.entry], names = names }
end

return M
