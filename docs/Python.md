# [PYTHON]

Python workspace of uv projects and Blender extensions: uv roots, manifests, locks, editable projections, and the Nx targets built from them.

## [01]-[LAYOUT]

Files of the Python workspace and the one change each owns:

| [INDEX] | [PATH]                                   | [OWNS]                                                                      |
| :-----: | :--------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `pyproject.toml`                         | Root uv workspace, catalog groups, `dev`, `test`, `bench`, every tool table |
|  [02]   | `uv.lock`                                | Root resolution, written by `uv lock` alone                                 |
|  [03]   | `libs/python/blender/pyproject.toml`     | Blender uv root: members, sources, groups, `[tool.uv]`, `[tool.ty]`         |
|  [04]   | `libs/python/blender/uv.lock`            | Blender resolution, written by `uv lock` alone                              |
|  [05]   | `<member>/pyproject.toml`                | Distribution metadata, dependencies, entry points, Hatchling mapping        |
|  [06]   | `.config/python/rasm-<name>/rasm/<leaf>` | Editable projection link of one distribution                                |
|  [07]   | `.gitattributes`                         | `symlink=dir` on projection links                                           |
|  [08]   | `<extension>/blender_manifest.toml`      | Extension id, version, Blender floor, permissions, license                  |
|  [09]   | `tests/support/python/testing/`          | `rasm-testing`: pytest plugin per extra, Hypothesis profiles                |
|  [10]   | `tests/support/python/blender_host/`     | `rasm-blender-host`: in-Blender runner, host fixtures, probe extension      |
|  [11]   | `<script>.py`, `<script>.py.lock`        | PEP 723 script requirements and their lock                                  |
|  [12]   | `products/developer/nx/python/`          | `@rasm/nx-python` plugin, `bench` and `install` executors                   |
|  [13]   | `products/developer/nx/blender/`         | `@rasm/nx-blender` plugin, `pack`, `install`, `test-host`, `vendored.py`    |
|  [14]   | `nx.json` `plugins` rows                 | Output folders, Blender `testSupport`, hosted `suites`                      |
|  [15]   | `flake.nix`                              | Interpreter candidates, Python slices and shells, Blender route             |

Placement rules:
- Tool tables (`mypy`, `refurb`, `ruff`, `ty`, `vulture`, `pytest`, `tombi`) sit in root `pyproject.toml`, never in a loose file beside it
- Blender root holds its own `[tool.uv]` and restates `[tool.ty]`, as neither table inherits from root
- Members hold no tool table except `[tool.ruff] extend` in distributions both roots install and `[tool.uv] cache-keys` of a build hook
- Root catalog groups list every third-party package of root members by field, each stub package beside its runtime
- Locks hold every version, and a member states a lower bound only for a release whose API it uses, with that reason
- Blender root holds versions Blender bundles in `constraint-dependencies`, which apply wherever a member requests the package
- Code Blender's interpreter loads sits below a category-level `blender*` folder, the segment every workspace, Ruff, and ty glob keys on
- Root `[tool.tombi]` tables format and check every TOML file of the repository, Python or not
- Use `docs/architecture/Python.md` for categories and distribution boundaries

## [02]-[TOOLCHAIN]

Sources of each tool and variable:

| [INDEX] | [SOURCE]                   | [SUPPLIES]                                                                                          |
| :-----: | :------------------------- | :-------------------------------------------------------------------------------------------------- |
|  [01]   | Flake slice `python-tools` | `ruff`, `ty`, and `blender_ext.py` for hk, editors, and `@rasm/nx-blender`                          |
|  [02]   | Flake slice `python`       | Root interpreter, other interpreters as `python<minor>`, uv, native libraries, root `.venv`         |
|  [03]   | Flake slice `blender`      | Blender root interpreter, uv, Blender `.venv`, Linux `blender-daily-linux` and `BLENDER_BUILD_HASH` |
|  [04]   | Flake slice `python-min`   | Root interpreter alone                                                                              |
|  [05]   | Flake slice `workspace`    | `CACHE_DIR`, `ARTIFACTS_DIR`, `RUFF_CACHE_DIR`, `HYPOTHESIS_STORAGE_DIRECTORY`, `TOMBI_CACHE_HOME`  |
|  [06]   | Forge `mkPython`           | `UV_PYTHON_PREFERENCE`, `UV_PYTHON_DOWNLOADS`, `UV_CACHE_DIR`, `VIRTUAL_ENV`, `UV_PROJECT`          |
|  [07]   | Package `editor-tools`     | `ruff` and `ty` at `.cache/editor-tools/bin`, which `.vscode/settings.json` names                   |

