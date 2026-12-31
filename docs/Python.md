# [PYTHON]

Workspace files of the Python projects and Blender extensions Nx manages.

## [01]-[LAYOUT]

Files of the Python workspace and the change each owns:

| [INDEX] | [PATH]                                         | [OWNS]                                                                                 |
| :-----: | :--------------------------------------------- | :------------------------------------------------------------------------------------- |
|  [01]   | `pyproject.toml`                               | Root uv workspace: members, sources, catalog and tool groups, `[tool.uv]`, tool tables |
|  [02]   | `uv.lock`                                      | Root resolution, written by `uv lock` alone                                            |
|  [03]   | `libs/python/blender/pyproject.toml`           | Blender uv root: members, sources, tool groups, `[tool.uv]`, `[tool.ty]`               |
|  [04]   | `libs/python/blender/uv.lock`                  | Blender resolution, written by `uv lock` alone                                         |
|  [05]   | `<member>/pyproject.toml`                      | Distribution metadata, dependencies, entry points, `[tool.hatch.build]` mapping        |
|  [06]   | `.config/python/<distribution>/<import-path>`  | Tracked relative link from a projection root to one distribution's folder              |
|  [07]   | `.gitattributes`                               | `symlink=dir` on every projection link                                                 |
|  [08]   | `<extension>/blender_manifest.toml`            | Extension id, version, type, minimum Blender version, permissions, license             |
|  [09]   | `tests/support/python/testing/`                | `rasm-testing` fixture plugin, optional fixtures, Hypothesis profiles                  |
|  [10]   | `tests/support/python/blender_host/`           | `rasm-blender-host`: in-Blender runner, host fixtures, probe extension                 |
|  [11]   | `<script>.py`, `<script>.py.lock`              | PEP 723 script requirements and their lock                                             |
|  [12]   | `products/developer/nx/python/`                | `@rasm/nx-python` plugin, `check`, `run` and `bench` executors, version actions        |
|  [13]   | `products/developer/nx/blender/`               | `@rasm/nx-blender` plugin, `pack`, `install`, `test-host` executors, `vendored.py`     |
|  [14]   | `.config/nx.json` `@rasm/nx-python` row        | Output, environment, and benchmark paths, `hostedManifests`, `typeCheckFiles`          |
|  [15]   | `.config/nx.json` `@rasm/nx-blender` row       | `outputPath`, `testSupport`, hosted `suites` outside `tests/<extension path>`          |
|  [16]   | `.config/nix/shells.nix`                       | Python environments, native libraries, Blender root                                    |
|  [17]   | `flake.lock`                                   | Forge revision, which decides every Nix tool and interpreter release                   |
|  [18]   | `.vscode/settings.json` `ruff.path`, `ty.path` | Editor binaries at `.cache/editor-tools/bin`                                           |

Generated paths, which Git ignores:

| [INDEX] | [PATH]                                         | [HOLDS]                                                                |
| :-----: | :--------------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `.venv`, `libs/python/blender/.venv`           | Synced environment of each uv root, `.nix` interpreter GC root         |
|  [02]   | `$XDG_CACHE_HOME/uv-abi/<store-name>`          | `uv` cache shared by shells using the same native Python build          |
|  [03]   | `.cache/.build/{ruff,mypy,pytest}`             | Checker caches, under `nx/` per uv root for mypy, per suite for pytest |
|  [04]   | `$XDG_CACHE_HOME/blender/wheels`               | Registry wheels every `pack` shares, named by SHA-256                  |
|  [05]   | `.cache/editor-tools`                          | Nix `ruff` and `ty` the editor runs                                    |
|  [06]   | `.cache/.build/uv/envs/<packages>/<toolchain>` | Nx environments per uv root and set of packages                        |
|  [07]   | `.cache/.build/blender/environments/<project>` | Environments of `test-host` and hosted `bench` per dependency group    |
|  [08]   | `.artifacts/uv/<project>`                      | Wheel and sdist of `build`                                             |
|  [09]   | `.artifacts/blender/<project>`                 | Extension archives of `pack`                                           |

Placement rules:
- Root `pyproject.toml` holds every checker and formatter table (`mypy`, `refurb`, `ruff`, `ty`, `vulture`, `pytest`, `tombi`)
- Blender root holds its own `[tool.uv]`, `[tool.ty]`, and `dev`, `test`, `bench` groups, as uv and ty read no table above a root
- Members hold `[tool.hatch.*]`, and `[tool.uv] cache-keys` beside a build hook
- Root `[dependency-groups]` groups third-party packages by field, with stubs beside runtimes
- Blender members name third-party packages directly, and Blender `dev` lists their stubs
- Locks hold every version, and a member states a lower bound only for a release whose API it uses, the reason in the row comment
- `rasm-records` states the bounds of `expression`, `msgspec` and `numpy` for every package depending on it
- Place Blender libraries in `libs/python/blender/<category>/<package>/`. This workspace selects the interpreter for uv, Ruff and ty
- Shared distributions use syntax and dependencies supported by both interpreters. `lazy import` is a syntax error on 3.13, so their modules name what they defer in `__lazy_modules__`
- Root `[tool.tombi]` formats and checks every TOML file of the repository, Python or not
- Use `docs/architecture/Python.md` for categories and distribution boundaries

## [02]-[TOOLCHAIN]

Sources of each tool and variable:

