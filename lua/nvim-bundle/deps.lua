--- Dependency vendoring: every dependency is a git repository built from
--- source into one bundle under `lua/<name>/vendor/`, and the manifest and
--- lock record what was asked for and what it resolved to.
local build = require 'nvim-bundle.build'
local dto = require 'nvim-bundle.dto'
local files = require 'nvim-bundle.files'
local git = require 'nvim-bundle.git'
local registry = require 'nvim-bundle.registry'
local version = require 'nvim-bundle.version'

local M = {}

local MANIFEST = 'nvim-bundle.json'
local LOCK = 'nvim-bundle.lock.json'
local LOCK_VERSION = 1

-- A diagnostic inside a vendored file cannot be fixed in the consuming
-- project: the file is generated, and `install` would overwrite an edit. So
-- every vendored file silences its own diagnostics. Code that calls into it is
-- still checked against its types, which the comment does not hide.
local VENDORED_HEADER = '---@diagnostic disable\n'

--- @param msg string
--- @return never
local function die(msg) error('nvim-bundle: ' .. msg, 0) end

--- One manifest entry, with the string form split into its repo and ref.
--- @class nvim-bundle.deps.Dependency: nvim-bundle.dto.BuildSettings
--- @field repo string as written: a git URL or `owner/repo`
--- @field url string what git clones
--- @field ref? string a tag, branch, or commit; nil until the newest tag is chosen
--- @field kind? nvim-bundle.dto.RefKind what `ref` names, once resolved
--- @field dev? boolean listed under `dev_dependencies`
--- @field storage? nvim-bundle.dto.Storage nil for a bundle

--- A dependency whose ref and kind are known, which is what building and
--- comparing need.
--- @class nvim-bundle.deps.Resolved: nvim-bundle.deps.Dependency
--- @field ref string
--- @field kind nvim-bundle.dto.RefKind

--- `owner/repo` is shorthand for its GitHub URL; anything else is a location
--- git understands, so it is cloned as written.
--- @param repo string
--- @return string
local function clone_url(repo)
  if repo:match '^[%w_.-]+/[%w_.-]+$' then return 'https://github.com/' .. repo end
  return repo
end

--- One spelling of a repo URL, which names a dependency's package, so two
--- consumers that write the same repo differently still share its modules.
--- For example, `HTTPS://GitHub.com/me/dep.nvim.git/` becomes
--- `https://github.com/me/dep.nvim`. A `file://` path is kept as written,
--- because its case can matter.
--- @param url string
--- @return string
local function canonical_url(url)
  local scheme, host, path = url:match '^(%a[%w+.-]*://)([^/]*)(.*)$'
  if scheme and host and path and scheme:lower() ~= 'file://' then
    url = scheme:lower() .. host:lower() .. path
  end
  return (url:gsub('/+$', ''):gsub('%.git$', ''))
end

