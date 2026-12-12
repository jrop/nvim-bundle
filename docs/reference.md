# Reference

Descriptions of the commands, their options, the module-id rules, the
dependency files, and the programmatic API.

## CLI

```text
Usage: nvim-bundle <command> [options]

Commands:
  init [<name>]      Scaffold a project in the current directory
  build [<entry>]    Bundle a source tree into one Lua file
  install [<spec>]   Vendor a dependency, or sync lua/<name>/vendor/
  remove <alias>     Delete a vendored dependency
  update [<alias>]   Move dependencies to newer tags or branch heads
  outdated           List dependencies that update would move
  ls                 Print the tree of vendored dependencies

Options:
  -C <dir>           Run as if started in <dir>
  -h, --help         Show this help
  -V, --version      Print the nvim-bundle and Neovim versions
```

Every action is a subcommand, so the first word after `nvim-bundle` must name
one. An example is `nvim-bundle myplugin`: `myplugin` is not a command, so the
CLI exits with `unknown command: myplugin`.

`nvim-bundle --version` and `nvim-bundle -V` print the nvim-bundle version and
the Neovim version that is running it, for example:

```text
nvim-bundle 0.1.0 (Neovim 0.12.6)
```

The command exits with status 0 on success and status 1 on failure. Errors are
written to stderr. `--help` prints usage and exits successfully.

### `init`

```text
Usage: nvim-bundle init [<name>]
```

`init` scaffolds a project in the current directory. The project name is
`<name>` when given, and otherwise the directory's basename without a trailing
`.nvim` or a leading `nvim-`: `foo.nvim/` and `nvim-foo/` both become `foo`.

It writes these files:

| File                           | Contents                                                     |
| ------------------------------ | ------------------------------------------------------------ |
| `nvim-bundle.json`             | The name, and `jrop/test.nvim` as the dev dependency `test`. |
| `lua/<name>.lua`               | A module with one function.                                  |
| `spec/<name>_spec.lua`         | One case for that function, run by the vendored test.nvim.   |
| `mise.toml`                    | The tools and tasks described below.                         |
| `.emmyrc.json`, `.stylua.toml` | The type checker's and the formatter's settings.             |
| `.styluaignore`, `.gitignore`  | Ignores for `dist/`, and for `lua/<name>/vendor/` in stylua. |
| `.github/workflows/ci.yaml`    | A GitHub Actions job that installs the tools and runs `ci`.  |

When `git` is installed, `init` also runs `git init`, unless the directory is
already inside a git work tree: a project in a monorepo stays tracked by that
repository rather than by a nested one.

`init` then installs the dev dependency, as `nvim-bundle install` would, into
`lua/<name>/vendor/test.lua`. The test.nvim tag is fixed per nvim-bundle
release, so every scaffold made by one release runs the same test runner.

`mise.toml` pins Neovim, stylua, emmylua, and the `nvim-bundle` that ran `init`
(`"github:jrop/nvim-bundle" = "<version>"`). It defines these tasks:

| Task                                    | Runs                                                         |
| --------------------------------------- | ------------------------------------------------------------ |
| `fmt`, `fmt:check`                      | stylua                                                       |
| `lint`                                  | `emmylua_check --warnings-as-errors .`                       |
| `test`                                  | the specs against `vars.nvim_default`                        |
| `test:version [--coverage] <version>`   | the specs against one Neovim version, installed first        |
| `test:all`                              | the specs against every version in `vars.nvim_versions`      |
| `test:coverage`                         | `test` with line coverage                                    |
| `ci`                                    | `fmt:check`, `lint`, `test:all`                              |

The versions the specs run against are set once, in `[vars]`.

`init` fails, and writes nothing, when `nvim-bundle.json` already exists. Any
other file that already exists is kept as it is, and the output names it, for
example `kept .gitignore`. When the install fails, the scaffold stays, and
`nvim-bundle install` finishes it, because the manifest already lists the dev
dependency.

A checkout has no release version of its own, so `init` from a checkout pins the
checkout's version and warns that mise may not be able to install it.

### `build`

```text
Usage: nvim-bundle build [<entry>] [options]

Options:
  --root <dir>       Source root to scan (default: lua)
  --out <file>       Output bundle (default: dist/<entry>.lua, or
                     dist/<package>.lua for a registry)
  --exclude <glob>   Skip paths matching <glob> (repeatable)
  --bin              Make an executable (needs <entry>)
  --define <k>=<v>   Replace each read of the global name or dotted path <k>
                     with the Lua expression <v> (repeatable)
  -h, --help         Show this help
```

