local Test = require 'nvim-bundle.vendor.test'
local h = require 'spec.helpers'
local describe, it, after_each = Test.describe, Test.it, Test.after_each
local assert = Test.assert

local fixture = h.fixture
local slurp = h.slurp
local cli = h.cli
local read_json = h.read_json
local remote = h.remote
local install = h.install
local main_guarded = h.main_guarded
local load_bundle = h.load_bundle
local run_ok = h.run_ok

after_each(h.remove_created)

--- Run `lua` in a child Neovim whose runtimepath starts with `project`, as a
--- plugin's would, and return what it writes to stdout.
--- @param project string
--- @param lua string
--- @return string
local function run_in(project, lua)
  local script = project .. '-out/run.lua'
  vim.fn.mkdir(project .. '-out', 'p')
  local f = assert(io.open(script, 'wb'))
  f:write(lua)
  f:close()
  local cmd = { 'nvim', '--clean', '--cmd', 'set rtp^=' .. project, '-l', script }
  local proc = vim.system(cmd, { text = true }):wait()
  assert.equal(proc.code, 0, proc.stderr)
  return proc.stdout or ''
end

--- @param project string
--- @return string[] the registry files, i.e. the files in `vendor/`'s folders, relative to `vendor/`, sorted
local function registry_files(project)
  local dir = project .. '/lua/myplug/vendor/'
  local paths = vim.fn.glob(dir .. '*/**/*.lua', false, true)
  local names = vim.tbl_map(function(path) return path:sub(#dir + 1) end, paths)
  table.sort(names)
  return names
end

--- A package whose entry requires one submodule that returns `{}`.
--- @param name string
--- @return table<string, string>
local function package_files(name)
  return {
    [('lua/%s/init.lua'):format(name)] = ('return { util = require "%s.util" }\n'):format(name),
    [('lua/%s/util.lua'):format(name)] = 'return {}\n',
  }
end

describe('fs storage', function()
  it('stores each module once, and keeps identical code from two repos apart', function()
    local one, two = remote(), remote()
    one.commit(package_files 'one', 'v1.0.0')
    two.commit(package_files 'two', 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }

    install(project, { one.url .. '@v1.0.0', 'one' })
    install(project, { one.url .. '@v1.0.0', 'one', '--as', 'again' })
    install(project, { two.url .. '@v1.0.0', 'two' })

    assert.equal(#registry_files(project), 4)
    local stdout = run_in(
      project,
      table.concat({
        'local one = require "myplug.vendor.one"',
        'local again = require "myplug.vendor.again"',
        'local two = require "myplug.vendor.two"',
        'io.stdout:write(tostring(one == again), " ", tostring(one.util == two.util))',
      }, '\n')
    )
    assert.equal(stdout, 'true false')
  end)

  it('stores dependencies as fs by default, and locks the hash of each file', function()
    local dep = remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }

    install(project, { dep.url .. '@v1.0.0', 'dep' })

    local manifest = read_json(project .. '/nvim-bundle.json')
    assert.deep_equal(manifest.dependencies.dep, { repo = dep.url, ref = 'v1.0.0', entry = 'dep' })
    local locked = read_json(project .. '/nvim-bundle.lock.json').dependencies.dep
    assert.equal(locked.storage, 'fs')
    assert.is_nil(locked.sha256)
    local paths = { 'lua/myplug/vendor/dep.lua' }
    for _, name in ipairs(registry_files(project)) do
      paths[#paths + 1] = 'lua/myplug/vendor/' .. name
    end
    table.sort(paths)
    local recorded = vim.tbl_keys(locked.files)
    table.sort(recorded)
    assert.deep_equal(recorded, paths)
    for path, sha256 in pairs(locked.files) do
      assert.equal(sha256, vim.fn.sha256(slurp(project .. '/' .. path)))
    end
    local shim = slurp(project .. '/lua/myplug/vendor/dep.lua')
    assert.equal(shim:sub(1, 23), '---@diagnostic disable\n')
  end)

  it('names each registry file after its repository, commit, and source path', function()
    local hub = fixture {}
    local dep = remote(hub .. '/jrop/dep.nvim')
    local commit = dep.commit(package_files 'dep', 'v1.0.0')
    local env = {
      GIT_CONFIG_COUNT = '1',
      GIT_CONFIG_KEY_0 = 'url.file://' .. hub .. '/.insteadOf',
      GIT_CONFIG_VALUE_0 = 'https://github.com/',
    }
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }

    install(project, { 'jrop/dep.nvim@v1.0.0', 'dep' }, env)

    local folder = 'github+com/jrop/dep+nvim@' .. commit:sub(1, 12)
    assert.deep_equal(
      registry_files(project),
      { folder .. '/dep/init.lua', folder .. '/dep/util.lua' }
    )
    local shim = slurp(project .. '/lua/myplug/vendor/dep.lua')
    assert.contains(
      shim,
      "require 'myplug.vendor.github+com.jrop.dep+nvim@" .. commit:sub(1, 12) .. ".dep'"
    )
  end)

  it('reports the line of the source file when a registry module fails', function()
    local dep = remote()
    dep.commit({
      ['lua/dep/init.lua'] = 'return { util = require "dep.util" }\n',
      ['lua/dep/util.lua'] = 'local M = {}\nerror "boom"\nreturn M\n',
    }, 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep' })

    local stdout = run_in(
      project,
      'local _, err = pcall(require, "myplug.vendor.dep") io.stdout:write(tostring(err))'
    )

    assert.matches(stdout, '/dep/util%.lua:2: boom')
  end)

  it('runs the entry as the script when its shim is run with nvim -l', function()
    local dep = remote()
    dep.commit({
      ['lua/dep/init.lua'] = main_guarded(
        'local M = {}',
        'function M.main() io.stdout:write("main ", require "dep.util") end'
      ),
      ['lua/dep/util.lua'] = 'return "util " .. #arg\n',
    }, 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep' })

    local cmd = { 'nvim', '--clean', '-l', 'lua/myplug/vendor/dep.lua', 'extra' }
    local proc = vim.system(cmd, { cwd = project, text = true }):wait()

    assert.equal(proc.code, 0, proc.stderr)
    assert.equal(proc.stdout, 'main util 0')
    local required = run_in(project, 'require "myplug.vendor.dep" io.stdout:write("quiet")')
    assert.equal(required, 'quiet')
  end)

  it('lets the script require its own shim while it is still running', function()
    local dep = remote()
    dep.commit({
      ['lua/dep/init.lua'] = main_guarded(
        'local M = { name = "dep" }',
        'function M.main() io.stdout:write("main ", require("myplug.vendor.dep").name) end'
      ),
    }, 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep' })

    local cmd = { 'nvim', '--clean', '-l', 'lua/myplug/vendor/dep.lua' }
    local proc = vim.system(cmd, { cwd = project, text = true }):wait()

    assert.equal(proc.code, 0, proc.stderr)
    assert.equal(proc.stdout, 'main dep')
  end)

  it('links a submodule that requires its entry back to the same instance', function()
    local dep = remote()
    dep.commit({
      ['lua/dep/init.lua'] = 'return { util = function() return require "dep.util" end }\n',
      ['lua/dep/util.lua'] = 'return { entry = function() return require "dep" end }\n',
    }, 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep' })

    local stdout = run_in(
      project,
      'local dep = require "myplug.vendor.dep"\nio.stdout:write(tostring(dep.util().entry() == dep))'
    )
    assert.equal(stdout, 'true')
  end)

  it('vendors a dependency without an entry as a table of loaders', function()
    local dep = remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0' })

    local stdout = run_in(
      project,
      'local dep = require "myplug.vendor.dep"\nio.stdout:write(tostring(dep["dep"]().util == dep["dep.util"]()))'
    )
    assert.equal(stdout, 'true')
  end)

  it('deletes the registry files that no fs dependency reaches', function()
    local one, two = remote(), remote()
    one.commit(package_files 'one', 'v1.0.0')
    two.commit(package_files 'two', 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { one.url .. '@v1.0.0', 'one' })
    local only_one = registry_files(project)
    install(project, { two.url .. '@v1.0.0', 'two' })

    local proc = cli { '-C', project, 'remove', 'two' }

    assert.equal(proc.code, 0, proc.stderr)
    assert.deep_equal(registry_files(project), only_one)
    local folders = vim.fn.glob(project .. '/lua/myplug/vendor/**/', false, true)
    for _, folder in ipairs(folders) do
      assert.ok(#vim.fn.glob(folder .. '*', false, true) > 0, folder .. ' is empty')
    end
  end)

  it('deletes only the files that install wrote', function()
    local dep = remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    local project = fixture {
      ['lua/myplug/init.lua'] = 'return {}\n',
      ['lua/myplug/vendor/mine/util.lua'] = 'return "mine"\n',
    }
    install(project, { dep.url .. '@v1.0.0', 'dep' })

    local proc = cli { '-C', project, 'remove', 'dep' }

    assert.equal(proc.code, 0, proc.stderr)
    assert.deep_equal(registry_files(project), { 'mine/util.lua' })
  end)

  it('replaces the registry files of an fs dependency that update moves', function()
    local dep = remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    dep.commit({ ['lua/dep/util.lua'] = 'return { version = 2 }\n' }, 'v2.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep' })
    local before = registry_files(project)
    local files = read_json(project .. '/nvim-bundle.lock.json').dependencies.dep.files

    local proc = cli { '-C', project, 'update' }

    assert.equal(proc.code, 0, proc.stderr)
    local after = registry_files(project)
    assert.equal(#after, 2)
    for _, name in ipairs(before) do
      assert.equal(vim.tbl_contains(after, name), false)
    end
    local locked = read_json(project .. '/nvim-bundle.lock.json').dependencies.dep
    assert.equal(locked.ref, 'v2.0.0')
    assert.not_deep_equal(locked.files, files)
    local stdout = run_in(project, 'io.stdout:write(require("myplug.vendor.dep").util.version)')
    assert.equal(stdout, '2')
  end)

  it('restores registry files that were edited or deleted', function()
    local dep = remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep' })
    local dir = project .. '/lua/myplug/vendor/'
    local names = registry_files(project)
    local edited = slurp(dir .. names[1])
    local f = assert(io.open(dir .. names[1], 'ab'))
    f:write '-- edited\n'
    f:close()
    os.remove(dir .. names[2])

    local proc = cli { '-C', project, 'install' }

    assert.equal(proc.code, 0, proc.stderr)
    assert.contains(proc.stdout or '', 'restored dep')
    assert.deep_equal(registry_files(project), names)
    assert.equal(slurp(dir .. names[1]), edited)
  end)

  it('needs no rebuild when every registry file matches its name', function()
    local dep = remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep' })

    local proc = cli { '-C', project, 'install', '--frozen' }

    assert.equal(proc.code, 0, proc.stderr)
  end)

  it("inlines an fs dependency's registry files when the project is bundled", function()
    local dep = remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    local project = fixture {
      ['lua/myplug/init.lua'] = 'return require("myplug.vendor.dep").util\n',
    }
    install(project, { dep.url .. '@v1.0.0', 'dep' })
    local out = project .. '-out/myplug.lua'

    run_ok { '-C', project, 'build', '--out', out, 'myplug' }

    assert.deep_equal(load_bundle(out)(), {})
  end)

  it("leaves a dev fs dependency's registry files out of the project's build", function()
    local dep, tool = remote(), remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    tool.commit(package_files 'tool', 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep' })
    install(project, { tool.url .. '@v1.0.0', 'tool', '--dev' })
    local out = project .. '-out/myplug.lua'

    local result = run_ok { '-C', project, 'build', '--out', out }

    local registry = load_bundle(out)()
    assert.equal(type(registry['myplug.vendor.dep']), 'function')
    assert.is_nil(registry['myplug.vendor.tool'])
    -- myplug, the dep shim, and the dep's two registry modules
    assert.equal(result.modules, 4)
  end)

  it("flattens a dependency's own fs dependencies into the registry", function()
    local inner = remote()
    inner.commit(package_files 'inner', 'v1.0.0')
    local outer_dir = fixture {
      ['lua/outer/init.lua'] = 'return { inner = require "outer.vendor.inner" }\n',
    }
    install(outer_dir, { inner.url .. '@v1.0.0', 'inner' })
    local outer = remote(outer_dir)
    outer.commit({}, 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }

    install(project, { outer.url .. '@v1.0.0', 'outer' })
    local with_outer = registry_files(project)
    install(project, { inner.url .. '@v1.0.0', 'inner' })

    local inner_dir = outer_dir .. '/lua/outer/vendor/'
    for _, path in ipairs(vim.fn.glob(inner_dir .. '*/**/*.lua', false, true)) do
      assert.ok(vim.tbl_contains(with_outer, path:sub(#inner_dir + 1)), path)
    end
    assert.deep_equal(registry_files(project), with_outer)
    local stdout = run_in(
      project,
      table.concat({
        'local outer = require "myplug.vendor.outer"',
        'local inner = require "myplug.vendor.inner"',
        'io.stdout:write(tostring(outer.inner == inner))',
      }, '\n')
    )
    assert.equal(stdout, 'true')
  end)

  it("splits a dependency's own bundled dependencies into the registry", function()
    local inner = remote()
    inner.commit(package_files 'inner', 'v1.0.0')
    local outer_dir = fixture {
      ['lua/outer/init.lua'] = 'return { inner = require "outer.vendor.inner" }\n',
      ['nvim-bundle.json'] = vim.json.encode { storage = 'bundle' },
    }
    install(outer_dir, { inner.url .. '@v1.0.0', 'inner' })
    local outer = remote(outer_dir)
    outer.commit({}, 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }

    install(project, { outer.url .. '@v1.0.0', 'outer' })
    local with_outer = registry_files(project)
    install(project, { inner.url .. '@v1.0.0', 'inner' })

    assert.deep_equal(registry_files(project), with_outer)
    local stdout = run_in(
      project,
      table.concat({
        'local outer = require "myplug.vendor.outer"',
        'local inner = require "myplug.vendor.inner"',
        'io.stdout:write(tostring(outer.inner == inner), " ", tostring(inner.util ~= nil))',
      }, '\n')
    )
    assert.equal(stdout, 'true true')
  end)
end)