--- @param entry nvim-bundle.dto.ManifestDependency
--- @return nvim-bundle.deps.Dependency
local function parse(entry)
  if type(entry) == 'string' then
    -- The ref is an `@` in the last path segment only, because an earlier `@`
    -- belongs to the location (for example `git@host:me/dep.nvim`).
    local segment = entry:match '[^/]*$' or ''
    local name, ref = segment:match '^(.-)@([^@]+)$'
    local repo = name and entry:sub(1, #entry - #segment) .. name or entry
    return { repo = repo, url = clone_url(repo), ref = ref }
  end
  return {
    repo = entry.repo,
    url = clone_url(entry.repo),
    ref = entry.ref,
    entry = entry.entry,
    root = entry.root,
    exclude = entry.exclude,
    storage = entry.storage ~= 'bundle' and entry.storage or nil,
  }
end

--- Both manifest sections as one table, because every command treats a dev
--- dependency like any other; only a build of the project tells them apart.
--- @param manifest nvim-bundle.dto.Manifest
--- @return table<string, nvim-bundle.deps.Dependency>
local function dependencies(manifest)
  local deps = {}
  for alias, entry in pairs(manifest.dependencies) do
    deps[alias] = parse(entry)
  end
  for alias, entry in pairs(manifest.dev_dependencies) do
    deps[alias] = parse(entry)
    deps[alias].dev = true
  end
  return deps
end

--- Record `entry` in the section `dev` names. An alias lives in exactly one
--- section, so this also clears it from the other, and a nil entry clears both.
--- @param manifest nvim-bundle.dto.Manifest
--- @param alias string
--- @param entry nvim-bundle.dto.ManifestDependency?
--- @param dev boolean?
local function record(manifest, alias, entry, dev)
  manifest.dependencies[alias] = not dev and entry or nil
  manifest.dev_dependencies[alias] = dev and entry or nil
end

--- @param dep nvim-bundle.deps.Dependency | nvim-bundle.dto.LockEntry
--- @return nvim-bundle.dto.BuildSettings
local function settings(dep) return { entry = dep.entry, root = dep.root, exclude = dep.exclude } end

--- @param dep nvim-bundle.deps.Dependency
--- @return nvim-bundle.dto.ManifestDependency
local function manifest_entry(dep)
  if not next(settings(dep)) and not dep.storage then
    return dep.repo .. (dep.ref and '@' .. dep.ref or '')
  end
  return {
    repo = dep.repo,
    ref = dep.ref,
    entry = dep.entry,
    root = dep.root,
    exclude = dep.exclude,
    storage = dep.storage,
  }
end

--- A lock entry still describes a dependency when it records the same source,
--- ref, build settings, and storage. A dependency with no ref pins nothing
--- yet, so it never matches.
--- @param dep nvim-bundle.deps.Dependency
--- @param entry nvim-bundle.dto.LockEntry
--- @return boolean
local function locked(dep, entry)
  return dep.ref ~= nil
    and entry.source == dep.url
    and entry.ref == dep.ref
    and entry.storage == dep.storage
    and vim.deep_equal(settings(entry), settings(dep))
end

--- Fill in what `dep.ref` names. A locked dependency takes its kind from the
--- lock, so only a new or changed ref asks the remote, and a dependency with
--- no ref gets the newest stable tag.
--- @param dep nvim-bundle.deps.Dependency
--- @param entry nvim-bundle.dto.LockEntry? the lock entry
--- @return nvim-bundle.deps.Resolved
local function resolve(dep, entry)
  if dep.kind then
    return dep --[[@as nvim-bundle.deps.Resolved]]
  end
  if entry and locked(dep, entry) then
    dep.kind = entry.kind
  elseif dep.ref then
    dep.kind = git.ref_kind(dep.url, dep.ref)
  else
    dep.ref, dep.kind = git.latest_tag(dep.url), 'tag'
  end
  return dep --[[@as nvim-bundle.deps.Resolved]]
end

--- Commands walk dependencies in sorted order, so their output and the order
--- of their writes never depend on table iteration.
--- @param t table<string, any>
--- @return string[]
local function sorted_keys(t)
  local keys = vim.tbl_keys(t)
  table.sort(keys)
  return keys
end

--- A project's files are in `dir`, or in the cwd when `dir` is nil, so that
--- messages about the cwd's project name its files as the user sees them.
--- @param dir string?
--- @param file string
--- @return string
local function in_project(dir, file) return dir and dir .. '/' .. file or file end

--- A missing manifest is valid: `install` creates one. The absent value still
--- goes through the schema, so its defaults come from one place.
--- @param dir string?
--- @return nvim-bundle.dto.Manifest
local function read_manifest(dir)
  local path = in_project(dir, MANIFEST)
  return dto.check(dto.Manifest, files.read_json(path) or {}, path) --[[@as nvim-bundle.dto.Manifest]]
end

--- The project's module root is `lua/<name>/`: the manifest's `name`, else the
--- one package under `lua/`.
--- @param manifest nvim-bundle.dto.Manifest
--- @param dir string?
--- @return string
local function module_name(manifest, dir)
  local hint = ('add "name" to %s'):format(in_project(dir, MANIFEST))
  return manifest.name or build.package_name(in_project(dir, 'lua'), hint)
end

--- The package name the cwd's project declares, which every module of a build
--- of that project belongs to. A source root outside the project is another
--- project's code, so it gets nil, as does a manifest that names none.
--- @param root string the build's source root
--- @return string?
function M.manifest_name(root)
  local project = vim.fn.fnamemodify('.', ':p')
  if not vim.startswith(vim.fn.fnamemodify(root, ':p'), project) then return nil end
  return read_manifest().name
end

--- @class nvim-bundle.deps.Project
--- @field name? string inferred on first use, so commands that fail early never need it
--- @field manifest nvim-bundle.dto.Manifest
--- @field lock nvim-bundle.dto.Lock

--- A missing lock is valid, as a missing manifest is.
--- @param dir string?
--- @return nvim-bundle.dto.Lock
local function read_lock(dir)
  local path = in_project(dir, LOCK)
  local lock = files.read_json(path) or { lock_version = LOCK_VERSION }
  return dto.check(dto.Lock, lock, path) --[[@as nvim-bundle.dto.Lock]]
end

--- A project with neither file is valid: `install` creates both.
--- @return nvim-bundle.deps.Project
local function load_project()
  local manifest = read_manifest()
  return { name = manifest.name, manifest = manifest, lock = read_lock() }
end

--- @param project nvim-bundle.deps.Project
--- @return string
local function project_name(project)
  project.name = project.name or module_name(project.manifest)
  return project.name
end

--- @param project nvim-bundle.deps.Project
local function save_project(project)
  project.manifest.name = project_name(project)
  project.lock.lock_version = LOCK_VERSION
  -- Most projects have no dev dependencies, so their manifest keeps no empty
  -- section for them.
  local manifest = vim.deepcopy(project.manifest)
  if not next(manifest.dev_dependencies) then manifest.dev_dependencies = nil end
  files.write_json(MANIFEST, manifest)
  files.write_json(LOCK, project.lock)
end

--- Where a project with module root `name` vendors `alias`, relative to the
--- project directory.
--- @param name string
--- @param alias string
--- @return string
local function vendored_path(name, alias) return ('lua/%s/vendor/%s.lua'):format(name, alias) end

--- The registry of project `name`: the directory that `fs` storage writes,
--- and the module path its requires start with.
--- @param name string
--- @return string dir, string prefix
local function registry_of(name)
  return ('lua/%s/vendor/__registry'):format(name), name .. '.vendor.__registry'
end

--- The registry files that the shims of `aliases` reach, by hash, each parsed,
--- or false when it is missing or is not a registry file.
--- @param dir string? the project directory
--- @param name string
--- @param aliases string[]
--- @return table<string, nvim-bundle.registry.File|false>
local function reachable(dir, name, aliases)
  local registry_dir, prefix = registry_of(name)
  local found, pending = {}, {}
  for _, alias in ipairs(aliases) do
    local shim = files.read(in_project(dir, vendored_path(name, alias)))
    if shim then vim.list_extend(pending, registry.refs(shim, prefix)) end
  end
  while #pending > 0 do
    local hash = table.remove(pending)
    if found[hash] == nil then
      local content = files.read(in_project(dir, ('%s/%s.lua'):format(registry_dir, hash)))
      local parsed = content and registry.parse(content)
      found[hash] = parsed or false
      if parsed then vim.list_extend(pending, registry.refs(parsed.body, prefix)) end
    end
  end
  return found
end

--- The excludes that leave `paths`, relative to `dir`, out of a build from
--- `root`. An exclude is matched against the path below the root, and a file
--- outside the root is never bundled, so only the paths under `root` need one.
--- @param root string
--- @param dir string?
--- @param paths string[]
--- @return string[]
local function excludes_below(root, dir, paths)
  local below = vim.fn.fnamemodify(root, ':p')
  local excludes = {}
  for _, path in ipairs(paths) do
    local file = vim.fn.fnamemodify(in_project(dir, path), ':p')
    if vim.startswith(file, below) then excludes[#excludes + 1] = file:sub(#below + 1) end
  end
  return excludes
end

--- A project vendors its dev dependencies only for developing it, so no build
--- of the project includes them. This returns them as excludes for a build of
--- the project in `dir` (the cwd when nil) from `root`: each dev dependency's
--- vendored file, and the registry files that only dev dependencies reach.
--- @param root string the build's source root
--- @param dir string? the project directory, which holds its manifest
--- @return string[]
function M.dev_excludes(root, dir)
  local manifest = read_manifest(dir)
  local aliases = sorted_keys(manifest.dev_dependencies)
  -- Returning before the name is inferred keeps a project without dev
  -- dependencies buildable when its name is ambiguous.
  if #aliases == 0 then return {} end

  local name = module_name(manifest, dir)
  local paths = vim.tbl_map(function(alias) return vendored_path(name, alias) end, aliases)
  local dev, runtime = {}, {}
  for _, alias in ipairs(sorted_keys(dependencies(manifest))) do
    local dep = dependencies(manifest)[alias]
    if dep.storage == 'fs' then table.insert(dep.dev and dev or runtime, alias) end
  end
  if #dev > 0 then
    local registry_dir = registry_of(name)
    local kept = reachable(dir, name, runtime)
    for _, hash in ipairs(sorted_keys(reachable(dir, name, dev))) do
      if kept[hash] == nil then paths[#paths + 1] = ('%s/%s.lua'):format(registry_dir, hash) end
    end
  end
  return excludes_below(root, dir, paths)
end

--- Every file a project in `dir` vendors, as excludes for a build from
--- `root`: each dependency's vendored file and its whole registry. `fs`
--- storage builds those dependencies on their own instead.
--- @param root string
--- @param dir string
--- @param manifest nvim-bundle.dto.Manifest
--- @return string[]
local function vendored_excludes(root, dir, manifest)
  local aliases = sorted_keys(dependencies(manifest))
  if #aliases == 0 then return {} end
  local name = module_name(manifest, dir)
  local paths = vim.tbl_map(function(alias) return vendored_path(name, alias) end, aliases)
  local registry_dir = registry_of(name)
  for _, file in ipairs(vim.fn.glob(in_project(dir, registry_dir) .. '/*.lua', false, true)) do
    paths[#paths + 1] = registry_dir .. '/' .. vim.fs.basename(file)
  end
  return excludes_below(root, dir, paths)
end

--- Record `node` under `alias` in `tree`, and the tree below it under paths
--- that start with `alias`, e.g. `inner/leaf` for `leaf` below `inner`.
--- @param tree table<string, nvim-bundle.dto.LockedDependency>
--- @param alias string
--- @param node nvim-bundle.dto.LockedDependency|nvim-bundle.dto.LockEntry
--- @param below table<string, nvim-bundle.dto.LockedDependency>?
local function add_subtree(tree, alias, node, below)
  tree[alias] =
    { source = node.source, ref = node.ref, commit = node.commit, storage = node.storage }
  for path, sub in pairs(below or {}) do
    tree[alias .. '/' .. path] = sub
  end
end

--- Check out `ref` and build it exactly as `nvim-bundle build` would in that
--- checkout, with the consumer's settings as its arguments. Of the
--- dependency's own `nvim-bundle.json`, only its dev dependencies are read for
--- the build, so any Lua repository can be vendored; its runtime dependencies
--- and their lock entries are read only to record what the bundle holds.
--- Returns the vendored file's content, the alias (`alias`, else the entry's
--- package, else the root's one package), the commit that was built, and the
--- dependencies it brings, by alias path.
--- @param dep nvim-bundle.deps.Dependency
--- @param kind nvim-bundle.dto.RefKind
--- @param ref string
--- @param alias string?
--- @return string content, string alias, string commit, table<string, nvim-bundle.dto.LockedDependency> tree
local function build_from_source(dep, kind, ref, alias)
  local checkout = vim.fn.tempname()
  local out = checkout .. '.bundle.lua'
  -- The checkout and output are removed whether or not the build succeeds.
  local ok, built = pcall(function()
    local commit = git.checkout(dep.url, kind, ref, checkout)
    local root = checkout .. '/' .. (dep.root or build.DEFAULT_ROOT)
    local exclude = vim.list_extend(M.dev_excludes(root, checkout), dep.exclude or {})
    local tree = {}
    if files.read(in_project(checkout, MANIFEST)) then
      local lock = read_lock(checkout)
      for _, name in ipairs(sorted_keys(read_manifest(checkout).dependencies)) do
        local entry = lock.dependencies[name]
        if entry then add_subtree(tree, name, entry, entry.dependencies) end
      end
    end
    build.build {
      entry = dep.entry,
      root = root,
      exclude = exclude,
      out = out,
      salt = canonical_url(dep.url),
    }
    local name = alias
      or dep.entry and dep.entry:match '^[^.]+'
      or build.package_name(root, 'pass an entry or --as')
    -- build either wrote `out` or raised, so the file is there to read.
    local bundle = files.read(out) --[[@as string]]
    return { content = VENDORED_HEADER .. bundle, alias = name, commit = commit, tree = tree }
  end)
  vim.fn.delete(checkout, 'rf')
  vim.fn.delete(out)
  if not ok then error(built, 0) end
  return built.content, built.alias, built.commit, built.tree
end

--- @class nvim-bundle.deps.FsBuild
--- @field modules table<string, nvim-bundle.registry.Module> hash -> module
--- @field entry? string the entry's hash
--- @field ids table<string, string> module id -> hash, for a shim without an entry
--- @field salt string the dependency's package
--- @field commit string
--- @field alias string
--- @field tree table<string, nvim-bundle.dto.LockedDependency> what it brings, by alias path

--- Add `module` to `modules`, merging the filenames of a module already there,
--- because identical files of one package share one module.
--- @param modules table<string, nvim-bundle.registry.Module>
--- @param module nvim-bundle.registry.Module
local function merge_module(modules, module)
  local known = modules[module.hash]
  if not known then
    modules[module.hash] = vim.deepcopy(module)
    return
  end
  local names = {}
  for _, filename in ipairs(vim.list_extend(vim.deepcopy(known.filenames), module.filenames)) do
    names[filename] = true
  end
  known.filenames = sorted_keys(names)
end

--- The hash that a dependent's `require '<name>.vendor.<alias>'` links to: the
--- entry, or, for a dependency without one, a module holding its table of
--- loaders, which this adds to `modules`.
--- @param built nvim-bundle.deps.FsBuild
--- @param modules table<string, nvim-bundle.registry.Module>
--- @return string
local function stand_in(built, modules)
  if built.entry then return built.entry end
  local text = registry.shim(registry.PLACEHOLDER, nil, built.ids)
  local hash = registry.hash(built.salt, 'library', text)
  merge_module(modules, { hash = hash, salt = built.salt, filenames = {}, text = text })
  return hash
end

--- Check out `ref` and link it into the modules that `fs` storage writes. A
--- dependency's own `nvim-bundle.json` is authoritative for what it vendors:
--- each of its runtime dependencies is built from source at the commit its
--- lock records, also as `fs`, and its vendored copies are left out of its
--- build. Its `require '<name>.vendor.<alias>'` then links to the modules
--- just built, so a library vendored by two dependencies is one set of
--- modules. A dependency without a manifest is linked from its files as they
--- are.
--- @param dep nvim-bundle.deps.Dependency
--- @param kind nvim-bundle.dto.RefKind
--- @param ref string
--- @param alias string?
--- @return nvim-bundle.deps.FsBuild
local function build_fs(dep, kind, ref, alias)
  local checkout = vim.fn.tempname()
  -- The checkout is removed whether or not the build succeeds.
  local ok, built = pcall(function()
    local commit = git.checkout(dep.url, kind, ref, checkout)
    local root = checkout .. '/' .. (dep.root or build.DEFAULT_ROOT)
    local modules, extern, tree = {}, {}, {}
    local exclude = vim.deepcopy(dep.exclude or {})
    if files.read(in_project(checkout, MANIFEST)) then
      local manifest, lock = read_manifest(checkout), read_lock(checkout)
      vim.list_extend(exclude, vendored_excludes(root, checkout, manifest))
      for _, name in ipairs(sorted_keys(manifest.dependencies)) do
        local sub = parse(manifest.dependencies[name])
        local locked_entry = lock.dependencies[name]
        local sub_built, sub_ref
        if locked_entry then
          sub_built, sub_ref = build_fs(sub, 'rev', locked_entry.commit, name), locked_entry.ref
        else
          local resolved = resolve(sub)
          sub_built, sub_ref = build_fs(sub, resolved.kind, resolved.ref, name), resolved.ref
        end
        local node = { source = sub.url, ref = sub_ref, commit = sub_built.commit, storage = 'fs' }
        add_subtree(tree, name, node, sub_built.tree)
        for _, module in pairs(sub_built.modules) do
          merge_module(modules, module)
        end
        local project = module_name(manifest, checkout)
        extern[('%s.vendor.%s'):format(project, name)] = stand_in(sub_built, modules)
      end
    end

    local salt = canonical_url(dep.url)
    local linked = build.link {
      root = root,
      exclude = exclude,
      entry = dep.entry,
      salt = salt,
      extern = extern,
      filename_prefix = (dep.root or build.DEFAULT_ROOT) .. '/',
    }
    for _, module in pairs(linked.modules) do
      merge_module(modules, module)
    end
    return {
      modules = modules,
      entry = linked.entry,
      ids = linked.ids,
      salt = salt,
      commit = commit,
      tree = tree,
      alias = alias
        or dep.entry and dep.entry:match '^[^.]+'
        or build.package_name(root, 'pass an entry or --as'),
    }
  end)
  vim.fn.delete(checkout, 'rf')
  if not ok then error(built, 0) end
  return built
end

--- What `fs` storage writes for `built` in project `name`: the shim, the
--- modules the shim reaches, and the hash the lock records for the shim.
--- @param name string
--- @param built nvim-bundle.deps.FsBuild
--- @return string shim, nvim-bundle.registry.Module[] modules, string root_hash
local function fs_layout(name, built)
  local _, prefix = registry_of(name)
  local shim = registry.shim(prefix, built.entry, not built.entry and built.ids or nil)
  local reached, seen = {}, {}
  local pending = registry.refs(shim, prefix)
  while #pending > 0 do
    local hash = table.remove(pending)
    if not seen[hash] then
      seen[hash] = true
      local module = built.modules[hash]
      reached[#reached + 1] = module
      vim.list_extend(pending, registry.refs(module.text, registry.PLACEHOLDER))
    end
  end
  return shim, reached, registry.root(built.salt, shim, prefix)
end

--- Write the shim and every registry file it reaches. A registry file another
--- dependency already wrote keeps the filenames it records, so the file lists
--- every source that produced it.
--- @param name string
--- @param path string the shim
--- @param shim string
--- @param modules nvim-bundle.registry.Module[]
local function write_fs(name, path, shim, modules)
  local registry_dir, prefix = registry_of(name)
  for _, module in ipairs(modules) do
    local file = ('%s/%s.lua'):format(registry_dir, module.hash)
    local existing = files.read(file)
    local parsed = existing and registry.parse(existing)
    local merged = { [module.hash] = module }
    if parsed then
      local written = vim.deepcopy(module)
      written.filenames = parsed.filenames
      merge_module(merged, written)
    end
    files.write(file, registry.render(merged[module.hash], prefix))
  end
  files.write(path, shim)
end

--- Whether the files of `fs` dependency `alias` match its lock entry: its shim
--- hashes to the locked root, and every registry file it reaches has the name
--- its content hashes to.
--- @param name string
--- @param alias string
--- @param entry nvim-bundle.dto.LockEntry
--- @return boolean
local function fs_intact(name, alias, entry)
  local _, prefix = registry_of(name)
  local shim = files.read(vendored_path(name, alias))
  if not shim or registry.root(canonical_url(entry.source), shim, prefix) ~= entry.root_hash then
    return false
  end
  local parsed = {}
  for hash, file in pairs(reachable(nil, name, { alias })) do
    if not file then return false end
    parsed[hash] = file
  end
  return registry.verify(parsed, prefix)
end

--- Delete every registry file that no `fs` dependency in the lock reaches, and
--- the registry directory once it is empty. Only files named like a hash are
--- considered, so nothing else that lives there is touched.
--- @param project nvim-bundle.deps.Project
local function collect_garbage(project)
  local name = project_name(project)
  local registry_dir = registry_of(name)
  local present = vim.fn.glob(registry_dir .. '/*.lua', false, true)
  if #present == 0 then return end
  local aliases = vim.tbl_filter(
    function(alias) return project.lock.dependencies[alias].storage == 'fs' end,
    sorted_keys(project.lock.dependencies)
  )
  local kept = reachable(nil, name, aliases)
  for _, file in ipairs(present) do
    local hash = vim.fs.basename(file):match '^(%x+)%.lua$'
    if hash and kept[hash] == nil then os.remove(file) end
  end
  if #vim.fn.glob(registry_dir .. '/*', false, true) == 0 then vim.fn.delete(registry_dir, 'd') end
end

--- Resolve and build `dep`, and record the result in both files. A file the
--- lock does not know was not vendored by install, so it is only replaced
--- under `force`.
--- @param project nvim-bundle.deps.Project
--- @param dep nvim-bundle.deps.Dependency
--- @param alias string? overrides the package name as the file name
--- @param force boolean?
--- @return string alias, string path
local function add(project, dep, alias, force)
  local resolved = resolve(dep, alias and project.lock.dependencies[alias])
  local name = project_name(project)
  --- @type fun(path: string)
  local write
  local commit, sha256, root_hash, tree
  if dep.storage == 'fs' then
    local built = build_fs(dep, resolved.kind, resolved.ref, alias)
    local shim, modules
    shim, modules, root_hash = fs_layout(name, built)
    alias, commit, tree = built.alias, built.commit, built.tree
    write = function(path) write_fs(name, path, shim, modules) end
  else
    local content
    content, alias, commit, tree = build_from_source(dep, resolved.kind, resolved.ref, alias)
    sha256 = vim.fn.sha256(content)
    write = function(path) files.write(path, content) end
  end

  local path = vendored_path(name, alias)
  if not force and not project.lock.dependencies[alias] and files.read(path) then
    die(('%s exists but is not in the lock; move it, pass --as, or pass --force'):format(path))
  end
  write(path)

  record(project.manifest, alias, manifest_entry(dep), dep.dev)
  project.lock.dependencies[alias] = {
    source = dep.url,
    ref = resolved.ref,
    kind = resolved.kind,
    commit = commit,
    built_with = version,
    storage = dep.storage,
    sha256 = sha256,
    root_hash = root_hash,
    dependencies = next(tree) and tree or nil,
    entry = dep.entry,
    root = dep.root,
    exclude = dep.exclude,
  }
  return alias, path
end

--- Rebuild the locked commit, not the ref, so a moved tag or an advanced
--- branch cannot change what is restored. The bytes only match under the
--- nvim-bundle version that built them, so a mismatch names both versions.
--- @param dep nvim-bundle.deps.Dependency
--- @param alias string
--- @param entry nvim-bundle.dto.LockEntry
--- @param path string
--- @param name string the project's module root
local function restore(dep, alias, entry, path, name)
  local why = ''
  if entry.built_with ~= version then
    why = (' (locked with nvim-bundle %s, rebuilt with %s)'):format(entry.built_with, version)
  end
  if entry.storage == 'fs' then
    local shim, modules, root_hash = fs_layout(name, build_fs(dep, 'rev', entry.commit, alias))
    if root_hash ~= entry.root_hash then
      die(('%s at %s no longer matches its locked root_hash%s'):format(dep.repo, entry.commit, why))
    end
    write_fs(name, path, shim, modules)
    return
  end
  local content = build_from_source(dep, 'rev', entry.commit, alias)
  if vim.fn.sha256(content) ~= entry.sha256 then
    die(('%s at %s no longer matches its locked sha256%s'):format(dep.repo, entry.commit, why))
  end
  files.write(path, content)
end

--- @class nvim-bundle.deps.InstallOptions: nvim-bundle.dto.BuildSettings
--- @field as? string overrides the package name as the file name
--- @field force? boolean overwrite a file that install did not create
--- @field dev? boolean record it under `dev_dependencies`
--- @field storage? nvim-bundle.dto.Storage nil for a bundle

--- @param spec string `repo[@ref]`
--- @param opts nvim-bundle.deps.InstallOptions
--- @return string alias, string path
function M.install(spec, opts)
  local project = load_project()
  local dep = parse(spec)
  dep.entry, dep.root, dep.exclude, dep.dev = opts.entry, opts.root, opts.exclude, opts.dev
  dep.storage = opts.storage ~= 'bundle' and opts.storage or nil
  local alias, path = add(project, dep, opts.as, opts.force)
  collect_garbage(project)
  save_project(project)
  return alias, path
end

--- @param alias string
function M.remove(alias)
  local project = load_project()
  if not dependencies(project.manifest)[alias] then die(alias .. ' is not a dependency') end
  os.remove(vendored_path(project_name(project), alias))
  record(project.manifest, alias, nil)
  project.lock.dependencies[alias] = nil
  collect_garbage(project)
  save_project(project)
end

--- @param commit string?
--- @return string
local function short(commit) return commit and commit:sub(1, 7) or '(unlocked)' end

--- Where `update` would move a resolved dependency, or nil when it is current
--- or a rev. A tag moves to the newest stable tag, and a branch to its remote
--- head, compared with the locked commit.
--- @param dep nvim-bundle.deps.Resolved
--- @param entry nvim-bundle.dto.LockEntry? the lock entry
--- @return { from: string, to: string, ref: string }?
local function newer(dep, entry)
  if dep.kind == 'rev' then return nil end
  if dep.kind == 'branch' then
    local head = git.branch_head(dep.url, dep.ref)
    local commit = entry and entry.commit
    if head == commit then return nil end
    return { from = short(commit), to = short(head), ref = dep.ref }
  end
  local newest = git.latest_tag(dep.url)
  if newest == dep.ref then return nil end
  return { from = dep.ref, to = newest, ref = newest }
end

--- Move each dependency, or only `alias`, where `newer` says. Returns one line
--- per change.
--- @param alias string?
--- @return string[]
function M.update(alias)
  local project = load_project()
  local deps = dependencies(project.manifest)
  if alias and not deps[alias] then die(alias .. ' is not a dependency') end

  local changes = {}
  for _, name in ipairs(alias and { alias } or sorted_keys(deps)) do
    local entry = project.lock.dependencies[name]
    local dep = resolve(deps[name], entry)
    local move = newer(dep, entry)
    if move then
      dep.ref = move.ref
      add(project, dep, name)
      changes[#changes + 1] = ('updated %s %s -> %s'):format(name, move.from, move.to)
    end
  end

  collect_garbage(project)
  save_project(project)
  return changes
end

--- Report each dependency that `update` would move, and each rev, without
--- changing any file.
--- @return string[]
function M.outdated()
  local project = load_project()
  local deps = dependencies(project.manifest)
  local lines = {}
  for _, alias in ipairs(sorted_keys(deps)) do
    local entry = project.lock.dependencies[alias]
    local dep = resolve(deps[alias], entry)
    local move = newer(dep, entry)
    if dep.kind == 'rev' then
      lines[#lines + 1] = ('%s is pinned to %s'):format(alias, short(dep.ref))
    elseif move then
      lines[#lines + 1] = ('%s %s -> %s'):format(alias, move.from, move.to)
    end
  end
  return lines
end

--- The tree of vendored dependencies, read from the lock alone, one line per
--- dependency, as `npm ls` prints it. A dependency whose files another one
--- already holds is labeled `deduped`, and its children are not repeated.
--- Only `fs` storage shares files, and only when every dependency above it is
--- `fs` as well, because a bundle carries its own copy of what it vendors.
--- @return string[]
function M.ls()
  local project = load_project()
  local lines = { project_name(project) }
  local seen = {}

  --- @param nodes table<string, nvim-bundle.dto.LockedDependency> alias path -> dependency
  --- @param path string the parent's alias path, or '' for the project
  --- @param indent string
  --- @param shared boolean whether the parent's files are the project's own
  local function print_level(nodes, path, indent, shared)
    local aliases = {}
    for key in pairs(nodes) do
      local alias = key:sub(#path + 1)
      if vim.startswith(key, path) and not alias:find '/' then aliases[#aliases + 1] = alias end
    end
    table.sort(aliases)
    for i, alias in ipairs(aliases) do
      local node = nodes[path .. alias]
      local last = i == #aliases
      local key = canonical_url(node.source) .. '@' .. node.commit
      local fs = shared and node.storage == 'fs'
      local deduped = fs and seen[key]
      if fs then seen[key] = true end
      lines[#lines + 1] = ('%s%s %s@%s%s'):format(
        indent,
        last and '└──' or '├──',
        alias,
        node.ref,
        deduped and ' deduped' or ''
      )
      if not deduped then
        print_level(nodes, path .. alias .. '/', indent .. (last and '    ' or '│   '), fs)
      end
    end
  end

  local nodes = {}
  for alias, entry in pairs(project.lock.dependencies) do
    add_subtree(nodes, alias, entry, entry.dependencies)
  end
  print_level(nodes, '', '', true)
  return lines
end

--- @alias nvim-bundle.deps.SyncAction 'resolve' | 'restore' | 'remove'

--- Whether the vendored files of `alias` still match its lock entry.
--- @param name string
--- @param alias string
--- @param entry nvim-bundle.dto.LockEntry
--- @return boolean
local function intact(name, alias, entry)
  if entry.storage == 'fs' then return fs_intact(name, alias, entry) end
  local current = files.read(vendored_path(name, alias))
  return current ~= nil and vim.fn.sha256(current) == entry.sha256
end

--- Decide what each dependency needs before touching anything, so a frozen
--- run can report the whole plan and leave every file as it was.
--- @param project nvim-bundle.deps.Project
--- @param deps table<string, nvim-bundle.deps.Dependency> both manifest sections
--- @return { action: nvim-bundle.deps.SyncAction, alias: string }[]
local function plan_sync(project, deps)
  local plan = {}
  for _, alias in ipairs(sorted_keys(deps)) do
    local entry = project.lock.dependencies[alias]
    if not entry or not locked(deps[alias], entry) then
      plan[#plan + 1] = { action = 'resolve', alias = alias }
    elseif not intact(project_name(project), alias, entry) then
      plan[#plan + 1] = { action = 'restore', alias = alias }
    end
  end

  -- Only files the lock knows were vendored by install, so a hand-written
  -- module that happens to live in `vendor/` is never deleted.
  for _, alias in ipairs(sorted_keys(project.lock.dependencies)) do
    if not deps[alias] then plan[#plan + 1] = { action = 'remove', alias = alias } end
  end
  return plan
end

--- @class nvim-bundle.deps.SyncOptions
--- @field frozen? boolean fail instead of changing anything

--- Make `vendor/` match the manifest, using the lock wherever it still
--- applies. Returns one line per dependency that changed.
--- @param opts nvim-bundle.deps.SyncOptions?
--- @return string[]
function M.sync(opts)
  local project = load_project()
  local deps = dependencies(project.manifest)
  local plan = plan_sync(project, deps)
  if opts and opts.frozen and #plan > 0 then
    local would = vim.tbl_map(
      function(step) return ('would %s %s'):format(step.action, step.alias) end,
      plan
    )
    die('install --frozen: ' .. table.concat(would, ', '))
  end

  local done = { resolve = 'resolved', restore = 'restored', remove = 'removed' }
  local changes = {}
  for _, step in ipairs(plan) do
    local alias = step.alias
    local path = vendored_path(project_name(project), alias)
    if step.action == 'remove' then
      os.remove(path)
      project.lock.dependencies[alias] = nil
    else
      local dep = deps[alias]
      if step.action == 'resolve' then
        add(project, dep, alias)
      else
        restore(dep, alias, project.lock.dependencies[alias], path, project_name(project))
      end
    end
    changes[#changes + 1] = done[step.action] .. ' ' .. alias
  end

  collect_garbage(project)
  save_project(project)
  return changes
end

return M