Shell `default` holds slices `python-tools` and `python`, `blender` holds `python-tools` and `blender`, `ci-python` and `ci-release` hold `python`, and `ci-derang` holds `python-min`.

Nix and uv ownership:
- `flake.lock` pins Forge, which decides uv, Ruff, ty, CPython, and `blender_ext.py` releases, so a move of one is a Forge lock bump
- Shells pick each root's interpreter from its `uv.lock` `requires-python` among `flake.nix` `interpreters`, and uv downloads none
- `uv.lock` files own every Python package, pytest plugins and the mypy, refurb, vulture, and ty releases Nx runs included
- Editors and hk run Nix `ruff` and `ty`, Nx runs `ty` from a lock's `dev` group, and their `ty` releases can differ
- Forge bakes `CC`, `CXX`, `SDKROOT`, `MACOSX_DEPLOYMENT_TARGET`, and native library paths into its uv wrapper, so sdists build on flake LLVM
- `UV_CACHE_DIR` takes a suffix hashing interpreters and build variables, as source-built wheels keep compiler and library store paths
- Setup step `uv` syncs root `.venv` and step `blender` syncs Blender's, each `uv sync --locked --all-packages` with groups `dev` and `test`
- Each step links its interpreter at `.venv/.nix` as a garbage collection root, and `dev-setup <step>` reruns one
- Steps sync only where an interpreter matches a root's `tool.uv.environments`, so ARM Linux gets interpreters and uv without `.venv`
- Slices `python` and `blender` watch their root `pyproject.toml` and `uv.lock`, so `flakenv` reloads a shell after either moves
- Settings name paths relative to their config folder (`.cache/pytest`, `.cache/ruff`), never a variable only the shell exports

## [03]-[MANIFESTS]

Library manifest, its sources, `__init__.py`, and `py.typed` beside it:

```toml
[project]
name              = "rasm-<name>"
version           = "0.1.0"
description       = "<what the distribution is for>"
classifiers       = ["Private :: Do Not Upload"]
import-names      = ["rasm.<leaf>"]
import-namespaces = ["rasm"]

dependencies = [
    "<package>", # <what it supplies>
]

[build-system]
requires      = ["hatchling"]
build-backend = "hatchling.build"

[tool.hatch.build]
dev-mode-dirs              = ["<up>/.config/python/rasm-<name>"]
exclude                    = ["*", "!*.py", "!py.typed"]
targets.wheel.only-include = ["."]
targets.wheel.sources      = { "." = "rasm/<leaf>" }
```

Distribution rules:
- Sources sit beside `pyproject.toml` with no `src/` or package folder below the project
- `targets.wheel.sources` maps the project folder to `rasm/<leaf>`, and PEP 794 `import-names` and `import-namespaces` declare it
- Each distribution owns one leaf of implicit namespace `rasm`, and `rasm-extension` owns `rasm.blender`
- `dev-mode-dirs` names a projection root holding one tracked relative link `rasm/<leaf>` back to the project, and the editable `.pth` lists it alone
- `uv_build` and Hatchling exact editables map no folder to another import path, so projection links stay
- Every import package holds `py.typed`, which mypy reads on siblings it reaches through their `.pth`
- Members carry no `requires-python` and take their root's, except `rasm-records`, `rasm-telemetry`, `rasm-testing`, and `rasm-refurb`
- Distributions both roots install declare the lowest minor either root runs, and the Blender root sources them as `{ workspace = "../../.." }`
- Classifiers hold `Private :: Do Not Upload`, and stub distributions add `Typing :: Stubs Only`, the classifiers a tool reads
- `[build-system]` names `hatchling` without a floor, as uv builds with the newest release, and a build hook adds its exact generator pins
- Root `LICENSE` covers every member, so members declare no `license`, `authors`, `readme`, or `[project.urls]` and hold no `LICENSE` or `README.md`
- Members without `[build-system]` are virtual (suites, benchmarks, Darkroom): uv installs their dependencies and never builds them
- Dependency rows carry a comment naming what the package supplies
- Entry points use import names, and plugins register under `pytest11` or `refurb.plugins`
- Stub distributions take the target name with suffix `-stubs`, and `pyopencolorio-stubs` runs `pybind11-stubgen` in `hatch_build.py`

