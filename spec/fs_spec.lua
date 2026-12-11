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
--- @return string[] the registry's file names, sorted
local function registry_files(project)
  local paths = vim.fn.glob(project .. '/lua/myplug/vendor/__registry/*.lua', false, true)
  local names = vim.tbl_map(function(path) return vim.fs.basename(path) end, paths)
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

    install(project, { one.url .. '@v1.0.0', 'one', '--fs' })
    install(project, { one.url .. '@v1.0.0', 'one', '--fs', '--as', 'again' })
    install(project, { two.url .. '@v1.0.0', 'two', '--fs' })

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

  it('records fs storage in the manifest and a root hash in the lock', function()
    local dep = remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }

    install(project, { dep.url .. '@v1.0.0', 'dep', '--fs' })

    local manifest = read_json(project .. '/nvim-bundle.json')
    assert.deep_equal(
      manifest.dependencies.dep,
      { repo = dep.url, ref = 'v1.0.0', entry = 'dep', storage = 'fs' }
    )
    local locked = read_json(project .. '/nvim-bundle.lock.json').dependencies.dep
    assert.equal(locked.storage, 'fs')
    assert.matches(locked.root_hash, '^' .. ('%x'):rep(32) .. '$')
    assert.is_nil(locked.sha256)
    local shim = slurp(project .. '/lua/myplug/vendor/dep.lua')
    assert.equal(shim:sub(1, 23), '---@diagnostic disable\n')
    assert.matches(shim, "require 'myplug%.vendor%.__registry%.%x+'")
  end)

  it('runs the entry as the script when its shim is run with nvim -l', function()
    local dep = remote()
    dep.commit({
      ['lua/dep/init.lua'] = main_guarded(
        'local M = {}',
        'function M.main() io.stdout:write("main ", require "dep.util") end'
      ),
      ['lua/dep/util.lua'] = 'return "util"\n',
    }, 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep', '--fs' })

    local cmd = { 'nvim', '--clean', '-l', 'lua/myplug/vendor/dep.lua' }
    local proc = vim.system(cmd, { cwd = project, text = true }):wait()

    assert.equal(proc.code, 0, proc.stderr)
    assert.equal(proc.stdout, 'main util')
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
    install(project, { dep.url .. '@v1.0.0', 'dep', '--fs' })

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
    install(project, { dep.url .. '@v1.0.0', 'dep', '--fs' })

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
    install(project, { dep.url .. '@v1.0.0', '--fs' })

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
    install(project, { one.url .. '@v1.0.0', 'one', '--fs' })
    local only_one = registry_files(project)
    install(project, { two.url .. '@v1.0.0', 'two', '--fs' })

    local proc = cli { '-C', project, 'remove', 'two' }

    assert.equal(proc.code, 0, proc.stderr)
    assert.deep_equal(registry_files(project), only_one)
  end)

  it('replaces the registry files of an fs dependency that update moves', function()
    local dep = remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    dep.commit({ ['lua/dep/util.lua'] = 'return { version = 2 }\n' }, 'v2.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep', '--fs' })
    local before = registry_files(project)
    local root_hash = read_json(project .. '/nvim-bundle.lock.json').dependencies.dep.root_hash

    local proc = cli { '-C', project, 'update' }

    assert.equal(proc.code, 0, proc.stderr)
    local after = registry_files(project)
    assert.equal(#after, 2)
    for _, name in ipairs(before) do
      assert.equal(vim.tbl_contains(after, name), false)
    end
    local locked = read_json(project .. '/nvim-bundle.lock.json').dependencies.dep
    assert.equal(locked.ref, 'v2.0.0')
    assert.not_equal(locked.root_hash, root_hash)
    local stdout = run_in(project, 'io.stdout:write(require("myplug.vendor.dep").util.version)')
    assert.equal(stdout, '2')
  end)

  it('restores registry files that were edited or deleted', function()
    local dep = remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep', '--fs' })
    local dir = project .. '/lua/myplug/vendor/__registry/'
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
    install(project, { dep.url .. '@v1.0.0', 'dep', '--fs' })

    local proc = cli { '-C', project, 'install', '--frozen' }

    assert.equal(proc.code, 0, proc.stderr)
  end)

  it("inlines an fs dependency's registry files when the project is bundled", function()
    local dep = remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    local project = fixture {
      ['lua/myplug/init.lua'] = 'return require("myplug.vendor.dep").util\n',
    }
    install(project, { dep.url .. '@v1.0.0', 'dep', '--fs' })
    local out = project .. '-out/myplug.lua'

    run_ok { '-C', project, 'build', '--out', out, 'myplug' }

    assert.deep_equal(load_bundle(out)(), {})
  end)

  it("leaves a dev fs dependency's registry files out of the project's build", function()
    local dep, tool = remote(), remote()
    dep.commit(package_files 'dep', 'v1.0.0')
    tool.commit(package_files 'tool', 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }
    install(project, { dep.url .. '@v1.0.0', 'dep', '--fs' })
    install(project, { tool.url .. '@v1.0.0', 'tool', '--fs', '--dev' })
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
    install(outer_dir, { inner.url .. '@v1.0.0', 'inner', '--fs' })
    local outer = remote(outer_dir)
    outer.commit({}, 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }

    install(project, { outer.url .. '@v1.0.0', 'outer', '--fs' })
    local with_outer = registry_files(project)
    install(project, { inner.url .. '@v1.0.0', 'inner', '--fs' })

    local inner_files = vim.fn.glob(outer_dir .. '/lua/outer/vendor/__registry/*.lua', false, true)
    for _, path in ipairs(inner_files) do
      assert.ok(vim.tbl_contains(with_outer, vim.fs.basename(path)), path)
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
    }
    install(outer_dir, { inner.url .. '@v1.0.0', 'inner' })
    local outer = remote(outer_dir)
    outer.commit({}, 'v1.0.0')
    local project = fixture { ['lua/myplug/init.lua'] = 'return {}\n' }

    install(project, { outer.url .. '@v1.0.0', 'outer', '--fs' })
    local with_outer = registry_files(project)
    install(project, { inner.url .. '@v1.0.0', 'inner', '--fs' })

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
