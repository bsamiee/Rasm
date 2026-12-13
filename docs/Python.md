# [PYTHON]

uv workspace layout, typing, testing, benchmarking, and packaging of Python projects Nx manages.

## [01]-[WORKSPACE]

uv roots and the Python version each resolves:

| [INDEX] | [ROOT]                               | [PYTHON] | [HOLDS]                                                |
| :-----: | :----------------------------------- | :------- | :----------------------------------------------------- |
|  [01]   | `pyproject.toml`                     | 3.15     | Shared libraries, Foundry, Refurb, and their tests     |
|  [02]   | `libs/python/blender/pyproject.toml` | 3.13     | Blender libraries, stubs, Darkroom, and Blender suites |

Rules each uv root follows:
- Each root resolves dependencies in its own `uv.lock`, and its `requires-python` is its members' Python
- Libraries both roots install (rasm-records, rasm-telemetry, rasm-testing, rasm-refurb) declare their own `>=3.13`
- Blender needs its own root because uv 0.13.15 enforces one intersected `requires-python` per workspace, a `[tool.uv.dependency-groups]` `requires-python` narrows one group alone, and `conflicts` separate dependencies, never interpreters
- Nix shells give uv the compiler, SDK, headers, and libraries for native wheels, and other tools keep each project's compiler settings
- Blender workspace members include external folders for Darkroom, the suites under `blender/` test folders, and the Blender test support package
- Blender resolves the shared libraries through `{ workspace = "../../.." }`
- Invoke uv from the repository root with `--project libs/python/blender --package <name>` to select an external Blender member
- Members without `[build-system]` are virtual: uv installs their dependencies and never builds them
- Darkroom is virtual, and Blender installs it from its extension ZIP

## [02]-[MANIFESTS]

Library projects keep their source files beside `pyproject.toml`. Hatchling maps the flat source directory to the import path declared in PEP 794 metadata.

```toml
[project]
name = "rasm-<name>"
version = "0.1.0"
description = "<description>"
classifiers = ["Private :: Do Not Upload"]
import-names = ["rasm.<name>"]
import-namespaces = ["rasm"]

[build-system]
requires = ["hatchling"]
build-backend = "hatchling.build"

[tool.hatch.build]
dev-mode-dirs = ["<relative-path>/.config/python/rasm-<name>"]
exclude = ["*", "!*.py", "!py.typed"]
targets.wheel.only-include = ["."]
targets.wheel.sources = { "." = "rasm/<name>" }
```

- Each distribution owns its declared leaf in the implicit `rasm` namespace. The `rasm-extension` wheel owns `rasm.blender`
- Commit the directory symlink `.config/python/<distribution>/rasm/<leaf>` to the project folder. Hatchling adds its projection root to a `.pth` file
- uv_build 0.13 maps no source folder to another import path (`module-name` names a physical folder below `module-root`), and Hatchling's exact editables map none either, so projection links stay
- Enable Git symlinks before checking out on Windows. `.gitattributes` marks the editable projections as directory links
- Editable installs see new and deleted modules through the symlink. Run workspace setup again after moving the checkout
- Entry points use installed names, for example `rasm = "rasm.refurb"`. Stub distributions map to the target name with suffix `-stubs`
- Root [LICENSE](../LICENSE) covers every member, so unpublished ones declare no `license`, `authors`, or `[project.urls]`

Blender extension bundling:
- Blender installs wheels of every enabled extension into `extensions/.local/lib/python<version>/site-packages`, ahead of bundled packages
- `@rasm/nx-blender` omits the wheels of the Blender root's `constraint-dependencies`, which hold each package at the version Blender bundles
- `vendored.py` checks the wheel’s declared import paths and stages local portions under the extension, rewriting their imports to match
- Blender loads extension roots as package `bl_ext.<repository>.<id>`, and extension modules import each other relatively
- Hosted tests enable installed release extensions before adding test dependencies and verify the origins of their vendored imports
- `pack` stages every selected wheel once, and `blender_ext.py build --split-platforms` writes one archive per platform of the owning lock's `required-markers`, keeping wheels by filename platform tag
- Pure-Python extensions build one archive, and `pack` keeps the member `pyproject.toml` out of the stage

## [03]-[ENVIRONMENTS]