`<entry>` names the module that requiring the bundle returns:

| Command                      | The bundle returns                                  |
| ---------------------------- | --------------------------------------------------- |
| `nvim-bundle build demo`     | `demo`'s value, as `require 'demo'` would.          |
| `nvim-bundle build`          | A [registry](#generated-bundle) of every module.    |
| `nvim-bundle build cli --bin`| `cli`'s value, in an executable file.               |

`<entry>` is a [module id](#module-ids), not a file path, so `myplugin.core`
means `lua/myplugin/core.lua`, or `lua/myplugin/core/init.lua` when the first
file does not exist. With no `<entry>`, the default output is named after the
one package under `--root`, such as `dist/demo.lua` for `lua/demo/`. A root with
several packages needs `--out`. The command scans `--root`, writes one file,
and prints a summary such as `bundled 2 modules into dist/demo.lua (returns
demo)` or `(registry)`.

| Option             | Behavior                                                          |
| ------------------ | ----------------------------------------------------------------- |
| `--root <dir>`     | Changes the directory that is scanned. The default is `lua`.      |
| `--out <file>`     | Changes the generated file.                                       |
| `--exclude <glob>` | Skips matching files. Repeat the option to add more globs.        |
| `--bin`            | Adds a shebang and a modeline, and makes the file executable.     |
| `--define <k>=<v>` | Replaces reads of `<k>` with `<v>`; see [Defines](#defines).      |
| `-h`, `--help`     | Prints the `build` usage without bundling anything.               |

`build` also leaves out the [dev dependencies](#dev-dependencies) listed in the
current directory's `nvim-bundle.json`, so a release contains what a
consumer's vendored copy contains. `-C <dir>` builds the project in `<dir>`.
The Lua [`build`](#nvim-bundlebuildopts) API reads no manifest.

#### Defines

`--define <key>=<value>` replaces every read of `<key>` in every bundled
module, vendored bundles included, with `<value>`:

```sh
nvim-bundle build myplugin --define '__DEV__=false' --define 'vim.g.myplugin_env="production"'
```

- `<key>` is a global name or a dotted path of plain names, such as `__DEV__`
  or `vim.g.myplugin_env`. It cannot start with `require`, `pcall`, or
  `xpcall`.
- `<value>` is one Lua expression on one line, written as it should appear,
  so a string needs its own quotes. The option splits on the first `=`, so a
  value may contain `=`.
- A read means the key as an expression. Strings, comments, table keys such as
  `{ k = 1 }`, and field names such as `t.k` are left alone.
- When two keys match, the longer one wins: with `vim.g` and `vim.g.x` both
  defined, `vim.g.x` is replaced whole.
- A value that is indexed or called is wrapped in parentheses, so
  `vim.g.env:upper()` becomes `("production"):upper()`.
- A module that declares the key's first name itself, as a local, a parameter,
  a loop variable, or a local function, keeps all of its reads of that key.
- A key written across several lines is replaced too. Every replacement keeps
  the module's line numbers: the missing line breaks go before it, and a value
  that starts a statement after another statement is preceded by `;`.
- A module that cannot be parsed keeps all of its reads.
- A key that matches nothing is ignored.

The build fails when a key or value is malformed, when a key is given twice,
or when a module assigns to a defined key or to a field reached through it,
such as `vim.g.env = 'x'`, `vim.g.env.y = 1`, or `function vim.g.env() end`.

#### Dead-code removal

Every build removes the branches of `if` and `while` statements whose
conditions have a fixed value, such as the literals that `--define` inserts.
A condition has a fixed value when it is built from `true`, `false`, `nil`,
numbers, strings, parentheses, `not`, `==`, and `~=`, or when the left side of
`and` or `or` decides the result, as in `false and f()`. Any other condition
is kept as written.

| Source                                          | Bundle                        |
| ----------------------------------------------- | ----------------------------- |
| `if false then A end`, `while false do A end`   | `do end`                      |
| `if true then A else B end`                     | `do A end`                    |
| `if false then A elseif x then B end`           | `if x then B end`             |
| `if x then A elseif true then B else C end`     | `if x then A else B end`      |

A kept branch stays a block, so its locals, `return`, and labels behave as
before. Removed text is replaced with line breaks, so later lines keep their
numbers. A `require` in a removed branch is not linked, but its module is
still bundled.

### `install`

```text
Usage: nvim-bundle install [<spec> [<entry>]] [options]

Options:
  --root <dir>       Source root in the repository (default: lua)
  --exclude <glob>   Skip paths matching <glob> (repeatable)
  --as <alias>       Vendor as lua/<name>/vendor/<alias>.lua (default: the
                     package of <entry>, or the repository's one package)
  --force            Overwrite a vendored file that install did not create
  --frozen           With no <spec>, fail instead of changing any file
  --dev              Record it under dev_dependencies: it is vendored the
                     same way, but no build of this project includes it
  -h, --help         Show this help
```

`install <spec> [<entry>]` clones one [dependency](#dependencies), builds it
from source, writes it to `lua/<name>/vendor/<alias>.lua` as the project's
[storage](#storage) says, and records
it in both [`nvim-bundle.json`](#manifest-nvim-bundlejson) and
[`nvim-bundle.lock.json`](#lock-file-nvim-bundlelockjson). A missing manifest is
created. A spec without a ref resolves to the newest stable tag, and the
manifest records that tag.

`<entry>`, `--root`, and `--exclude` mean exactly what they mean for
[`build`](#build), because the checkout is built the same way; see
[How a dependency is built](#how-a-dependency-is-built). An example is
`install jrop/args.nvim@v0.1.0 args`: the vendored file returns `args`, so
`require 'myplugin.vendor.args'` behaves like `require 'args'`. Without
`<entry>`, it returns a table of loaders keyed by module id, as a registry
bundle does.

`--dev` records the dependency under `dev_dependencies` instead; see
[Dev dependencies](#dev-dependencies). Installing an alias again moves it to
the section the new command names, i.e., to `dependencies` without `--dev`.

`install` refuses to overwrite a file in `vendor/` that the lock does not list,
so a hand-written module is never replaced by accident. `--force` replaces it
anyway.

`install` with no spec makes `vendor/` match the manifest. Each dependency
gets one of these outcomes:

| Situation                                                      | Outcome                                                        |
| -------------------------------------------------------------- | -------------------------------------------------------------- |
| The lock matches the entry, and the files match their hashes   | Nothing happens, and git is not run.                           |
| The lock matches, but a file is missing or edited              | **restore**: rebuild the locked commit and check the hash.     |
| The lock is missing, or records another repo, ref, or setting  | **resolve**: build the entry again.                            |
| The lock has an entry the manifest no longer has               | **remove**: delete the vendored file.                          |

`--frozen` reports the planned outcomes as an error and changes nothing, so CI
fails on a stale `vendor/` directory. Only files recorded in the lock are ever
removed.

### `remove`

`remove <alias>` deletes `lua/<name>/vendor/<alias>.lua` and its manifest and
lock entries. Every command that changes `vendor/` then deletes the registry
files that no `fs` dependency reaches any more.

### `update`

`update [<alias>]` moves every tagged dependency, or only `<alias>`, to its
newest stable tag, and rewrites the tag in the manifest. A branch moves to its
remote head, and the new commit is recorded in the lock. A rev never moves.

### `outdated`

`outdated` prints one line per dependency that `update` would move, such as
`args v0.1.0 -> v0.2.0` or `dep 1a2b3c4 -> 5d6e7f8` for a branch, and one line
per rev, such as `dep is pinned to 1a2b3c4`. It changes no file.

### `ls`

`ls` prints the tree of vendored dependencies, including the dependencies each
one vendors itself, as `npm ls` does. It reads only the lock, so it needs no
network and changes no file. An example is a project that vendors `outer` and
`shared` as `fs`, where `outer` vendors `shared` as well:

```text
myplug
├── outer@v1.0.0
│   └── shared@v1.0.0
└── shared@v1.0.0 deduped
```

A dependency is labeled `deduped`, and its children are not repeated, when
the project's registry already holds its files, i.e. when one with the same
source and commit was printed above it. Only [`fs` storage](#fs-storage)
shares files, and only when every dependency above it is `fs` too, so a
dependency that a bundle carries is never labeled `deduped`.

## Dependencies

Every dependency is a git repository, built from source by the installed
nvim-bundle. A manifest entry is a string or an object.

**A string** is a repository with an optional ref:

| String                    | Clones                                         |
| ------------------------- | ---------------------------------------------- |
| `owner/repo[@<ref>]`      | `https://github.com/owner/repo`                |
| `<git url>[@<ref>]`       | Any URL or path git can clone, as written      |

The ref is an `@` in the **last path segment** only. An example is
`git@host:me/dep.nvim@v1.0.0`: the first `@` belongs to the location, and the
ref is `v1.0.0`.

The first `install` decides what kind of ref it is, and the lock records the
answer, so later syncs need no remote:

| The ref is                         | It is treated as | `update` moves it to       |
| ---------------------------------- | ---------------- | -------------------------- |
| A full commit SHA (40 or 64 hex)   | a rev            | nowhere; it stays pinned   |
| A tag on the remote                | a tag            | the newest stable tag      |
| Otherwise, a branch on the remote  | a branch         | the branch's current head  |

A tag wins over a branch of the same name, as it does in git. A ref that is
neither fails with `<ref> is neither a tag nor a branch of <url>`. The
manifest keeps the string as written, except that `update` replaces a tag
with the newer one.

**An object** is the same dependency with build settings. `install` writes
one whenever `<entry>`, `--root`, or `--exclude` was given:

```json
{ "repo": "owner/dep.nvim", "ref": "main", "entry": "dep.core", "root": "src", "exclude": ["**/_test/**"] }
```

| Field      | Meaning                                                                       |
| ---------- | ----------------------------------------------------------------------------- |
| `repo`     | Required. The same forms as a string, without the ref.                        |
| `ref`      | A tag, branch, or SHA, resolved as above. With none, the newest stable tag is used and recorded. |
| `entry`    | The module the bundle returns, as `build <entry>`. Without it, a registry.     |
| `root`     | The source root in the repository, as `build --root`. The default is `lua`.    |
| `exclude`  | Globs to skip, as `build --exclude`.                                          |

"Newest stable tag" means the highest tag that parses as a version and has no
pre-release part, so `v0.10.0` is newer than `v0.2.0`, and `v0.11.0-rc1` is
skipped.

### How a dependency is built

A dependency is built exactly as `nvim-bundle build` would build it in a
checkout, with the entry's `entry`, `root`, and `exclude` as the arguments. So
the same rule applies: no `entry` means a registry. For a bundle, of the
dependency's own `nvim-bundle.json`, only `name` and `dev_dependencies` are
read ([`fs` storage](#fs-storage) also reads its dependencies), to leave its
dev dependencies out of the bundle; every build setting comes from the
consumer's entry. A repository without the file is built as it is, so any Lua
repository can be vendored, whether or not it uses nvim-bundle.

A bundle's vendored file is that bundle with `---@diagnostic disable` as its
first line, and the lock's `sha256` covers both. Every `fs` file silences its
diagnostics too. See
[Why vendored files silence their diagnostics](explanation.md#why-vendored-files-silence-their-diagnostics).

The default alias is the first segment of `entry`, else the one package under
the root. An example is `entry = "plenary.async"`, which vendors as
`vendor/plenary.lua`; `--as` picks another name.

### Storage

A project stores every dependency one way, which the manifest's top-level
`storage` names: `fs`, under normal circumstances, or `bundle`.

- **`bundle`** writes each dependency as one self-contained file,
  `lua/<name>/vendor/<alias>.lua`.
- **`fs`** writes one registry file per module, so two dependencies that
  vendor the same library at one commit share its files on disk and one
  instance in memory. An example is two plugins that both vendor
  `canvas.nvim` at one commit: the project's registry holds canvas's modules
  once.

Changing `storage` and running `install` with no spec rebuilds every
dependency in the new form.

#### `fs` storage

The layout has two parts:

1. **`lua/<name>/vendor/<folder>/<path>`** holds one module, at
   its path below the dependency's source root. `<folder>` names where the
   source came from: the repository URL without its scheme, one folder per
   segment, with `@` and the commit's first 12 hex digits after the last
   one. A URL without a host, such as `file:///src/dep`, starts with its
   scheme instead (`file/src/dep@…`). In every folder and file name, `.`
   becomes `+`, because `require` reads `.` as `/`, and any other character
   outside `[A-Za-z0-9_-]` is percent-encoded. An example is
   `https://github.com/jrop/img.nvim` at `701d339208b7…`, whose `lua/img.lua`
   is `vendor/github+com/jrop/img+nvim@701d339208b7/img.lua`.
2. **`lua/<name>/vendor/<alias>.lua`** is a shim. With an entry, it returns
   the entry's registry module. Without one, it returns
   `<folder>/@index.lua`, a table of loaders, as a registry bundle does. A
   shim executed as the script, e.g. with
   `nvim -l lua/<name>/vendor/<alias>.lua`, runs the entry's registry file as
   the script, and that file prepends `.` to `runtimepath`, so a run from the
   project's root can find the rest of the registry.

A registry module's requires of other modules name their registry files,
e.g. `require '<name>.vendor.github+com.jrop.img+nvim@701d339208b7.img.util'`.
The name follows the module id, so `dep/init.lua` is required as `….dep`,
unless a `dep.lua` shadows it.

A registry file keeps the module's code on the source file's own lines, so an
error names the line of `lua/img.lua` that raised it. Its loader sits on the
first line, before the module's first line. It caches the module in
`package.loaded` under `nvim-bundle/2:<url>@<commit>:<path>`, so two
registries that hold the same module share its instance. Only the script
receives `arg`; every other module receives an empty table.

The dependency's own `nvim-bundle.json` decides what it vendors. Each of its
runtime dependencies is built from source at the commit its lock records,
also as `fs`, and its own vendored copies are left out of its build. An
example is a dependency that vendors `inner` as a bundle: `install` builds
`inner` from source, so the registry holds `inner`'s modules, and the
dependency's `require '<its name>.vendor.inner'` links to them.

The lock records the sha256 of every file that each `fs` dependency writes,
its shim included. `install` with no spec checks those hashes, and restores a
dependency whose files were edited or deleted. Every command that changes
`vendor/` deletes the `fs` files that the lock recorded when the command
started and no longer records, and the folders that this leaves empty. A file
that `install` did not write, such as a hand-written module in `vendor/`, is
never deleted.

A shim is a file named after its alias, and every registry file lives in a
folder named after its repository, so the two share `vendor/` without
colliding.

### Dev dependencies

A dev dependency is a dependency that a project needs only while it is
developed, such as a test runner. It is vendored like any other, to
`lua/<name>/vendor/<alias>.lua`, and `remove`, `update`, `outdated`, and
`install` with no spec treat it the same way. Builds tell the two apart: no
build of the project includes its dev dependencies.

An example is guard.nvim, which lists `test` under `dev_dependencies`:

1. guard's repository commits `lua/guard/vendor/test.lua`, so its own specs can
   require it.
2. `nvim-bundle build` in guard's checkout leaves that file out.
3. `nvim-bundle install jrop/guard.nvim` in another project reads guard's
   manifest and leaves the file out too, so that project's `vendor/guard.lua`
   contains no test runner.

Only the dev dependencies under the build's root are left out, because a file
outside the root is never bundled. A library module that requires its own dev
dependency keeps a host `require`, which fails in a consumer as any missing
module does; listing a dependency as dev is a promise that the library does
not use it.

## Manifest: `nvim-bundle.json`

```json
{
  "dependencies": {
    "args": { "entry": "args", "ref": "v0.1.0", "repo": "jrop/args.nvim" },
    "dep": "https://example.com/dep.nvim@main"
  },
  "dev_dependencies": {
    "test": "https://example.com/test.nvim@v1.0.0"
  },
  "name": "myplugin",
  "storage": "fs"
}
```

| Field              | Meaning                                                                    |
| ------------------ | -------------------------------------------------------------------------- |
| `name`             | The module root, i.e., `lua/<name>/`. Inferred from `lua/` when missing.   |
| `storage`          | `fs` (the default) or `bundle`, for every dependency; see [Storage](#storage). |
| `dependencies`     | Alias → [dependency](#dependencies). The alias names `vendor/<alias>.lua`. |
| `dev_dependencies` | The same, for [dev dependencies](#dev-dependencies). Omitted when empty.   |

An alias may appear in only one of the two sections, because both name the
same `vendor/<alias>.lua`. An object entry accepts only `repo`, `ref`, `entry`,
`root`, and `exclude`.
Other top-level keys are kept as they are. A JSON `null` counts as a missing
field.

The commands rewrite the file with sorted keys and two-space indentation, so a
one-dependency change is a one-line diff.

## Lock file: `nvim-bundle.lock.json`

Each entry records what its dependency resolved to:

| Field                     | Meaning                                                        |
| ------------------------- | -------------------------------------------------------------- |
| `source`                  | The URL git cloned, such as `https://github.com/jrop/args.nvim`. |
| `ref`                     | The tag, branch, or SHA, as the manifest names it.             |
| `kind`                    | What `ref` turned out to be: `tag`, `branch`, or `rev`.        |
| `entry`, `root`, `exclude` | The build settings, copied from the manifest entry when it has them. |
| `commit`                  | The commit that was built, which `install` rebuilds to restore. |
| `built_with`              | The nvim-bundle version that built the bundle.                 |
| `storage`                 | `fs` for [`fs` storage](#fs-storage); absent for a bundle.     |
| `sha256`                  | A bundle's: the hash of the vendored file's exact bytes.       |
| `files`                   | `fs` storage's: each file it wrote, relative to the project, → its sha256. |
| `dependencies`            | What the dependency vendors itself, for [`ls`](#ls): alias path (`inner`, `inner/leaf`) → `source`, `ref`, `commit`, and `storage`. Absent when it vendors nothing. |

`lock_version` is `1`, and a lock with any other version is rejected. An entry
accepts only the fields above, and records exactly one of `sha256` and
`files`. Commit both files alongside `vendor/`.

## Module ids

Every `.lua` file below the source root becomes a module. The id is derived by
removing the `.lua` suffix and replacing directory separators with dots:

| File                                                        | Module id       |
| ----------------------------------------------------------- | --------------- |
| `lua/myplugin.lua`                                          | `myplugin`      |
| `lua/myplugin/core.lua`                                     | `myplugin.core` |
| `lua/myplugin/init.lua`                                     | `myplugin`      |
| `lua/myplugin/init.lua` when `lua/myplugin.lua` also exists | `myplugin.init` |
| `lua/init.lua`                                              | `init`          |

`lua/foo.lua` shadows `lua/foo/init.lua` for `require 'foo'`, so the directory's
init file remains addressable as `foo.init`. A root `lua/init.lua` becomes
`init` because there is no parent module name to attach it to.

Two files can map to the same id when dots are used in filenames. For example,
`lua/a/b.lua` and `lua/a.b.lua` both become `a.b`. The bundler rejects that
layout with `module id collision`.

## Generated bundle

The generated file defines a module table named `__mods` and returns either the
named module's value or, with no module, a registry table keyed by module id.

- Each module is stored as a function named after a hash of its code,
  `__mods._<hash>`, where `<hash>` is 32 hex digits. Identical modules of one
  package share one function; see
  [Why bundles share identical modules](explanation.md#why-bundles-share-identical-modules).
- A resolved `require 'myplugin.util'` becomes a direct call to that function,
  `__mods._<hash>("myplugin.util")`, which passes the id to the module's `...`.
- A call the linker cannot resolve remains a host `require` call.
- A bundled module is evaluated at most once per Lua state and caches its
  value in `package.loaded` under `nvim-bundle/1:<hash>`, with the hash
  from its name, so every bundle shares it. So executing the same file again, for example
  with `nvim -l` and then `require`, reuses every library module, and two
  bundles that vendor the same build of a library load it once; see
  [Why bundles share identical modules](explanation.md#why-bundles-share-identical-modules).
- A file executed again evaluates its entry again, outside the cache and with
  an empty `arg`, because the entry's value from the earlier execution may not
  exist yet. State local to the entry is therefore not shared, as with
  `require` on the source; see
  [Why a file executed again shares its modules](explanation.md#why-a-file-executed-again-shares-its-modules).
- A require cycle raises `loop or previous error loading module '<name>'`.
- A bundle that returns a module evaluates that module, and only what it
  statically requires, when it is required. Installing `build myplugin`'s
  output as `lua/myplugin.lua` makes `require 'myplugin'` behave as it did for
  the source tree.
- A registry contains one loader per bundled module:

  ```lua
  local bundle = require 'myplugin'
  local myplugin = bundle['myplugin']()
  local core = bundle['myplugin.core']()
  ```

- The registry is lazy: creating it evaluates no modules, and calling a loader
  evaluates that module at most once. A loader returns the module's value as a
  static call would.
- A module with no return value yields `true`, exactly as `require` yields for
  the source, whether it is reached by a static call, a loader, or `require`
  on the bundle.
- Indexing the registry with a literal id lets the language server use the
  module's type. This is less ergonomic than a callable `bundle('id')`, but the
  call form would need a written return type for every module; see
  [When to choose a registry](explanation.md#when-to-choose-a-registry).
- In both shapes the bundle's modules are private: the host caches only the
  bundle itself under the bundle's name, and the module cache under a key that
  is not a module name.
- The header records the shape as `-- returns: <entry>` or
  `-- returns: registry`.
- Every module except the returned one sees `arg` as an empty table, so a
  library's own main guard never runs. In a registry, every module sees it.
  `debug.getinfo` reports the bundle file for every module; see
  [Why libraries see an empty `arg`](explanation.md#why-libraries-see-an-empty-arg).

With `--bin`, the file also starts with the shebang
`#!/usr/bin/env -S nvim --clean -l` and a modeline, and carries the executable
bit. The returned module decides whether it is the main script, so executing
the file runs its own `main` guard and requiring it returns its exports.

See [How static linking works](explanation.md#how-static-linking-works) for the
reason behind these rules.

## Programmatic API

### `NvimBundle.build(opts)`

```lua
local NvimBundle = require 'nvim-bundle'
local result = NvimBundle.build { entry = 'myplugin' }
```

`entry` names the returned module; leave it out for a registry. `root` defaults
to `lua`, `out` defaults as in [`build`](#build), and `exclude` defaults to an
empty list. Set `bin = true` to make the output executable, which needs
`entry`. `define` maps each key to its value, as [`--define`](#defines) does.
An unknown option, or an option of the wrong type, raises an error that names
it.

```lua
{
  out = 'dist/myplugin.lua',
  entry = 'myplugin',
  modules = 12,
}
```

`out` is the output path, `entry` is the returned module id (nil for a
registry), and `modules`
is the number of emitted modules. `build` raises on failure. The process
boundary around it is private; running the script or a `--bin` bundle is the
supported way to get the summary, error, and exit-status behavior.

## Validation

The bundler stops before writing a bundle when:

- The named module is not in the bundle, because no file maps to it or because
  it is excluded.
- `--bin` is given without a module.
- No module is named, no `--out` is given, and the root does not hold exactly
  one package.
- A module has a syntax error. The error names the source file.
- The Lua tree-sitter parser is unavailable.
- The output path is inside the source root.
- Two files map to the same module id.
- An `--exclude` glob is invalid.

Every command that reads `nvim-bundle.json` or `nvim-bundle.lock.json` stops
before changing anything when either file is not valid JSON or does not match
its schema. The error names the file and lists each problem with its path, for
example `` `.dependencies["dep"].repo`: Expected string ``.

Byte-order marks and shebangs are removed from module sources, and a missing
final newline is added.

## Project layout

- `README.md` — tutorial and documentation entry point.
- `lua/nvim-bundle.lua` — the CLI entry point and the public `build` API.
- `lua/nvim-bundle/build.lua` — the bundler core.
- `lua/nvim-bundle/deps.lua` — the `install`, `remove`, `update`, and
  `outdated` commands.
- `lua/nvim-bundle/git.lua` — the git commands that every dependency goes
  through.
- `lua/nvim-bundle/files.lua` — file and JSON I/O.
- `lua/nvim-bundle/scaffold.lua` — the `init` command and its file templates.
- `lua/nvim-bundle/transform.lua` — the pipeline of source transforms that
  every bundled module passes through.
- `lua/nvim-bundle/transform/define.lua` — the `--define` pass.
- `lua/nvim-bundle/transform/dead_code.lua` — the pass that removes branches
  that can never run.
- `lua/nvim-bundle/transform/require.lua` — the pass that links static
  requires.
- `lua/nvim-bundle/dto.lua` — guard schemas for the manifest, the lock, and
  `build` options.
- `lua/nvim-bundle/dto.types.lua` — LuaCATS classes generated from those
  schemas by `mise run generate`; git-ignored.
- `lua/nvim-bundle/version.lua` — the version a checkout reports.
- `lua/nvim-bundle/vendor/args.lua` — vendored args.nvim argument parser.
- `lua/nvim-bundle/vendor/guard.lua` — vendored guard schema library.
- `lua/nvim-bundle/vendor/test.lua` — vendored test.nvim runner, a dev
  dependency.
- `TODO.md` — known gaps that are out of scope for now.
- `docs/how-to.md` — task-oriented guides.
- `docs/reference.md` — this reference.
- `docs/explanation.md` — design rationale and limitations.
- `spec/*_spec.lua` — black-box tests using temporary fixture trees, one file per area.
- `spec/helpers.lua` — the fixture, CLI, and git helpers the spec files share.
- `dist/` — generated bundles; git-ignored.