| [INDEX] | [SOURCE]                   | [SUPPLIES]                                                                                   |
| :-----: | :------------------------- | :------------------------------------------------------------------------------------------- |
|  [01]   | Environment `base`         | Nix `uv`, `CACHE_DIR`, `ARTIFACTS_DIR`, `TOMBI_CACHE_HOME`                                   |
|  [02]   | Environment `python-tools` | `blender_ext.py`, `BLENDER_BUILD_HASH`, Nix `ruff` and `ty`, Blender and Weston on Linux x64 |
|  [03]   | Environment `python`       | Root interpreter, native uv, root `.venv`, `fontspector`, `FOUNDRY_{CACHE,OUTPUT}_DIR`       |
|  [04]   | Environment `blender`      | Both interpreters, native uv, Blender `.venv`, `MAHAK_*`                                     |
|  [05]   | Environment `native-build` | CMake, Ninja, and pkg-config for sdists with C or C++ sources                                |
|  [06]   | Environment `fonts`        | `FONTCONFIG_FILE`                                                                            |
|  [07]   | Forge `python` row         | `UV_PYTHON_PREFERENCE`, `UV_CACHE_DIR`, `VIRTUAL_ENV`                                        |
|  [08]   | `editorTools` of `default` | Nix `ruff` and `ty` discover each workspace’s environment through `uv` and its project files |

Shells `default` and `release` require environment `python`, and shell `blender` replaces it with the Blender root's interpreters. Both environments require `python-tools`, as Nx infers, checks and packs extensions through `blender_ext.py` without Blender. Environment `blender` requires `dotnet`, as Nx evaluates every .NET project through MSBuild while it builds the graph of any target.

Nix and uv ownership:
- Forge pins uv, Ruff and ty in `modules/packages/pins.json`. Its nixpkgs input supplies CPython
- `uv.lock` files pin every Python package, including pytest plugins and the mypy, refurb, vulture, and ty releases Nx runs
- Ruff has no lock row, and every Ruff run uses the Forge release
- Each shell takes the newest nixpkgs CPython its root's `.python-version` and `requires-python` accept, and uv downloads no interpreter
- Shells of the Blender root add the repository root's interpreter as `python<minor>` alone, which PEP 723 scripts and `vendored.py` run on
- Shells put `.venv/bin` ahead of Nix tools: terminals, hk, and Nx run the lock's `ty`, and the editor runs Forge's `ty` from `editor-tools`
- Forge's native uv sets `CC`, `CXX`, `SDKROOT`, `MACOSX_DEPLOYMENT_TARGET`, `CMAKE_PREFIX_PATH`, `CPATH`, `LDFLAGS`, `PKG_CONFIG_PATH`, `HDF5_DIR`
- Both roots use the native libraries in `pythonBuild`. The default shell adds the font and geospatial libraries
- Forge wraps each interpreter with the native prefix on `DYLD_FALLBACK_LIBRARY_PATH` or `LD_LIBRARY_PATH`, and extension modules load flake libraries
- Native wheels can embed store paths. Forge keys `UV_CACHE_DIR` by the wrapped interpreter’s Nix store name, which includes the compiler, SDK, deployment target and native library identity
- `dev-setup uv` and `dev-setup blender` recreate the environment when the shell selects a different interpreter path, then run `uv sync --locked --no-active --all-packages`
- Each step registers `.venv/.nix` with Nix for the interpreter that `.venv/bin/python` actually runs. Removing the environment releases that root
- In a sandbox, Forge derives one setup step per uv root from its lock, workspace manifests and shell inputs
- Run `flakenv exec --dev-shell blender -- dev-setup blender` for Blender from the workspace root
- Steps sync only where the shell interpreter matches the root's `tool.uv.environments`, and ARM Linux gets interpreters and uv without `.venv`
- Changes to a root's `pyproject.toml` evaluate its shell again, and members of its uv workspace enter that shell
- Python, .NET and browser shells use `FONTCONFIG_FILE` to select the same store fonts and fontconfig rules on every host
- Forge’s `blender-daily` pin selects the newest main alpha commit shared by Linux x64 and Apple silicon. Its source supplies `blender_ext.py`
- Both Python environments export `BLENDER_BUILD_HASH` from that pin. On Linux x64 they supply Blender and Weston and set `BLENDER_BIN`. On macOS use the matching app through `BLENDER_BIN` or `blender` on `PATH`
- The host runner records the running Blender’s build hash in `session-exit.json`
- On a Mac switch, Forge runs `make python_stubs` with the pinned source and app and replaces `assets/sdks/blender/` with the stubs, reference and examples
- The reference records its commit in `sources.tsv`. Python analysis resolves `fake-bpy-module-latest` separately through the Blender workspace lock

## [03]-[MANIFESTS]

Library manifest, with its sources, `__init__.py`, and `py.typed` beside it, `<up>` the relative path from the project to the repository root:

