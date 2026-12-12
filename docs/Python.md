# [PYTHON]

uv workspace layout, typing, testing, benchmarking, and packaging of Python projects Nx manages.

## [01]-[WORKSPACE]

Build backends and uv roots across the repository:
- Setuptools maps project-root sources to dotted `rasm.*` import names
- `uv_build` builds test support packages and Hatchling generates OpenColorIO stubs
- Siblings resolve through editable installs exposing import names their wheels expose

uv roots and the Python version each resolves:

| [INDEX] | [ROOT]                                          | [PYTHON]        | [HOLDS]                                               |
| :-----: | :---------------------------------------------- | :-------------- | :---------------------------------------------------- |
|  [01]   | `pyproject.toml`                                | 3.15            | Shared libraries, Foundry, Refurb, and their tests    |
|  [02]   | `libs/python/blender/pyproject.toml`            | 3.13            | Blender libraries, stubs, Darkroom, and Blender suites |

Rules each uv root follows:
- Roots state Python version in `requires-python` alone, and no root holds `.python-version` or `.python-versions`
- Blender workspace members include external directories for Darkroom, hosted suites, and standalone imaging benchmarks
- Blender resolves shared Python 3.13 libraries through `{ workspace = "../../.." }`
- Darkroom is a virtual member with `package = false`. Blender installs its extension ZIP
- Invoke uv from the repository root with `--project libs/python/blender --package <name>` to select an external Blender member
- Members without `[build-system]` are virtual: uv installs their dependencies and never builds them

## [02]-[MANIFESTS]

Library projects keep their package files beside `pyproject.toml`. Setuptools maps each project to a distinct import package.

```toml
[project]
name = "rasm-<name>"
version = "0.1.0"
description = "<description>"
license = "MIT"
requires-python = ">=<python>"
dependencies = ["<dependency>"]

[build-system]
requires = ["setuptools>=84.2.1,<85"]
build-backend = "setuptools.build_meta"

[tool.setuptools]
packages = ["rasm.<name>"]
package-dir = { "rasm.<name>" = "." }
include-package-data = false

[tool.setuptools.package-data]
"rasm.<name>" = ["py.typed"]
```

- List each importable subpackage in `packages` and keep its sources under the mapped project root
- Wheels join the implicit `rasm` namespace. The `rasm-extension` wheel owns `rasm.blender`
- Setuptools 84.2.1 leaves PEP 794 import metadata unsupported. Blender packing verifies the declared package mapping against the wheel's files
- Imaging, rendering, and typography expose their domains through modules under their import packages
- Entry point values use installed import paths, for example `rasm = "rasm.refurb"`
- Stub distributions use `<package>-stubs`. Refurb declares `readme` and `license-files` for its distribution
- uv enables Setuptools strict editable mode for project-root package mappings. Its `.pth` files expose generated package links to Python and the editor
- Run `uv sync --reinstall-package <name>` after adding files to an existing package

Blender extension bundling:
- Blender installs wheels of every enabled extension into `extensions/.local/lib/python<version>/site-packages`, ahead of bundled packages
- `@rasm/nx-blender` verifies the lock agrees with the owning workspace's host versions, then packs the other registry wheels by platform
- `vendored.py` stages local wheel portions declared by wheel metadata or the project package map and rewrites their imports relative to the extension
- Blender loads extension roots as package `bl_ext.<repository>.<id>`, and extension modules import each other relatively
- Hosted tests enable installed release extensions before adding test dependencies and verify the origins of their vendored imports
- Blender bundles MaterialX, OpenEXR, `pxr`, `opentimelineio`, `openvdb`, `oslquery`, and Imath without dist-info, so PyPI copies shadow them

## [03]-[ENVIRONMENTS]

Environments and tool sources for Python tasks:
- The flake supplies CPython 3.15, CPython 3.13 for Blender packaging and test tools, and the native build libraries
- Blender's embedded interpreter loads and exercises the installed add-on
- `@rasm/nx-python` runs root `check--python` (`uv lock --check` and `ty check`) with `uv run --locked`
- `@rasm/nx-python` runs member `check` (`mypy`, `refurb`, `vulture`) with `uv run --frozen`, and `test` and `bench` with `uv run --locked`
- Option `environmentPath` of `nx.json` places one environment per member and dependency group at `.cache/uv-environments/<member>/<group>`
- Nx stores checker and pytest caches beside the task environment
- `uv run --isolated` builds a temporary environment per run where `environmentPath` is absent
- Root tasks pass `--all-packages` and member tasks pass `--package <member>`
- Every task `uv run` passes `--no-default-groups` so task environments hold only required extras and tool groups
- Locked tasks fail when a manifest and its lock disagree, and Nx hashes workspace manifests into those task inputs
- `ruff` and `tombi` come from mise `[tools]` because hk invokes them over changed files
- Each workspace's `.venv` serves the editor and manual `uv run` commands
- Manual `uv run --exact --package <member>` without `UV_PROJECT_ENVIRONMENT` strips other packages from that workspace's `.venv`. The corresponding Nix shell setup restores the editor environment
- The Nix shell selects the workspace's CPython minor and uses uv with `UV_PYTHON_DOWNLOADS = "never"` and `UV_PYTHON_PREFERENCE = "only-system"`
- `RUFF_CACHE_DIR` and `UV_CACHE_DIR` keep caches inside `.cache/`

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
- `@rasm/nx-python` runs mypy and refurb from each member root, or its parent when the root holds `__init__.py`
- `@rasm/nx-python` passes `--cache-dir <environmentPath>/.mypy_cache` to mypy and `-- --cache-dir <environmentPath>/.refurb_cache` to refurb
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
- `rasm-opencolorio-stubs` generates `PyOpenColorIO-stubs` through `pybind11-stubgen` in `hatch_build.py`

## [05]-[TESTING]

pytest suites, support plugins, and Blender host suites:
- Test projects are virtual uv members under `tests/` matching source paths, never built or published
- Support packages under `tests/support/python/` join PEP 420 namespace `rasm` (`import-namespaces = ["rasm"]`, `module-root = ""`)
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
- `license-files` supplies notices for wheels and source distributions
- Standalone distributions of MIT archives require the [repository license](../LICENSE)

Archive contents:

| [INDEX] | [CONTENT]                     | [WHEEL] | [SDIST] | [REASON]                                       |
| :-----: | :---------------------------- | :------ | :------ | :--------------------------------------------- |
|  [01]   | Import package modules        | Yes     | Yes     | Build backend maps declared package files      |
|  [02]   | `py.typed`                    | Yes     | Yes     | Sits in module folder                          |
|  [03]   | License files                 | If set  | If set  | `license-files`                                |
|  [04]   | Readme file                   | No      | If set  | `readme` supplies metadata long description    |
|  [05]   | `pyproject.toml`              | No      | Yes     | Defines the source distribution build |
|  [06]   | Tests, `uv.lock`, other files | No      | No      | Outside module folder                          |

- `tool.setuptools.package-data` lists data files needed by the installed package
- `@rasm/nx-python` versions Python packages in `pyproject.toml`, and `@rasm/nx-blender` versions Darkroom in `blender_manifest.toml`
- `uv publish` authenticates through OIDC trusted publishing under `id-token: write` to PyPI or the first `[[tool.uv.index]]` `publish-url`
- First PyPI releases register a pending trusted publisher under the project name, and `--dry-run` verifies everything except upload
