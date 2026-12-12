--- Dependency vendoring: every dependency is a git repository built from
--- source into `lua/<name>/vendor/`, as registry files (`fs` storage, the
--- default) or as one bundle, and the manifest and lock record what was asked
--- for and what it resolved to.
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
--- @field storage? 'fs' the project's storage; nil for a bundle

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
  }
end

--- A project stores every dependency one way, `fs` unless its manifest says
--- `bundle`.
--- @param manifest nvim-bundle.dto.Manifest
--- @return 'fs'?
local function storage(manifest) return manifest.storage ~= 'bundle' and 'fs' or nil end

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
  for _, dep in pairs(deps) do
    dep.storage = storage(manifest)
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
  if not next(settings(dep)) then return dep.repo .. (dep.ref and '@' .. dep.ref or '') end
  return {
    repo = dep.repo,
    ref = dep.ref,
    entry = dep.entry,
    root = dep.root,
    exclude = dep.exclude,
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
--- @field written table<string, true> the `fs` files the lock recorded when the command started

--- A missing lock is valid, as a missing manifest is.
--- @param dir string?
--- @return nvim-bundle.dto.Lock
local function read_lock(dir)
  local path = in_project(dir, LOCK)
  local lock = files.read_json(path) or { lock_version = LOCK_VERSION }
  return dto.check(dto.Lock, lock, path) --[[@as nvim-bundle.dto.Lock]]
end

--- The files that the `fs` dependencies `aliases` hold, as their lock entries
--- record them, relative to the project directory.
--- @param lock nvim-bundle.dto.Lock
--- @param aliases string[]
--- @return table<string, true>
local function locked_files(lock, aliases)
  local found = {}
  for _, alias in ipairs(aliases) do
    local entry = lock.dependencies[alias]
    for path in pairs(entry and entry.files or {}) do
      found[path] = true
    end
  end
  return found
end

--- A project with neither file is valid: `install` creates both.
--- @return nvim-bundle.deps.Project
local function load_project()
  local manifest, lock = read_manifest(), read_lock()
  local written = locked_files(lock, vim.tbl_keys(lock.dependencies))
  return { name = manifest.name, manifest = manifest, lock = lock, written = written }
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

--- The registry of project `name`: the directory that `fs` storage writes
--- into, and the module path its requires start with. It is `vendor/` itself,
--- because every registry file lives in a folder named after its repository,
--- and a shim is a file named after its alias, so neither can take the
--- other's place.
--- @param name string
--- @return string dir, string prefix
local function registry_of(name) return ('lua/%s/vendor'):format(name), name .. '.vendor' end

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
  local lock = read_lock(dir)
  local kept = locked_files(lock, sorted_keys(manifest.dependencies))
  for _, path in ipairs(sorted_keys(locked_files(lock, aliases))) do
    if not kept[path] then paths[#paths + 1] = path end
  end
  return excludes_below(root, dir, paths)
end

--- Every file a project in `dir` vendors, as excludes for a build from
--- `root`: each dependency's vendored file and every `fs` file its lock
--- records. `fs` storage builds those dependencies on their own instead.
--- @param root string
--- @param dir string
--- @param manifest nvim-bundle.dto.Manifest
--- @return string[]
local function vendored_excludes(root, dir, manifest)
  local aliases = sorted_keys(dependencies(manifest))
  if #aliases == 0 then return {} end
  local name = module_name(manifest, dir)
  local paths = vim.tbl_map(function(alias) return vendored_path(name, alias) end, aliases)
  vim.list_extend(paths, sorted_keys(locked_files(read_lock(dir), aliases)))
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
--- @field modules table<string, nvim-bundle.registry.Module> registry name -> module
--- @field main string the registry name the shim returns: the entry, else a table of loaders
--- @field commit string
--- @field alias string
--- @field tree table<string, nvim-bundle.dto.LockedDependency> what it brings, by alias path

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
        modules = vim.tbl_extend('force', modules, sub_built.modules)
        extern[('%s.vendor.%s'):format(module_name(manifest, checkout), name)] = sub_built.main
      end
    end

    local url = canonical_url(dep.url)
    local folder = registry.folder(url, commit)
    local linked = build.link {
      root = root,
      exclude = exclude,
      entry = dep.entry,
      folder = folder,
      key = url .. '@' .. commit,
      extern = extern,
    }
    modules = vim.tbl_extend('force', modules, linked.modules)
    local main = linked.entry
    if not main then
      local path = registry.index_path(folder)
      main = registry.name(path, '@index')
      modules[main] = {
        path = path,
        name = main,
        key = url .. '@' .. commit,
        text = registry.index(linked.names),
      }
    end
    return {
      modules = modules,
      main = main,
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

--- What `fs` storage writes for `built` in project `name`: each file's
--- content, by its path relative to the project, i.e. the shim and every
--- registry file the shim reaches.
--- @param name string
--- @param built nvim-bundle.deps.FsBuild
--- @return table<string, string>
local function fs_layout(name, built)
  local registry_dir, prefix = registry_of(name)
  local contents =
    { [vendored_path(name, built.alias)] = registry.shim(prefix, built.modules[built.main]) }
  local pending = { built.main }
  while #pending > 0 do
    local module = built.modules[table.remove(pending)]
    local file = registry_dir .. '/' .. module.path
    if not contents[file] then
      contents[file] = registry.render(module, prefix)
      vim.list_extend(pending, registry.refs(module.text, registry.PLACEHOLDER))
    end
  end
  return contents
end

--- The sha256 of each file in `contents`, which the lock records.
--- @param contents table<string, string>
--- @return table<string, string>
local function hashes(contents)
  return vim.tbl_map(function(content) return vim.fn.sha256(content) end, contents)
end

--- @param contents table<string, string>
local function write_all(contents)
  for path, content in pairs(contents) do
    files.write(path, content)
  end
end

--- Whether every file an `fs` lock entry records still has its locked hash.
--- @param locked table<string, string> path -> sha256
--- @return boolean
local function fs_intact(locked)
  for path, sha256 in pairs(locked) do
    local content = files.read(path)
    if not content or vim.fn.sha256(content) ~= sha256 then return false end
  end
  return true
end

--- Delete every `fs` file that the lock recorded when the command started
--- and no longer records, then each folder that this leaves empty. Only files
--- that install wrote are considered, so a hand-written module in `vendor/`
--- is never deleted.
--- @param project nvim-bundle.deps.Project
local function collect_garbage(project)
  local kept = locked_files(project.lock, vim.tbl_keys(project.lock.dependencies))
  local vendor_dir = registry_of(project_name(project))
  for _, path in ipairs(sorted_keys(project.written)) do
    if not kept[path] then
      os.remove(path)
      local folder = vim.fs.dirname(path)
      while folder ~= vendor_dir and vim.uv.fs_rmdir(folder) do
        folder = vim.fs.dirname(folder)
      end
    end
  end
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
  local commit, sha256, fs_files, tree
  if dep.storage == 'fs' then
    local built = build_fs(dep, resolved.kind, resolved.ref, alias)
    local contents = fs_layout(name, built)
    alias, commit, tree, fs_files = built.alias, built.commit, built.tree, hashes(contents)
    write = function() write_all(contents) end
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
    files = fs_files,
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
  if entry.files then
    local contents = fs_layout(name, build_fs(dep, 'rev', entry.commit, alias))
    if not vim.deep_equal(hashes(contents), entry.files) then
      die(('%s at %s no longer matches its locked files%s'):format(dep.repo, entry.commit, why))
    end
    write_all(contents)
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

--- @param spec string `repo[@ref]`
--- @param opts nvim-bundle.deps.InstallOptions
--- @return string alias, string path
function M.install(spec, opts)
  local project = load_project()
  local dep = parse(spec)
  dep.entry, dep.root, dep.exclude, dep.dev = opts.entry, opts.root, opts.exclude, opts.dev
  dep.storage = storage(project.manifest)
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
  if entry.files then return fs_intact(entry.files) end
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