Blender extension manifests:
- `blender_manifest.toml` beside a virtual `pyproject.toml` declares a Python-backed extension
- Manifests hold `version`, and `pyproject.toml` keeps `version = "0.0.0"` with no reader
- Manifests state no `platforms` and no `[build]` table, as `pack` derives platforms from the owning lock's `required-markers`
- Blender's own `license` field stays in the manifest, and `blender_version_min` names the host release the extension needs

Blender bundling:
- Blender installs wheels of every enabled extension into `extensions/.local/lib/python<minor>/site-packages`, ahead of its bundled packages
- `pack` exports the owning lock to a pylock, syncs wheels into `.cache/blender/wheels`, and omits packages in `constraint-dependencies`
- `vendored.py` stages first-party wheel portions under the extension's private package, out of shared site-packages, and rewrites their imports
- Blender loads extension roots as package `bl_ext.<repository>.<id>`, so extension modules import siblings relatively
- `pack` stages each wheel once and keeps member `pyproject.toml` out of the stage
- `blender_ext.py build --split-platforms` writes one archive per locked platform by wheel tag, and pure-Python extensions build one archive

PEP 723 scripts outside the workspace:
- Headers declare the root `requires-python`, unversioned dependencies, and `[tool.uv] prerelease = "allow"`
- `<script>.py.lock` beside each script holds its resolution, and callers run `uv run --locked --script <script>.py`

## [04]-[SETTINGS]

Settings in force that depart from tool defaults, root meaning `pyproject.toml`, Blender root `libs/python/blender/pyproject.toml`, and preview a `[tool.uv] preview-features` entry:

| [INDEX] | [SETTING]                                                    | [FILE]                 | [ENABLES]                                        |
| :-----: | :----------------------------------------------------------- | :--------------------- | :----------------------------------------------- |
|  [01]   | `prerelease = "allow"`                                       | Both roots, PEP 723    | Prereleases of every package                     |
|  [02]   | Preview `workspace-metadata`, `workspace-list`               | Both roots             | Commands Nx plugins read members through         |
|  [03]   | Preview `lockfile-format-check`, `lockfile-normalization`    | Both roots             | Canonical lock checks, merged declarations       |
|  [04]   | Preview `content-addressed-cache`, `detect-module-conflicts` | Both roots             | Wheel cache by content, clashing-module warnings |
|  [05]   | Preview `venv-safe-clear`                                    | Both roots             | `--clear` refuses folders without `pyvenv.cfg`   |
|  [06]   | Preview `lock-without-metadata`                              | Root                   | Lock without `package.metadata` tables           |
|  [07]   | `extra-build-dependencies`, `extra-build-variables`          | Root                   | Build inputs and `CXXFLAGS` of one sdist         |
|  [08]   | Preview `pylock`, `minimum-libc-version`                     | Blender root           | `uv pip sync` of pylocks, glibc floor            |
|  [09]   | `environments`, `required-environments`                      | Both roots             | CPython platforms, each fully resolvable         |
|  [10]   | `default-groups = ["dev", "test"]`                           | Both roots             | Checkers and test plugins in every `.venv`       |
|  [11]   | `constraint-dependencies`                                    | Blender root           | Versions Blender bundles                         |
|  [12]   | `[tool.uv.workspace] exclude = ["**/blender*"]`              | Root                   | Blender folders outside root globs               |
|  [13]   | `[tool.hatch.build]` rows of the template                    | Members                | Flat folder as `rasm.<leaf>`, editable by link   |
|  [14]   | `strict`, `disallow_any_*`, `warn_unreachable`               | Root `[tool.mypy]`     | Strict checks ty lacks                           |
|  [15]   | `disable_error_code`, `enable_error_code`                    | Root `[tool.mypy]`     | Codes ty owns off, `exhaustive-match` on         |
|  [16]   | `num_workers = "auto"`, `plugins = ["pydantic.mypy"]`        | Root `[tool.mypy]`     | Parallel mypy, typed pydantic signatures         |
|  [17]   | `enable_all`, `mypy_args = ["-n0"]`                          | Root `[tool.refurb]`   | Every FURB check over a serial mypy build        |
|  [18]   | `preview`, `select = ["ALL"]`                                | Root `[tool.ruff]`     | Every rule, preview rules included               |
|  [19]   | `per-file-target-version`                                    | Root `[tool.ruff]`     | Blender's minor under `blender*` folders         |
|  [20]   | `cache-dir`, `src`                                           | Root `[tool.ruff]`     | Cache in `.cache/ruff`, first-party roots        |
|  [21]   | `rules.all = "error"`, `python-platform = "all"`             | Both roots `[tool.ty]` | Every rule at error on every platform            |
|  [22]   | `project-manager` `uv`                                       | Both roots `[tool.ty]` | Preview rule `missing-direct-dependency`         |
|  [23]   | `respect-type-ignore-comments = false`                       | Both roots `[tool.ty]` | `ty: ignore` comments alone                      |
|  [24]   | `src.exclude`                                                | Root `[tool.ty]`       | Blender folders outside root `ty check`          |
|  [25]   | `--disable-plugin-autoload` with `-p` rows                   | Root `[tool.pytest]`   | Named plugins alone                              |
|  [26]   | `--import-mode=importlib`                                    | Root `[tool.pytest]`   | Module names without `sys.path` edits            |
|  [27]   | `--disable-socket`, `--allow-unix-socket`                    | Root `[tool.pytest]`   | No network inside tests                          |
|  [28]   | `strict`, `filterwarnings`, `empty_parameter_set_mark`       | Root `[tool.pytest]`   | Strict markers, failing warnings and empty sets  |
|  [29]   | `parametrize_long_str_id_strategy = "disallow"`              | Root `[tool.pytest]`   | Long string parameters need explicit ids         |
|  [30]   | `cache_dir`, `timeout`, `tmp_path_retention_policy`          | Root `[tool.pytest]`   | Cache folder, deadline, failed-test folders      |