Workspace setup gives each uv root an editor environment, and Nx runs tools apart from it:
- Setup runs locked `uv sync` over every workspace member into the workspace's `.venv`, with default groups `dev` and `test`
- Setup links the interpreter at `.venv/.nix` as a garbage collection root, keeping it for the editor
- Each workspace's `tool.uv.environments` decides where setup syncs, and ARM Linux gets interpreters and uv with no workspace environment
- Nix supplies the CPython each `requires-python` selects, uv, Ruff, ty, and Tombi, and Blender loads the extension with its embedded CPython
- Nx runs Python tools in temporary environments with `uv run --isolated --no-default-groups`, selecting the task’s member, extras, and tool group
- `@rasm/nx-python` option `environmentPath` switches tasks to hashed per-member environments synced with `--exact`, and `nx.json` leaves it unset
- `@rasm/nx-python` checks lock consistency and runs ty at each workspace root
- Member checks use frozen resolution. Tests and benchmarks use locked resolution

## [04]-[TYPING]

Checker ownership and marker rules:
- Each defect has one checker: ty runs every enabled rule in its `rules` table, and mypy runs only codes ty lacks
- One root `[tool.mypy]` table serves every uv root, as mypy walks up to `.git` past `pyproject.toml` files without one
- Every import package holds `py.typed`

`py.typed` reader behavior:

| [INDEX] | [CASE]                                         | [MARKER] | [REASON]                                                    |
| :-----: | :--------------------------------------------- | :------- | :---------------------------------------------------------- |
|  [01]   | Sibling member mypy reaches through its `.pth` | Required | `mypy` reads it as installed package, `import-untyped` else |
|  [02]   | Same sibling under ty or pyright               | Not read | Both resolve untyped packages from source                   |
|  [03]   | Stub-only `*-stubs` package                    | None     | Folder suffix `-stubs` marks it, `partial\n` partial stubs  |

- `mypy` silences errors inside installed packages so each sibling's errors report once, and siblings missing `py.typed` degrade to `Any`
- `@rasm/nx-python` reads `Typing :: Stubs Only` to keep stub distributions out of non-stub checker plugin inputs, and `Typing :: Typed` has no reader

mypy and refurb configuration:
- `disable_error_code` names `import-not-found` rather than parent `import`, leaving `import-untyped` active
- `@rasm/nx-python` checks a physical package from its parent so mypy and refurb resolve its package root
- `refurb` passes `--explicit-package-bases --namespace-packages` and runs mypy in fine-grained mode
- `@rasm/nx-python` sets refurb's `MYPY_CACHE_DIR` to `.cache/refurb`, apart from mypy's `.cache/mypy`, as refurb replaces `[tool.refurb] mypy_args` with any arguments after `--`
- `[tool.mypy] num_workers = "auto"` runs mypy in parallel, and `[tool.refurb] mypy_args = ["-n0"]` keeps refurb's build serial, as refurb reads module trees parallel workers leave empty
- `@rasm/nx-python` passes mypy and refurb the lowest minor of the member's own `requires-python`, else its uv root's

ty, ruff, and stubs:
- `@rasm/nx-python` runs `ty check` once per uv root over its workspace members and extra files, and ty exits 1 on warnings by default
- `ty` walks up to the first `[tool.ty]` or `ty.toml` with no inheritance, so each uv root restates `environment`, `project-manager`, and `rules`
- `ty` reads `requires-python` beside its table, `respect-type-ignore-comments = false` limits it to `ty: ignore`, and `src.exclude` names the category-level Blender folders
- `project-manager.project = "uv"` enables `missing-direct-dependency` under `all = "error"`
- `project-manager.script = "uv"` checks PEP 723 scripts in hk step `ty-scripts` after `uv lock --check`
- `ruff` reads `src` roots as first party, enforces `import-private-name` across siblings, and derives `target-version` from `requires-python` beside the `[tool.ruff]` table it reads
- Root `per-file-target-version` sets `py313` for every category-level `blender*` folder, and root `cache-dir` keeps the cache in `.cache/ruff`
- Members extend the root config only to read their own `requires-python`, and hk passes `--force-exclude`
- Rule exceptions sit in root `per-file-ignores`, and relative imports follow Ruff's default `parents`
- Stubs install as PEP 561 packages with no `mypy_path`, `extra-paths`, or `stubPath`
- `pyopencolorio-stubs` generates `PyOpenColorIO-stubs` through `pybind11-stubgen` in `hatch_build.py`

## [05]-[TESTING]

