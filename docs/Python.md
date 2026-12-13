# [PYTHON]

uv workspace layout, typing, testing, benchmarking, and packaging of Python projects Nx manages.

## [01]-[WORKSPACE]

uv roots and the Python version each resolves:

| [INDEX] | [ROOT]                               | [PYTHON] | [HOLDS]                                                |
| :-----: | :----------------------------------- | :------- | :----------------------------------------------------- |
|  [01]   | `pyproject.toml`                     | 3.15     | Shared libraries, Foundry, Refurb, and their tests     |
|  [02]   | `libs/python/blender/pyproject.toml` | 3.13     | Blender libraries, stubs, Darkroom, and Blender suites |

Rules each uv root follows:
- Each root declares its interpreter constraint in `requires-python` and resolves dependencies in its own `uv.lock`
- Nix shells give uv the compiler, SDK, headers, and libraries for native wheels, and other tools keep each project's compiler settings
- Blender workspace members include external directories for Darkroom, hosted suites, and standalone imaging benchmarks
- Blender resolves shared Python 3.13 libraries through `{ workspace = "../../.." }`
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
license = "MIT"
requires-python = ">=<python>"
import-names = ["rasm.<name>"]
import-namespaces = ["rasm"]

[build-system]
requires = ["hatchling>=1.33"]
build-backend = "hatchling.build"