Rules the files cannot show:
- `ty` reads the first `[tool.ty]` above a file with no inheritance, so each root restates `environment`, `project-manager`, `rules`, and `analysis`
- One root `[tool.mypy]` serves both roots, as mypy walks up to `.git` past `pyproject.toml` files without one
- One root `[tool.pytest]` serves every suite, as pytest reads the first config above its arguments
- Ruff reads `requires-python` beside the `[tool.ruff]` table it reads, hence `extend` in distributions declaring their own floor
- `mypy` and `refurb` take `--python-version` from the lowest minor of a member's `requires-python`, else its root's
- `refurb` keeps its mypy cache in `.cache/refurb` through `MYPY_CACHE_DIR`, apart from mypy's `.cache/mypy`
- `refurb` reads module trees from its main process, so its mypy build stays serial under `-n0` while mypy runs parallel
- `disable_error_code` names `import-not-found` over parent code `import`, leaving `import-untyped` active
- `lock-without-metadata` stays off the Blender root, where outside members made uv resolve again on every check
- Previews `resolution-inputs` and `build-lazy-imports` stay off: the first rewrites Blender's lock format, the second touches native sdist builds

## [05]-[TARGETS]

`@rasm/nx-python` infers projects from `**/uv.lock` through `uv workspace metadata`, falling back to `uv workspace list`:

| [INDEX] | [TARGET]             | [PROJECTS]                            | [RUNS]                                                     |
| :-----: | :------------------- | :------------------------------------ | :--------------------------------------------------------- |
|  [01]   | `check`              | Workspace root project                | `uv lock --check`, `ty check` over its workspace           |
|  [02]   | `check`              | Leaf member holding Python files      | `mypy`, `refurb`, `vulture`                                |
|  [03]   | `upgrade`            | Workspace root project                | `uv lock --upgrade`                                        |
|  [04]   | `build`              | Member with `[build-system]`          | `uv build --no-sources` into `.artifacts/uv/<project>`     |
|  [05]   | `install`            | Built member declaring scripts        | `uv tool install` at the versions its lock holds           |
|  [06]   | `nx-release-publish` | Versioned member without `Private ::` | `uv publish`                                               |
|  [07]   | `test`               | Member with `test_*.py`, not hosted   | `pytest` from its uv root with group `test`                |
|  [08]   | `bench`              | Member with `bench_*.py`, not hosted  | `pytest-benchmark` through the `@rasm/nx` benchmark gate   |
|  [09]   | `clean`              | Every member                          | `__pycache__`, root `.venv`, `uv cache prune` at repo root |