pytest suites, support plugins, and Blender host suites:
- Test projects are virtual uv members under `tests/` matching source paths, never built or published
- Support packages under `tests/support/python/` join the PEP 420 namespace `rasm` using the same Hatchling mapping as libraries
- One root `[tool.pytest]` table configures every suite, as pytest reads only the first config above its path arguments
- rasm-testing declares every pytest plugin root `addopts` loads, each uv root's `test` group installs rasm-testing, and `bench` adds `rasm-testing[bench]`
- `--import-mode=importlib` derives module names from package chains or rootdir-relative paths, preventing collisions across members
- Test modules cannot import each other, so shared fixtures sit in `tests/support/python/` packages in place of ancestor `conftest.py` files

PEP 420 support packages and `pytest11` plugin waterfall:

| [INDEX] | [PACKAGE]                           | [PYTHON]     | [PYTEST11_PLUGINS]                                                          |
| :-----: | :---------------------------------- | :----------- | :-------------------------------------------------------------------------- |
|  [01]   | `tests/support/python/testing`      | `>=3.13`     | `rasm_testing`, `rasm_hosting`, `rasm_telemetry`, `rasm_ocio`, `rasm_bench` |
|  [02]   | `tests/support/python/blender_host` | Blender root | `rasm_blender_host` (`rasm-blender-pytest`, `rasm.blender_host.bench`)      |

- `rasm.testing.plugin` layers `default` and `thorough` on Hypothesis's own `default` profile, and keeps Hypothesis storage in the pytest cache
- Hypothesis loads its own `ci` profile on CI runners, and `--hypothesis-profile` selects another
- Each extra's `pytest11` plugin loads when the extra's requirements are installed
- `rasm-testing` keeps base dependencies free of heavy libraries and isolates extras `arrays`, `bench`, `fonts`, `hosting`, `ocio`, and `telemetry`
- `rasm-blender-host` passes `-p rasm_blender_host` and `-c <root pyproject.toml>` so temporary Blender folders inherit root pytest settings
- No ancestor `conftest.py` crosses the Python 3.15 and Blender 3.13 boundary; only leaf suites with local fixtures keep `conftest.py`

Targets of Python and Blender suites:
- `test` runs pytest suites in locked uv environments
- `test-host` runs `test_*.py` in isolated Blender processes, and `-c ui` runs `blender_ui` cases in a visible Blender window

## [06]-[BENCHMARKS]

Python benchmark suites sit under `tests/benchmarks/python/{libraries,blender/{darkroom,extension,imaging}}/` without `fixtures/` adapters:
- `rasm_testing` loads `rasm_bench` where the `bench` extra is installed, and `@rasm/nx-python` loads pytest-benchmark, `memray` off Windows, and pins `PYTHONHASHSEED=0` and single-thread native libraries
- `@rasm/nx-python` sets pytest-timeout's deadline to zero where the pytest config declares `timeout`, and blocks the plugin elsewhere
- `bench` runs `bench_*.py` cases, inside Blender for suites that depend on a distribution holding a `blender_manifest.toml`
- `-c memory` checks `limit_memory` and `limit_leaks` marks through `pytest-memray`, without timing or a baseline

## [07]-[PUBLISHING]

Build, versioning, and upload rules:
- Every packaged member is a release project, and classifier `Private :: Do Not Upload` disables PyPI uploads
- Members published to PyPI add `license = "MIT"` and drop the `Private` classifier
- `nx build <project>` runs `uv build --no-sources`, building wheels from source distributions by default

Archive contents:

| [INDEX] | [CONTENT]                     | [WHEEL] | [SDIST] | [REASON]                                    |
| :-----: | :---------------------------- | :------ | :------ | :------------------------------------------ |
|  [01]   | Import package modules        | Yes     | Yes     | Build backend maps declared package files   |
|  [02]   | `py.typed`                    | Yes     | Yes     | Sits in module folder                       |
|  [03]   | Readme file                   | No      | If set  | `readme` supplies metadata long description |
|  [04]   | `pyproject.toml`              | No      | Yes     | Defines the source distribution build       |
|  [05]   | Tests, `uv.lock`, other files | No      | No      | Outside module folder                       |

- `@rasm/nx-python` versions Python packages in `pyproject.toml`, and `@rasm/nx-blender` versions Darkroom in `blender_manifest.toml`
- First PyPI releases need a pending trusted publisher registered under the project name