[tool.hatch.build]
dev-mode-dirs = ["<relative-path>/.config/python/rasm-<name>"]
exclude = ["*", "!*.py", "!py.typed"]
targets.wheel.only-include = ["."]
targets.wheel.sources = { "." = "rasm/<name>" }
```

- Each distribution owns its declared leaf in the implicit `rasm` namespace. The `rasm-extension` wheel owns `rasm.blender`
- Commit the directory symlink `.config/python/<distribution>/rasm/<leaf>` to the project folder. Hatchling adds its projection root to a `.pth` file
- Enable Git symlinks before checking out on Windows. `.gitattributes` marks the editable projections as directory links
- Editable installs see new and deleted modules through the symlink. Run workspace setup again after moving the checkout
- Entry points use installed names, for example `rasm = "rasm.refurb"`. Stub distributions map to the target name with suffix `-stubs`
- Copy [LICENSE](../LICENSE) into each distribution as a regular file, which Hatchling adds to the source archive and wheel metadata

Blender extension bundling:
- Blender installs wheels of every enabled extension into `extensions/.local/lib/python<version>/site-packages`, ahead of bundled packages
- `@rasm/nx-blender` verifies versions in dependency group `blender` against the lock and omits their wheels from each platform archive
- `vendored.py` checks the wheel’s declared import paths and stages local portions under the extension, rewriting their imports to match
- Blender loads extension roots as package `bl_ext.<repository>.<id>`, and extension modules import each other relatively
- Hosted tests enable installed release extensions before adding test dependencies and verify the origins of their vendored imports
- `pack` builds one archive per platform `blender_manifest.toml` declares

## [03]-[ENVIRONMENTS]

Workspace setup gives each uv root an editor environment, and Nx runs tools apart from it:
- Setup runs locked `uv sync` over every workspace member into the workspace's `.venv`, with default groups `dev` and `test`
- Setup links the interpreter at `.venv/.nix` as a garbage collection root, keeping it for the editor
- Each workspace's `tool.uv.environments` decides where setup syncs, and ARM Linux gets interpreters and uv with no workspace environment
- Nix supplies the CPython each `requires-python` selects, uv, Ruff, ty, and Tombi, and Blender loads the extension with its embedded CPython
- Nx runs Python tools in temporary environments with `uv run --isolated --no-default-groups`, selecting the task’s member, extras, and tool group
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
- `Typing :: Typed` and `Typing :: Stubs Only` classifiers have no reader

mypy and refurb configuration:
- `disable_error_code` names `import-not-found` rather than parent `import`, leaving `import-untyped` active
- `@rasm/nx-python` checks a physical package from its parent so mypy and refurb resolve its package root
- `refurb` passes `--explicit-package-bases --namespace-packages` and runs mypy in fine-grained mode without reading prior cache
- `MYPY_NUM_WORKERS` and `[tool.mypy] num_workers` stay unset because refurb's option parser drops findings and crashes under parallel mypy workers
- `@rasm/nx-python` passes mypy and refurb the lowest Python minor each member's `requires-python` admits

ty, ruff, and stubs:
- `@rasm/nx-python` runs `ty check` once per uv root over its workspace members and extra files, failing on warnings
- `ty` walks up to the first `[tool.ty]` or `ty.toml` with no inheritance, so each uv root restates `environment`, `project-manager`, and `rules`
- `ty` reads Python version from `requires-python` beside its table, and `src.exclude` keeps direct root `ty check` out of Blender roots
- `project-manager.project = "uv"` enables `missing-direct-dependency` under `all = "error"`
- `project-manager.script = "uv"` checks PEP 723 scripts in hk step `ty-scripts` after `uv lock --check`
- `ruff` reads `src` roots as first party, enforces `import-private-name` across siblings, and derives `target-version` from nearest `requires-python`
- Members add `[tool.ruff]` extending parent config only when `requires-python` or a rule differs, and hk passes `--force-exclude`
- Stubs install as PEP 561 packages with no `mypy_path`, `extra-paths`, or `stubPath`
- `pyopencolorio-stubs` generates `PyOpenColorIO-stubs` through `pybind11-stubgen` in `hatch_build.py`

## [05]-[TESTING]

pytest suites, support plugins, and Blender host suites:
- Test projects are virtual uv members under `tests/` matching source paths, never built or published
- Support packages under `tests/support/python/` join the PEP 420 namespace `rasm` using the same Hatchling mapping as libraries
- One root `[tool.pytest]` table configures every suite, as pytest reads only the first config above its path arguments
- Each uv workspace declares the pytest plugins root `addopts` loads in its `test` group
- `--import-mode=importlib` derives module names from package chains or rootdir-relative paths, preventing collisions across members
- Test modules cannot import each other, so shared fixtures sit in `tests/support/python/` packages in place of ancestor `conftest.py` files

PEP 420 support packages and `pytest11` plugin waterfall:

| [INDEX] | [PACKAGE]                           | [PYTHON]   | [PYTEST11_PLUGINS]                                                          |
| :-----: | :---------------------------------- | :--------- | :-------------------------------------------------------------------------- |
|  [01]   | `tests/support/python/testing`      | `>=3.13`   | `rasm_testing`, `rasm_hosting`, `rasm_telemetry`, `rasm_ocio`, `rasm_bench` |
|  [02]   | `tests/support/python/blender_host` | `==3.13.*` | `rasm_blender_host` (`rasm-blender-pytest`, `rasm.blender_host.bench`)      |

- `rasm.testing.plugin` registers Hypothesis profiles (`default`, `ci`, `thorough`) and loads optional plugins when their extras exist in the venv
- `rasm-testing` keeps base dependencies free of heavy libraries and isolates extras `arrays`, `fonts`, `hosting`, `ocio`, and `telemetry`
- `rasm-blender-host` passes `-p rasm_blender_host` and `-c <root pyproject.toml>` so temporary Blender folders inherit root pytest settings
- No ancestor `conftest.py` crosses the Python 3.15 and Blender 3.13 boundary; only leaf suites with local fixtures keep `conftest.py`

Targets of Python and Blender suites:
- `test` runs pytest suites in locked uv environments
- `test-host` runs `test_*.py` in isolated Blender processes, and `-c ui` runs `blender_ui` cases in a visible Blender window

## [06]-[BENCHMARKS]

Python benchmark suites sit under `tests/benchmarks/python/{libraries,imaging,blender/{extension,darkroom}}/` without `fixtures/` adapters:
- `@rasm/nx-python` loads `benchPlugins` from `nx.json` and `memray` off Windows, and pins `PYTHONHASHSEED=0` and single-thread native libraries
- `bench` runs `bench_*.py` cases, inside Blender for suites under `tests/benchmarks/python/blender/`
- `-c memory` checks `limit_memory` and `limit_leaks` marks through `pytest-memray`, without timing or a baseline

## [07]-[PUBLISHING]

Build, versioning, and upload rules:
- Every packaged member is a release project carrying `license = "MIT"`, and classifier `Private :: Do Not Upload` disables PyPI uploads
- `nx build <project>` runs `uv build --no-sources`, building wheels from source distributions by default

Archive contents:

| [INDEX] | [CONTENT]                     | [WHEEL] | [SDIST] | [REASON]                                    |
| :-----: | :---------------------------- | :------ | :------ | :------------------------------------------ |
|  [01]   | Import package modules        | Yes     | Yes     | Build backend maps declared package files   |
|  [02]   | `py.typed`                    | Yes     | Yes     | Sits in module folder                       |
|  [03]   | License notice                | Yes     | Yes     | `LICENSE` discovery                         |
|  [04]   | Readme file                   | No      | If set  | `readme` supplies metadata long description |
|  [05]   | `pyproject.toml`              | No      | Yes     | Defines the source distribution build       |
|  [06]   | Tests, `uv.lock`, other files | No      | No      | Outside module folder                       |

- `@rasm/nx-python` versions Python packages in `pyproject.toml`, and `@rasm/nx-blender` versions Darkroom in `blender_manifest.toml`
- First PyPI releases need a pending trusted publisher registered under the project name