`@rasm/nx-blender` infers projects from `**/blender_manifest.toml`:

| [INDEX] | [TARGET]             | [PROJECTS]         | [RUNS]                                                           |
| :-----: | :------------------- | :----------------- | :--------------------------------------------------------------- |
|  [01]   | `pack`               | Extension          | Staged wheels, `blender_ext.py build` into `.artifacts/blender/` |
|  [02]   | `check`              | Extension          | `blender_ext.py validate`                                        |
|  [03]   | `install`            | Released extension | `blender --command extension install-file`                       |
|  [04]   | `nx-release-publish` | Released extension | Archive upload to `extensions.blender.org`                       |
|  [05]   | `test-host`          | Hosted suite       | `pytest` inside an isolated Blender, `-c ui` in a visible window |
|  [06]   | `bench`              | Hosted bench suite | Benchmarks inside Blender                                        |

Inference rules:
- Tools run as `uv run --frozen --no-active --isolated --no-default-groups --all-extras`, and ty, pytest, and lock checks pass `--locked`
- Each tool runs with the dependency group of its member or uv root whose closure holds it, so a tool outside every group has no target
- Members holding `blender_manifest.toml` or reaching a local distribution holding one are hosted and lose `test` and `bench`
- Hosted suites at `tests/<extension path>` join `test-host` without configuration, and others need a `suites` row in `nx.json`
- Workspace root project of `uv.lock` is `rasm`, and of `libs/python/blender/uv.lock` is `rasm-blender-workspace`
- Task hashes hold the lock, uv version, interpreter path and version, platform, uv and native build variables, and projection link targets
- `UV_PREVIEW_FEATURES`, `UV_CONFIG_FILE`, `UV_NO_CONFIG`, `UV_PYTHON`, and `UV_PYTHON_PREFERENCE` change graph discovery and its cache key
- Option `environmentPath` switches tasks to hashed per-member environments synced with `--exact`, and `nx.json` leaves it unset
- Use `docs/Nx.md` for hashing and selection rules every plugin shares

Commands:
- `nx check <member>` / `nx check rasm-blender-workspace` -> runs member checkers, or lock check and ty over the Blender root
- `nx test <suite>` / `nx test-host <suite> -c ui` -> runs a portable suite, or a hosted suite in a visible Blender window
- `nx build <member>` / `nx pack <extension>` -> writes a wheel and sdist, or extension archives
- `nx upgrade rasm-blender-workspace` -> moves every Blender lock version forward
- `uv run --project libs/python/blender --package <name> <command>` -> runs a command in an outside Blender member from the repository root

## [06]-[TESTING]

Suites, support distributions, and Blender host runs:
- Test projects are virtual members at `tests/<source path>`, with `test_*.py` at project root and no package or `__init__.py`
- Test modules never import each other, so shared fixtures sit in `tests/support/python/` distributions as `pytest11` plugins
- Leaf suites alone keep a `conftest.py`, and no ancestor `conftest.py` spans members of both roots
- Support distributions sit at `tests/support/python/<name>/` under namespace `rasm`, mapped as libraries, as rule `tests-layout` checks
- Each root's `test` group installs `rasm-testing`, and `bench` adds `rasm-testing[bench]`
- `rasm-testing` holds heavy libraries in extras, and `rasm.testing.plugin` loads each `rasm_<extra>` plugin once its extra is installed
- Suites name `rasm-testing[<extra>]` in their dependencies to receive that extra's fixtures
- `rasm.testing.plugin` layers profiles `default` and `thorough` on Hypothesis's own and keeps Hypothesis storage in the pytest cache
- Hypothesis loads its `ci` profile on CI runners, and `--hypothesis-profile thorough` selects the wider profile
- `rasm-blender-pytest` launches an isolated Blender profile with `-p rasm_blender_host` and `-c <root pyproject.toml>`
- Probe extension under `tests/support/python/blender_host/probe_extension` hosts suites of libraries without an extension of their own
- Use `docs/benchmarks/python.md` for Python benchmark suites, configuration, and recipes

## [07]-[PUBLISHING]

