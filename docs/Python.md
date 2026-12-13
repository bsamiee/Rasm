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
- Darkroom is a virtual member with `package = false`. Blender installs its extension ZIP
- Invoke uv from the repository root with `--project libs/python/blender --package <name>` to select an external Blender member
- Members without `[build-system]` are virtual: uv installs their dependencies and never builds them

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
- Keep a regular `LICENSE` in each distribution. Hatchling includes the notice in the source archive and wheel metadata

Blender extension bundling:
- Blender installs wheels of every enabled extension into `extensions/.local/lib/python<version>/site-packages`, ahead of bundled packages
- `@rasm/nx-blender` verifies versions in dependency group `blender` against the lock and omits their wheels from each platform archive
- `vendored.py` checks the wheel’s declared import paths and stages local portions under the extension, rewriting their imports to match
- Blender loads extension roots as package `bl_ext.<repository>.<id>`, and extension modules import each other relatively
- Hosted tests enable installed release extensions before adding test dependencies and verify the origins of their vendored imports
- `nx pack rasm-darkroom --platform=macos-arm64` builds one declared platform archive. Omitting the option builds every declared platform

## [03]-[ENVIRONMENTS]

Run the setup from the checkout root to create each workspace’s editor environment.

```sh
nix run .#setup -- uv
nix run .#blender-setup -- blender
```

- Each setup runs locked uv sync for all workspace members and installs the `dev` and `test` default groups into that workspace’s `.venv`
- Run `dev-setup uv` in the default shell or `dev-setup blender` in the Blender shell to sync the selected environment
- `dev-setup` registers the selected interpreter at `.venv/.nix`, which cleanup keeps for the editor
- Each workspace's `tool.uv.environments` decides where `dev-setup` offers sync, and ARM Linux gets interpreters and uv with no workspace environment
- Enter `nix develop .#blender` for manual Blender commands from the checkout root. Forge shells route Blender member directories through `flakenv`
- Nix supplies the matching CPython, uv, and native libraries. The default shell supplies Ruff, ty, and Tombi
- Nix-backed uv uses `UV_PYTHON_DOWNLOADS=never` and `UV_PYTHON_PREFERENCE=only-system`. Blender loads the extension with its embedded CPython
- Nx runs Python tools in temporary environments with `uv run --isolated --no-default-groups`, selecting the task’s member, extras, and tool group
- `@rasm/nx-python` checks lock consistency and runs ty at each workspace root
- Member checks use frozen resolution. Tests and benchmarks use locked resolution
- Keep exact manual syncs scoped to a separate `UV_PROJECT_ENVIRONMENT` if the workspace `.venv` needs to retain its editor packages
- `RUFF_CACHE_DIR` and `UV_CACHE_DIR` put tool caches inside `.cache/`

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
- `warn_unreachable`, `disallow_any_explicit`, `disallow_any_unimported`, and `strict_equality_for_none` sit beside `--strict`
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
- Root `addopts` sets `--disable-plugin-autoload` and `-p` for `rasm_testing`, `hypothesispytest`, `pytester`, `randomly`, `pytest_socket`, `timeout`
- `strict = true` enables every strictness option; `markers` declares `blender_ui`, `blender_subprocess`, `limit_memory`, and `limit_leaks`
- `cache_dir = "$CACHE_DIR/pytest"` holds cache for manual runs, and each uv workspace declares pytest plugins in its `test` group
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

Commands for Python and Blender test suites:
- `nx test rasm-imaging-tests` runs standalone Python pytest suites in locked uv environments, failing when collection finds zero cases
- `nx run rasm-extension-tests:test-host` and `nx run rasm-darkroom-tests:test-host` run `test_*.py` in isolated Blender processes
- `nx run rasm-extension-tests:test-host -c ui` runs `blender_ui` cases in a visible Blender window and checks JUnit reports in `.artifacts/blender/`
- `nx bench rasm-darkroom-bench` measures `bench_*.py` cases inside Blender
- Standalone imaging benchmarks use `nx bench rasm-imaging-bench` in the Blender workspace

## [06]-[BENCHMARKS]

Python benchmark suites sit under `tests/benchmarks/python/{libraries,imaging,blender/{extension,darkroom}}/` without `fixtures/` adapters:
- `@rasm/nx-python` loads `benchPlugins` from `nx.json` and `memray` off Windows, and pins `PYTHONHASHSEED=0` and single-thread native libraries
- `nx bench rasm-libraries-bench` and `nx bench rasm-imaging-bench` run `bench_*.py` and write JSON to `.artifacts/pytest-benchmark/<project>/`
- `-c memory` checks `limit_memory` and `limit_leaks` marks through `pytest-memray`, without timing or a baseline

## [07]-[PUBLISHING]

Build, archive contents, versioning, and upload rules:
- Every packaged member is a release project carrying `license = "MIT"`, and classifier `Private :: Do Not Upload` disables PyPI uploads
- `nx build <project>` runs `uv build --no-sources`, building wheels from source distributions by default
- Copy the [repository license](../LICENSE) into each standalone distribution as `LICENSE`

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
- `uv publish` authenticates through OIDC trusted publishing under `id-token: write` to PyPI or the first `[[tool.uv.index]]` `publish-url`
- First PyPI releases register a pending trusted publisher under the project name, and `--dry-run` verifies everything except upload