```toml
# --- [PROJECT] --------------------------------------------------------------------------

[project]
name              = "rasm-<name>"
version           = "0.1.0"
description       = "<what the distribution is for>"
classifiers       = ["Private :: Do Not Upload"]
import-names      = ["rasm.<leaf>"]
import-namespaces = ["rasm"]
requires-python   = ">=<oldest minor it runs on>"

dependencies = [
    "<package>", # <reason of a bound, marker or extra>
]

# --- [BUILD_SYSTEM] ---------------------------------------------------------------------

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
- Name a distribution `rasm-<package>`, or `rasm-blender-<package>` when it imports Blender’s modules. Both import as `rasm.<package>`
- Sources sit beside `pyproject.toml` with no `src/` or package folder below the project
- `targets.wheel.sources` maps the folder to `rasm/<leaf>`. Declare imports and shared namespaces per [PEP 794](https://peps.python.org/pep-0794/)
- `exclude` drops every file and admits Python files, `py.typed` and each kind of data file a module reads. Naming unwanted files instead puts `PKG-INFO` and `.gitignore` of a source distribution into the wheel. `include` drops folders the root `.gitignore` names, as Hatchling reads its `/assets` as the `assets/` of the package
- `dev-mode-dirs` names a projection root with a link from the import path to the project. The editable `.pth` lists only that root
- Hatchling projection links are the editable form, as neither `uv_build` nor Hatchling exact editables map a folder to another import path. Both backends refuse a source folder outside the project
- Every import package holds `py.typed`, which mypy reads on siblings it reaches through their `.pth`
- Packaged members state the oldest Python they run on, which becomes wheel metadata and tag. The Blender root, its host runner, the nodes package and the command installed from that lock pin Blender’s minor
- Blender root `[tool.uv.sources]` rows `{ workspace = "../../.." }` select members of the outer workspace. uv finds sources by walking up from a member, so `products/cli/mahak` names its outer workspace dependencies in its own manifest
- `classifiers` holds `Private :: Do Not Upload`, and stub distributions add `Typing :: Stubs Only`, the classifiers `@rasm/nx-python` reads
- `[build-system]` names `hatchling` under the lower-bound rule of dependencies, and a build hook adds each package it imports and exact pins of its generator inputs
- Root `LICENSE` covers private members, which hold no `license`, `authors`, `readme`, `[project.urls]`, `LICENSE`, or `README.md`
- Members without `[build-system]` are virtual (suites, benchmarks, extensions): uv installs their dependencies and never builds them
- Keep dependencies in one alphabetical list. Comment a row when its bound, marker or extra needs a reason, or when the package name leaves its use open
- `[project.scripts]` points to the defining module's callable. Consumers import library operations from their defining modules
- `[project.entry-points]` declares plugins. Use explicit host loading for plugins that import modules only the host supplies
- Native stub builds use `hatch_build.py` to read bindings installed for the build interpreter and package their `-stubs` import directories
- `libs/python/graphics/imaging-stubs` belongs to the outer workspace. Blender installs it by path as a wheel tagged with the generating interpreter and owns its suite under `tests/libs/python/graphics/imaging-stubs`
- `*/*` in `libs/python/blender/pyproject.toml` takes in every package of every [category](architecture/Python.md#01-categories). Its `exclude` names the folders that hold no package

Blender extension manifests
- `blender_manifest.toml` beside a virtual `pyproject.toml` declares a Python-backed extension
- `blender_manifest.toml` holds `version` and `license`. The extension’s `pyproject.toml` states `version = "0.0.0"`, as uv builds a member to read a `dynamic` version
- Manifests a uv root owns state no `[build]` table, as `pack` derives it from the lock. They state `platforms` only to leave out a system the lock requires, where an extension is of no use without its library
- Manifests under `tests/`, or beside `test_*.py` or `bench_*.py`, are probes, which get no `install` or release

PEP 723 scripts outside the workspace:
- Executable scripts open with `#!/usr/bin/env -S uv run --no-config --locked --script`
- Every command locking, checking or running a script passes `--no-config`, as uv otherwise records the `[tool.uv]` around it in the lock
- Headers declare the root `requires-python`, unversioned dependencies with their stub packages, and `[tool.uv] prerelease = "allow"`
- Headers add `[tool.ty.*]` tables where a script's environment departs from root `[tool.ty]`
- `<script>.py.lock` beside each script holds its resolution

## [04]-[SETTINGS]

Settings in force that depart from tool defaults, root meaning `pyproject.toml`, Blender root `libs/python/blender/pyproject.toml`, and preview a `[tool.uv] preview-features` entry:

| [INDEX] | [SETTING]                                                  | [FILE]                 | [ENABLES]                                        |
| :-----: | :--------------------------------------------------------- | :--------------------- | :----------------------------------------------- |
|  [01]   | `requires-python`                                          | Root                   | Newest CPython minor `interpreters` holds        |
|  [02]   | `prerelease = "allow"`                                     | Both roots, PEP 723    | Prereleases of every package                     |
|  [03]   | Preview `workspace-metadata`, `workspace-list`             | Both roots             | `uv workspace metadata` and `uv workspace list`  |
|  [04]   | Preview `lockfile-format-check`                            | Both roots             | Locked checks refuse non-canonical locks         |
|  [05]   | Preview `lockfile-normalization`                           | Both roots             | Merged equivalent declarations in each lock      |
|  [06]   | Preview `detect-module-conflicts`                          | Both roots             | Clashing-module warnings                         |
|  [07]   | Preview `venv-safe-clear`                                  | Both roots             | `--clear` refuses folders without `pyvenv.cfg`   |
|  [08]   | Preview `lock-without-metadata`                            | Both roots             | Lock without `package.metadata` tables           |
|  [09]   | Preview `extra-build-dependencies`                         | Root                   | Build inputs added to one sdist's isolated build |
|  [10]   | `extra-build-dependencies`, `extra-build-variables`        | Root                   | `cmake` and `CXXFLAGS` of named sdists alone     |
|  [11]   | Preview `minimum-libc-version`                             | Blender root           | Linux glibc minimum of bundled wheels            |
|  [12]   | `environments`, `required-environments`                    | Both roots             | CPython platforms, and the oldest macOS of a pack |
|  [13]   | `default-groups = ["dev", "test"]`                         | Both roots             | Checkers and test plugins in every `.venv`       |
|  [14]   | `constraint-dependencies`                                  | Blender root           | Versions Blender bundles, wherever requested     |
|  [15]   | `[tool.uv.workspace] exclude`                              | Root                   | Blender members outside the outer workspace      |
|  [16]   | `strict`, `disallow_any_*`                                 | Root `[tool.mypy]`     | Strict checks ty lacks                           |
|  [17]   | `disable_error_code`, `enable_error_code`                  | Root `[tool.mypy]`     | Omit overlaps and faulty inferences              |
|  [18]   | `num_workers = "auto"`, `platform = "darwin"`              | Root `[tool.mypy]`     | Parallel mypy, one judged platform on every host |
|  [19]   | `enable_all`, `mypy_args = ["-n0"]`                        | Root `[tool.refurb]`   | Every FURB check over a serial mypy build        |
|  [20]   | `preview`, `select = ["ALL"]`                              | Root `[tool.ruff]`     | Every rule, preview rules included               |
|  [21]   | `per-file-target-version`                                  | Root `[tool.ruff]`     | Minor of folders and members below the root's    |
|  [22]   | `flake8-tidy-imports` `require-lazy`, `ban-lazy`           | Root `[tool.ruff]`     | PEP 810 `lazy import` of heavy packages          |
|  [23]   | `ban-relative-imports = "all"`                             | Root `[tool.ruff]`     | Full import paths outside Blender extensions     |
|  [24]   | `cache-dir`, `src`                                         | Root `[tool.ruff]`     | Cache in `.cache/.build/ruff`, first-party roots |
|  [25]   | `rules.all = "error"`, one run per `environments` platform | Both roots `[tool.ty]` | Errors by default with inference exceptions      |
|  [26]   | `project-manager` `uv`                                     | Both roots `[tool.ty]` | Preview rule `missing-direct-dependency`         |
|  [27]   | `respect-type-ignore-comments = false`                     | Both roots `[tool.ty]` | `ty: ignore` comments alone                      |
|  [28]   | `return-type-inference = "always"`                         | Both roots `[tool.ty]` | Inferred returns of unannotated functions        |
|  [29]   | `src.exclude`                                              | Root `[tool.ty]`       | Blender folders and templates outside root `ty`  |
|  [30]   | `environment.extra-paths`                                  | Blender `[tool.ty]`    | Extensions, their suites, and the probe          |
|  [31]   | `--disable-plugin-autoload` with `-p` rows                 | Root `[tool.pytest]`   | Named plugins alone                              |
|  [32]   | `--import-mode=importlib`                                  | Root `[tool.pytest]`   | Module names without `sys.path` edits            |
|  [33]   | `collect_imported_tests = false`                           | Root `[tool.pytest]`   | Tests collected from their defining module alone |
|  [34]   | `--disable-socket`, `--allow-unix-socket`                  | Root `[tool.pytest]`   | No network inside tests                          |
|  [35]   | `strict`, `filterwarnings`, `empty_parameter_set_mark`     | Root `[tool.pytest]`   | Strict markers, failing warnings and empty sets  |
|  [36]   | `parametrize_long_str_id_strategy = "disallow"`            | Root `[tool.pytest]`   | Long string parameters need explicit ids         |
|  [37]   | `cache_dir`, `timeout`, `tmp_path_retention_policy`        | Root `[tool.pytest]`   | Cache folder, deadline, failed-test folders      |

Tool behavior that decides where each setting sits:
- `ty` reads the first `[tool.ty]` above a file with no inheritance, and each root states `environment`, `project-manager`, `rules`, and `analysis`
- `ty` reads `~/.config/ty/ty.toml` beneath a root's tables, so each root states every setting a verdict depends on
- `mypy` walks up to `.git` past `pyproject.toml` files without `[tool.mypy]`, and one root table serves both roots
- `pytest` reads the first config above its arguments, and one root `[tool.pytest]` serves every suite
- `@rasm/nx-python` starts mypy, refurb and vulture in the folder of a member's nearest settings, and names refurb's manifest
- Ruff reads `requires-python` beside the `[tool.ruff]` it reads, so root `per-file-target-version` names each folder on an older minor than the root
- `@rasm/nx-python` passes mypy and refurb `--python-version` from the lowest minor of a member's `requires-python`, else its root's
- `ty` judges comparisons, callbacks and generics. `mypy` keeps the checks for `Any` in declarations, imports and returns, untyped calls and unused ignores
- `warn_unreachable` stays off because mypy treats live Blender lookups and the right operand of boolean expressions in result callbacks as unreachable
- `disable_error_code` names `import-not-found` over parent code `import`, leaving `import-untyped` active
- `follow_untyped_imports` reads Python packages that ship without `py.typed`. `untyped_calls_exclude` names unannotated dependencies, including the `pypdfium2` document constructor
- Settings name paths relative to their config folder (`.cache/.build/pytest`, `.cache/.build/ruff`), never a variable only the shell exports

## [05]-[TARGETS]

`@rasm/nx-python` infers projects from each `**/uv.lock` and its members:

| [INDEX] | [TARGET]             | [PROJECTS]                            | [RUNS]                                                         |
| :-----: | :------------------- | :------------------------------------ | :------------------------------------------------------------- |
|  [01]   | `check`              | Each uv root project                  | `uv lock --check`, `ty check` for each `environments` platform |
|  [02]   | `check`              | Member holding Python files           | `mypy`, `refurb`, `vulture` and its uv root's ty targets      |
|  [03]   | `upgrade`            | Each uv root project                  | `uv lock --upgrade` of the root and each script lock under it  |
|  [04]   | `build`              | Member with `[build-system]`          | `uv build --no-sources` into `.artifacts/uv/<project>`         |
|  [05]   | `install`            | Built member declaring scripts        | `uv tool install` at the versions its lock holds               |
|  [06]   | `nx-release-publish` | Versioned member without `Private ::` | `uv publish`                                                   |
|  [07]   | `test`               | Member with `test_*.py`, not hosted   | `pytest` from its uv root, `test-host` for a host's harness    |
|  [08]   | `bench`              | Member with `bench_*.py`, not hosted  | `pytest-benchmark` with group `bench`                          |
|  [09]   | `clean`              | Every member                          | `__pycache__`, each uv root's `.venv`                          |

`@rasm/nx-blender` infers projects from `**/blender_manifest.toml`, each owned by the uv root whose lock lists its folder or one above it as a member:

| [INDEX] | [TARGET]             | [PROJECTS]         | [RUNS]                                                           |
| :-----: | :------------------- | :----------------- | :--------------------------------------------------------------- |
|  [01]   | `pack`               | Extension          | Staged wheels, `blender_ext.py build` into `.artifacts/blender/` |
|  [02]   | `check`              | Extension          | `blender_ext.py validate`                                        |
|  [03]   | `install`            | Released extension | `blender --command extension install-file`                       |
|  [04]   | `nx-release-publish` | Released extension | Archive upload to `extensions.blender.org`                       |
|  [05]   | `test-host`          | Hosted suite       | `blender-pytest` over the packed archive                         |
|  [06]   | `bench`              | Hosted bench suite | Benchmarks inside Blender                                        |

Inference rules:
- Member checkers use `--frozen`. Each workspace checks its lock with `uv lock --check`. Ty and pytest use `--locked` so stale manifests stop the run
- Each graph reads a lock through one `uv workspace metadata` call. Locks lacking a member get a warning and no checker, test, or build target
- Tasks sync their environment through `uv sync` and start in it through `uv run --no-sync`, and uv's lock on it orders tasks sharing one
- Executors add the toolchain digest to the environment path at runtime. Nx hashes options for each project and its dependents
- Executor `check` runs the missed members of a batch in one process per command and gives each its own findings
- Syntax errors stop a process, and members they leave unchecked are skipped and run again
- Members join a process under the names others import them by, through their projection link, or by their path where nothing installs them
- Ty reads a linked member through its link too, as it takes one file under two paths for two modules. The member's folder is read again for `missing-direct-dependency` alone, which knows members by their folder. Findings name that folder
- Other packaged members run alone, as mypy refuses a file it finds under a second name
- Checkers share one environment of the workspace, mypy only where its settings turn `import-not-found` off
- Each uv root shares one mypy cache. Checks serialize writers and reserve the configured workers. Refurb parses serially without caching
- Batch tasks share an installation per selection and interpreter. Builds from source include compiler variables in that choice
- Vulture installs only its tool group where declared
- `typeCheckFiles` in `.config/nx.json` gives Blender's ty check the shared `ocio.py` fixture and the debugging templates, and their cache inputs
- Tasks without `environmentPath` use `--isolated`
- Each tool runs with the dependency group of its member or uv root whose closure holds it, and a tool outside every group gets no target
- Members holding `blender_manifest.toml` or reaching a local distribution holding one are hosted and get no `test` or `bench`
- Hosted suites at `tests/<extension path>` join `test-host` without configuration, and others need a `suites` row in `.config/nx.json`
- Hosted `bench` offers `gpu` for Cycles measurements and `viewport` for runs with a display
- Task hashes hold the lock, the interpreter version and projection link targets
- Locked runs (ty, pytest) add the platform, uv's version, each workspace manifest and `UV_*` variables deciding a resolution
- Pytest adds compiler variables where its environment compiles a package
- Mypy and refurb add the platform only where mypy's settings state none, so hosts share their results
- `build` hashes sources and manifests, and of members with a build hook or a compiling backend the interpreter, platform and compiler too
- `clean -c cache` removes the selected member’s environments, bytecode and tool caches, and on root `rasm` every environment, mypy and pytest cache
- `pack` reads local wheels from the `build` target of each package the extension reaches
- `clean` removes archives of every version of an extension, and `-c cache` adds environments of its hosted suite
- Use `docs/Nx.md` for hashing and selection rules every plugin shares

### [05.1]-[DIAGNOSTICS]

`hk check` fixes and formats selected Python files with Ruff. Outside uv members, hk runs mypy, Refurb and Vulture. For scripts with inline metadata, hk syncs the script lock and runs ty for each platform. Selecting a script lock selects its script for sync and type checks.

`nx check <member>` includes ty for the member's workspace. Use `nx affected -t check` to include affected consumers. The root targets `nx check rasm` and `nx check rasm-blender-workspace` check their locks and run ty. Each member owns its other diagnostics. The repository root also runs checks for other languages.

For a repository-wide Python pass, one owner runs the file checks and the Python targets once on the combined changes. Send each finding to the owner of its source.

```sh
hk check --all --glob '**/*.py' --glob '**/*.pyi' --glob '**/*.py.lock' --glob '**/pyproject.toml' --glob '**/blender_manifest.toml'
nx run-many -t check--uv check--ty-darwin check--ty-linux check--ty-win32 check--mypy check--refurb check--vulture check--blender
```

After repairs, give hk the edited paths. Group the changed members and affected consumers in one `nx run-many -t check -p <projects>` call. Keep the cache enabled. A member already requests its workspace's ty targets. Run `check--uv` on the owning root for lock changes.

### [05.2]-[COMMANDS]

- `nx test <suite>` / `nx test-host <suite>` -> runs a portable or hosted suite. The Blender harness selects a window for cases that request the `window` fixture, and cases with and without one run together
- `nx build <member>` / `nx pack <extension>` -> writes a wheel and sdist, or extension archives
- `nx upgrade rasm` / `nx upgrade rasm-blender-workspace` -> moves every version of the root or Blender lock and the script locks under it forward
- `uv run --project libs/python/blender --package <name> <command>` -> runs a command in a Blender root member from the repository root

## [06]-[TESTING]

Suites, support distributions, and Blender host runs:
- Test projects are virtual members at `tests/<source path>` named `<subject>-tests`, with `test_*.py` at project root and no `__init__.py`
- Shared fixture plugins sit in `tests/support/python/` distributions, and test modules import no other test module
- Leaf suites alone hold a `conftest.py`, and no ancestor `conftest.py` spans members of both roots
- Support distributions sit at `tests/support/python/<name>/` under namespace `rasm`, mapped as libraries
- Each root's `test` group installs `rasm-testing`, which holds heavy libraries in extras
- Pytest finds `rasm.testing.plugin` through `pytest11`, or through `-p rasm_testing` where autoload is off, as in the root settings. It loads the fixtures of `rasm-testing[bench]`, `[ocio]` and `[telemetry]` where their packages are installed
- `rasm.testing.plugin` layers profiles `default` and `thorough` on Hypothesis's own, and `--hypothesis-profile thorough` selects the wider one
- `blender-pytest` installs the archive in an isolated offline profile. Blender starts pytest with `-p rasm.blender_host.plugin`
- `test-host` launches pytest from an environment its suite owns, which later launches reuse. Each launch gets its own profile, `HOME`, and extensions
- On a GPU host, `nx test-host <suite> -- --blender-gpu` includes cases that request `gpu_backend`. Without that flag the harness deselects them. To repeat a failed case after a repair, append `-k <case>` to the pytest arguments
- A case that hangs without a window ends at its timeout. A watchdog ends Blender at twice that, which also stops a windowed one and cases blocked in native code. A fresh Blender runs the remaining cases. Measured sessions also have a default deadline
- `test-host` requires a pytest XML report with no skipped cases. It prints pytest's report with the output and native stack of each failed case. After a failure the evidence stays in the temporary folder its last line names
- Set `artifactsPath` or `BLENDER_TEST_ARTIFACTS` to keep the last run's evidence. `workers/<n>/` in it holds the log and native stack of each Blender, and the folders and scenes of its failed cases. `main/` holds the native stack and extension logs of the Blender that reports
- `test-host` divides a suite's cases among Blenders running at once, one per 2 threads of its weight and at most one per `test_*.py`, subfolders included. A case that ends its Blender fails alone
- Probe extension `tests/support/python/blender_host/probe_extension` hosts suites of libraries without an extension of their own
- Use `docs/benchmarks/python.md` for Python benchmarks

## [07]-[PUBLISHING]

Release rules:
- Built members with a static `version` are release projects, and `@rasm/nx-python` version actions write `version` in `pyproject.toml`
- `Private :: Do Not Upload` removes `nx-release-publish`, and every library holds it
- Members published to PyPI remove the `Private` classifier and add `license = "MIT"` and a `LICENSE` file, which Hatchling selects by default
- First PyPI release of a project needs a pending trusted publisher registered under its name
- `@rasm/nx-blender` version actions write `version` in `blender_manifest.toml`, and `BLENDER_EXTENSIONS_TOKEN` authenticates the upload
- Library wheels carry importable sources and `py.typed`. Native stub wheels carry generated `.pyi` files
- Packages that ship a native library link `libs/python/graphics/bindings/hatch_build.py`. `[tool.hatch.build.hooks.custom]` states its CMake projects, their configuration, the platforms they are packed on (`darwin-arm64`, `linux-x86_64`, `win32-amd64`), and the headers its listing comes from where nothing is built
- The native wheel includes `<library>.mtl4archive` when CMake built one. The queue looks beside each shader file or the library that embeds it. The `archives` folder of `NativeLibrary.open` stores pipelines the wheel lacks
- Packages of files alone, such as pictures a CMake project writes, link it too. They name those in `files` and leave out `headers`, and `platforms` where the files fit any. `configuration` names a preset for each system (`{ darwin = "xcode", linux = "release" }`) where none builds on all
- Nx schedules those builds on those platforms, and `uv build --wheel` in a checkout packs each library with what the build wrote beside it. Files keep the name of their project, as one library loads another by it, and `<project>-processor`, the library a project builds without Metal, takes it too
- Source distributions hold the listing and no library, so `uv build` makes the wheel for any platform out of them. In a release the first system by name (`aarch64-darwin` before `x86_64-linux`) makes both, whatever the order of `platforms`, and every other one adds its own wheel alone
- On release the Mac also packs the Windows x64 wheel of `rasm-textures` with `WHEEL_PLATFORM=win32-amd64` from the DLLs and listings the Linux cross build puts in `.artifacts/cmake/win-x64`. The same wheel supplies Material Studio on Windows
- An editable install gets the listing in its environment. Read it through `rasm.bindings.listing.installed`, as it lies apart from the modules there
- `uv build --no-create-gitignore` leaves the archive directory to the root ignore rules

Extension archives of `pack`:
- `pack` exports the owning lock to a pylock, omitting packages in the lock's `constraint-dependencies`, which Blender bundles
- `vendored.py` selects one wheel of each package by its tags for each platform `pack` builds, from the pylock or from the `build` outputs of a local package
- Local wheels tagged for a system win over an `any` wheel there, even when that system is too old for them. Files differing between platforms reach the archive of their own alone
- `requires-python`, `minimum-libc-version` and `platform_release` in `required-environments` set the oldest supported system for wheel selection. They follow our own libraries: macOS 27 is the deployment target of the Mac build, and glibc 2.34 the newest symbol version the Linux library reads
- Tag a wheel holding a native library `py3-none-<platform>`, as the library loads through a C interface. State the system the library needs (`macosx_27_0_arm64`, `manylinux_2_34_x86_64`), never the one that built it
- Packages without a fitting wheel stop `pack`, local ones included, as Blender builds no sdist. Tag `linux_x86_64` fits no platform, as it states no glibc
- `vendored.py` stages first-party wheel portions under the extension's private package, out of site-packages, and rewrites `import` statements
- `pack` keeps member `pyproject.toml` and `uv.lock` out of the stage and writes `platforms` and `wheels` into the staged manifest
- `pack` builds for the running platform, or every supported platform when the lock omits the host. `-c release` builds those a release makes on it
- A release packs each archive once. Every system the wheels of an extension name packs its own, and the first of them by name also those of the systems no wheel names. It makes the `any` wheels too, which those archives take in place of the library
- `--split-platforms` writes one archive per platform of an extension bundling wheels or reaching a local wheel tagged for a system, and other extensions get one archive
- Outputs of `pack` name archives of its version and platforms, as a cache hit leaves other files. State `outputs` beside another `platforms`
- `vendored.py` rewrites archives with fixed member order, times, and modes, so equal inputs give equal bytes

## [08]-[CHANGES]

Each sequence leaves the tree correct.

Add a library:
1. Create `libs/python/<category>/<name>/` holding `pyproject.toml` from the `[03]-[MANIFESTS]` template, `__init__.py`, and `py.typed`
2. For a Blender package, use `libs/python/blender/<category>/<name>/`
3. Link `.config/python/<distribution>/rasm/<package>` by relative path. For `rasm.nodes`, use `../../../../libs/python/blender/authoring/nodes`
4. Add `<distribution> = { workspace = true }` to its root's `[tool.uv.sources]`
5. For a distribution both roots install, declare `requires-python`, its folder in Ruff `per-file-target-version`, and a `{ workspace = "../../.." }` source where uv resolves the dependency
6. Run `uv lock` in each root it joins, then `dev-setup uv` or `dev-setup blender`, and commit manifests, link, and locks

Add a command-line product:
1. Create `products/cli/<name>/` with the library packaging layout and point `[project.scripts]` at the module that composes the command
2. Link the import package, declare its workspace source, and update the lock so Nx can infer `install`
3. For a product on Blender's minor (`products/cli/mahak`), name its folder in the root `exclude`, the root `[tool.ty.src] exclude` and Ruff `per-file-target-version`, and in the Blender root's `members`

Add a Blender extension:
1. Create `products/apps/blender/<name>/` holding `blender_manifest.toml` and a virtual `pyproject.toml` with `version = "0.0.0"`
2. Run `uv lock` in `libs/python/blender`, whose member globs cover `products/apps/blender/*`

Add a test suite:
1. Create `tests/<source path>/pyproject.toml`, virtual member `<subject>-tests` naming its subject, `pytest`, `rasm-testing[<extra>]`, and imports
2. Write `test_*.py` at the project root
3. For a hosted suite outside `tests/<extension path>`, add a `suites` row naming its manifest to `@rasm/nx-blender` in `.config/nx.json`
4. Run `uv lock` in the owning root and commit manifest and lock

Add a dependency:
1. For a root member, add the package to its field group in root `[dependency-groups]`, with its stub package beside it
2. For a Blender member, add its stub package to Blender `dev`
3. Name the package in each member importing it, with a lower bound only for a release whose API that member uses
4. For a package Blender bundles, pin its bundled version in Blender root `constraint-dependencies`
5. For an sdist failing to build, keep the package and add an `extra-build-dependencies` or `extra-build-variables` row scoped to it
6. Run `uv lock` in each root whose members changed and commit manifests and locks

Add a script:
1. Write the shebang and PEP 723 header from `[03]-[MANIFESTS]` at the top of `<script>.py`
2. Run `uv lock --no-config --script <script>.py` and commit script and lock

Change a setting:
1. Find its owner in `[01]-[LAYOUT]`, a root checker table for anything every member reads
2. Write `[tool.ty]` and resolution settings in each root that needs them
3. Write the departure alone, never a tool default
4. Run `uv lock` in each root after a `[tool.uv]` resolution change

Upgrade:
1. Run `nx upgrade rasm` for the root lock, its script locks, and every other catalog `rasm` holds, then `nx upgrade rasm-blender-workspace`
2. Match the standalone `imaging-stubs` build pin for `openexr` to the root lock
3. Update Blender’s bundled constraints, minimum Darwin release and `imaging-stubs` build requirements. Drop stub fixes that Blender now ships
4. Run `uv lock` in `libs/python/blender`
5. For a new Blender Python minor, move Blender root `requires-python` and Ruff `per-file-target-version`
6. In the same change, move shared lower bounds, the `rasm-testing` `ocio` extra marker, and both locks
7. For a new root Python minor, move root `requires-python`, script headers, and every lock
8. When the Forge revision moves Blender, commit the reference files the Mac switch generates in Rasm-Assets

## [09]-[TRAPS]

Cases that cost sessions time:
- `--preview-features` or `UV_PREVIEW_FEATURES` on one command -> list features in `[tool.uv] preview-features`, as either replaces that list
- `uv lock` fails on an empty `requires-python` intersection -> move the member pinned to Blender's minor below a `blender*` folder, or name it in the root `exclude` and the Blender `members`
- Lower bound of a shared distribution moved -> relock both roots in one change, as the other root's lock breaks
- One lock holds a package of a shared distribution at an older major version than the other -> state the bound in the distribution calling the newer API, and name the package in root `override-dependencies` where another one caps it (`tenacity`)
- Preview `resolution-inputs` or `build-lazy-imports` -> keep both out, as one rewrites the Blender lock format and the other breaks native sdists
- Setting reading `$CACHE_DIR` or another shell variable -> name a path relative to the config folder, as outside the shell a literal folder appears
- Remove `RUFF_CACHE_DIR` to use the root `cache-dir`. Set Hypothesis storage in `rasm.testing.plugin`
- Setuptools, `uv_build`, or Hatchling exact editables -> map through Hatchling and projection links, as the others leave litter or unresolved imports
- `include` with `targets.wheel.sources` key `""` -> keep `exclude`, `only-include` and key `"."`, as `include` ships a wheel without the folders `.gitignore` names and reports nothing
- `dev-mode-dirs` under `targets.wheel` -> use the shared `[tool.hatch.build]`, which Tombi accepts
- Tombi run by hand exits 0 on warnings -> pass `--error-on-warnings`, as hk does
- Windows checkout without Git symlinks -> enable `core.symlinks` before cloning, as links become files and imports fail after a clean `uv sync`
- Checkout moved -> run `dev-setup uv` and `dev-setup blender`, as `.pth` files hold absolute paths
- Material listing missing or old in `libs/python/blender/.venv` after a merge of native presets -> run `flakenv exec --dev-shell blender -- dev-setup blender`, as a sandbox syncs it for a changed lock, manifest or shell alone. Nx runs sync by themselves
- Arguments after `--` given to refurb -> set mypy options in `[tool.refurb] mypy_args`, as the arguments replace it and remove `-n0`
- Cache folder given to refurb -> set `MYPY_CACHE_DIR` to the null device, as refurb stores no module in it and builds each run from source
- Ruff or ty baseline in `~/.config` extended by the roots -> keep config in the repository, as checks fail before Home Manager deploys
- `[tool.ruff]` table in a member -> delete it, as root `requires-python` and `per-file-target-version` decide its minor
- `ty` reports `missing-direct-dependency` -> name the package in the importing member's own `dependencies`
- Editor and terminal `ty` disagree -> move the lock and the Forge revision together, as the editor runs Forge's `ty` and shells the lock's
- `debugpy` missing from a `dev` group -> keep it in both, as the root checks derang's injected script and Blender its skill template
- `PYTHONPYCACHEPREFIX` set -> unset it, as bytecode of deleted temporary environments piles up unpruned
- Linux arm64 wanted in `environments` -> keep it out, as no machine or runner uses it and its wheel rows bloat the lock
- Dependency from another member -> inspect `UV_PROJECT_ENVIRONMENT` and the package and group passed to `uv run`
- Wheel of a package Blender bundles packed -> add the package to `constraint-dependencies`, as the wheel shadows Blender's copy process-wide
- Dockerfile or `pylock.toml` per fixture in a support package -> start services from `infra/` programs or test containers
- `[tool.uv.sources]` row with a pattern -> write one row per local package, as uv reads no pattern
- `exclude = ["*.toml"]` beside member globs -> exclude folders, where `*` crosses `/`, as uv ignores file matches
- Shell fails with `devEnvs: no Python satisfies <project>` -> move the Forge revision to a nixpkgs holding a CPython that range accepts