Release rules:
- Built members with a static `version` are release projects, and `@rasm/nx-python` version actions write `version` in `pyproject.toml`
- `Private :: Do Not Upload` drops `nx-release-publish`, and every library keeps it
- Members published to PyPI drop the `Private` classifier and add `license = "MIT"`
- First PyPI releases need a pending trusted publisher registered under the project name, as `uv publish` authenticates through GitHub OIDC
- `build` runs `uv build --no-sources`, which builds wheels from source distributions
- `@rasm/nx-blender` version actions write `version` in `blender_manifest.toml`, and `BLENDER_EXTENSIONS_TOKEN` authenticates the upload
- Probe extension never releases

Archive contents:

| [INDEX] | [CONTENT]                     | [WHEEL] | [SDIST] | [REASON]                                  |
| :-----: | :---------------------------- | :------ | :------ | :---------------------------------------- |
|  [01]   | Import package modules        | Yes     | Yes     | Build backend maps declared package files |
|  [02]   | `py.typed`                    | Yes     | Yes     | Sits in module folder                     |
|  [03]   | `pyproject.toml`              | No      | Yes     | Defines source distribution build         |
|  [04]   | Tests, `uv.lock`, other files | No      | No      | Excluded by `[tool.hatch.build]`          |

## [08]-[CHANGES]

Each sequence leaves the tree correct:

Add a library:
1. Create `libs/python/<category>/<name>/` holding `pyproject.toml` from the template in `[03]-[MANIFESTS]`, `__init__.py`, and `py.typed`
2. Place it below `libs/python/blender/` when Blender's interpreter loads it, which joins the Blender root
3. Run `mkdir -p .config/python/rasm-<name>/rasm` and `ln -s ../../../../libs/python/<category>/<name> .config/python/rasm-<name>/rasm/<leaf>`
4. Add `rasm-<name> = { workspace = true }` to its root's `[tool.uv.sources]`
5. For a distribution both roots install, declare the shared `requires-python`, `[tool.ruff] extend`, and the Blender root source row
6. Run `uv lock` in each root it joins, then `dev-setup uv` or `dev-setup blender`, and commit manifests, link, and locks

Add a command-line product:
1. Create `products/cli/<name>/` as a library, with `[project.scripts]` naming the entry point by import name
2. Link, source, and lock it as a library, and `install` appears for it

Add a Blender extension:
1. Create `products/apps/blender/<name>/` holding `blender_manifest.toml` and a virtual `pyproject.toml` with `version = "0.0.0"`
2. Run `uv lock` in `libs/python/blender`, whose members already cover `products/apps/blender/*`

Add a test suite:
1. Create `tests/<source path>/pyproject.toml`, virtual member `<subject>-tests` naming its subject, `pytest`, `rasm-testing[<extra>]`, and imports
2. Write `test_*.py` at the project root, and for a Blender subject keep the suite below its `blender` folder
3. For a hosted suite outside `tests/<extension path>`, add a `suites` row to `@rasm/nx-blender` in `nx.json` naming its manifest
4. Run `uv lock` in the owning root and commit manifest and lock

Add a dependency:
1. For a root member, add the package to its field's catalog group in root `[dependency-groups]`, with its stub package beside it
2. Name it in each member importing it, with a lower bound only for a release whose API that member uses
3. For a package Blender bundles, pin its bundled version in Blender root `constraint-dependencies`
4. For an sdist failing to build, add an `extra-build-dependencies` or `extra-build-variables` row scoped to that package
5. Run `uv lock` in each root whose members changed and commit manifests and locks

Add a script:
1. Write the PEP 723 header from `[03]-[MANIFESTS]` at the top of `<script>.py`
2. Run `uv lock --script <script>.py` and commit script and lock

Change a setting:
1. Find its owner in `[01]-[LAYOUT]`, a root tool table for anything every member reads
2. Write `[tool.ty]` and resolution settings in both roots wherever both need them
3. Write the departure alone, never a tool default
4. Run `uv lock` in each root after a `[tool.uv]` resolution change

Upgrade:
1. Run `nx upgrade rasm` for the root lock and `nx upgrade rasm-blender-workspace` for the Blender lock
2. After a Blender host release, copy its bundled versions into `constraint-dependencies` and run `uv lock` in `libs/python/blender`
3. For a new Blender Python minor, move Blender root `requires-python`, shared distributions' floors, `flake.nix` `interpreters`, and both locks
4. For a new root Python minor, move root `requires-python`, script headers, `flake.nix` `interpreters`, and every lock
5. Move uv, Ruff, ty, and CPython releases through a Forge lock bump

## [09]-[TRAPS]

Cases that cost sessions time:
- `--preview-features` or `UV_PREVIEW_FEATURES` on one command -> it replaces the configured set and fails locks, so enable features in `[tool.uv]`
- Member pinned to Blender's minor under the root -> intersected `requires-python` empties and `uv lock` fails, so it joins a `blender*` folder
- `requires-python` added to a member -> it restates its root, so only distributions both roots install declare one
- Shared distribution's floor moved -> the other root's lock breaks, so both roots relock in one change
- `lock-without-metadata` on the Blender root -> outside members resolve again on every check, so it stays on the root alone
- Tool table moved to `ruff.toml`, `pytest.toml`, or `tests/pytest.toml` -> refused, and Blender suites never reach a nested pytest file
- Setting reading `$CACHE_DIR` or another shell variable -> outside the shell it creates a literal folder, so name a relative path
- Libc++ include switch set for every sdist -> it breaks `pyicu`, so `extra-build-variables` scopes it to the packages needing it
- Package dropped to fix a failing sdist build -> refused, so its build gets an `extra-build-*` row
- Setuptools, `uv_build`, or Hatchling exact editables -> build litter or imports checkers cannot resolve, so Hatchling maps through links
- `targets.wheel.sources` key `""` or `dev-mode-dirs` under `targets.wheel` -> Tombi warns, so use key `"."` and shared `[tool.hatch.build]`
- Tombi run by hand exits 0 on warnings -> pass `--error-on-warnings`, as hk does
- Windows checkout without Git symlinks -> links become files, `uv sync` passes, and imports fail, so enable `core.symlinks` before cloning
- Checkout moved -> `.pth` files hold absolute paths, so run `dev-setup uv` and `dev-setup blender`
- Arguments after `--` passed to refurb -> they replace `mypy_args` and its build turns parallel, so its cache goes through `MYPY_CACHE_DIR`
- `mypy` and `refurb` sharing `.cache/mypy` -> each rewrites the other's metadata inside one parallel `check`, so refurb keeps `.cache/refurb`
- Ruff or ty baseline in `~/.config` extended by the roots -> checks fail before Home Manager deploys, so config stays in the repository
- Member `[tool.ruff]` table for its own target -> root `per-file-target-version` covers `blender*` folders, so the table goes
- `ty` reports `missing-direct-dependency` -> the importing member names the package in its own `dependencies`
- `debugpy` in Blender dev groups -> derang runs its adapter through `uvx --from debugpy`, so only root `dev` keeps it, for a skill template import
- `PYTHONPYCACHEPREFIX` set -> bytecode of deleted temporary environments piles up unpruned, so it stays unset
- Linux arm64 added to `environments` -> no machine or runner uses it, and its wheel rows bloat the lock, so it stays out
- `uv run` without `--isolated` in a target -> shared environments keep packages a member dropped, so targets stay isolated
- `environmentPath` set in `nx.json` -> persistent environments return only with timings on the current uv, in their own commit
- `platforms` or `[build] paths_exclude_pattern` in a Python-backed manifest -> the pattern replaces Blender's defaults, so `pack` owns both
- Wheel of a package Blender bundles packed -> it shadows Blender's copy, so the package goes in `constraint-dependencies`
- Darkroom `version` changed in `pyproject.toml` -> nothing reads it, so change `blender_manifest.toml`
- Classifier boilerplate, a `hatchling` floor, or a per-member `LICENSE` -> no reader, so each goes
- `src/` folder, per-fixture Dockerfile, or `pylock.toml` in a support package -> refused, as `infra/` and test containers own services
- Ancestor `conftest.py` shared across suites -> it spans both roots and test modules cannot import it, so fixtures go in a `rasm-testing` extra
- `[tool.uv.sources]` row with a pattern -> uv takes none, so each local package gets its own row
- `exclude = ["*.toml"]` beside member globs -> uv ignores file matches, and in exclusion globs `*` crosses `/`
- Shell fails with `devEnvs: no Python satisfies` -> a `requires-python` left every `flake.nix` `interpreters` candidate, so add the CPython package
