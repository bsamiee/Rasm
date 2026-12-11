# [PYTHON]

uv workspace layout, typing, testing, benchmarking, and packaging of Python projects Nx manages.

## [01]-[WORKSPACE]

Build backends and uv roots across the repository:
- `uv_build` builds every package, and hatchling builds a package alone where a build hook or dynamic field needs it
- Siblings resolve through editable installs exposing import names their wheels expose

uv roots and the Python version each resolves:

| [INDEX] | [ROOT]                                          | [PYTHON]        | [HOLDS]                                               |
| :-----: | :---------------------------------------------- | :-------------- | :---------------------------------------------------- |
|  [01]   | `pyproject.toml`                                | Newest          | Shared libraries, CLI products, `tools/refurb`, tests |
|  [02]   | `libs/python/blender/pyproject.toml`            | Blender's minor | Blender libraries, OpenColorIO stubs, Blender suites  |
|  [03]   | `products/apps/blender/darkroom/pyproject.toml` | Blender's minor | Darkroom, `package = false`, Blender libraries        |

Rules each uv root follows:
- Roots state Python version in `requires-python` alone, and no root holds `.python-version` or `.python-versions`
- Blender code takes its own roots, as a member pinned to Blender's minor under repository root empties `requires-python` and `uv lock` fails
- Blender roots source shared libraries supporting Blender's minor through `{ workspace = "<path>" }` with their own root's sources
- Darkroom is its own root, as uv finds a workspace from parent folders alone and no Blender root is a parent of `products/`
- `uv`, mise, and `@rasm/nx-blender` pack reach Darkroom's lock from its own folder
- Members without `[build-system]` are virtual: uv installs their dependencies and never builds them

## [02]-[MANIFESTS]

Library `pyproject.toml` template:

```toml
[project]
name              = "rasm-<name>"
version           = "0.1.0"
description       = "<description>"
license           = "MIT"
authors           = [{ name = "<author>", email = "<email>" }]
classifiers       = ["Private :: Do Not Upload"]
requires-python   = ">=<python>"
import-names      = ["rasm.<name>"]
import-namespaces = ["rasm"]
dependencies      = ["<dependency>"]

[project.urls]
Homepage = "https://github.com/<owner>/<repository>/tree/main/<project path>"
Source   = "https://github.com/<owner>/<repository>"
Issues   = "https://github.com/<owner>/<repository>/issues"

[build-system]
requires      = ["uv_build>=<version>,<<next minor>"]
build-backend = "uv_build"

[tool.uv.build-backend]
module-name = "rasm.<name>"
module-root = ""
```

Fields every built package states:

| [INDEX] | [FIELD]             | [VALUE]                         | [REASON]                                         |
| :-----: | :------------------ | :------------------------------ | :----------------------------------------------- |
|  [01]   | `license`           | SPDX expression                 | Written as `License-Expression`                  |
|  [02]   | `authors`           | One row                         | Same owner on every release project              |
|  [03]   | `urls`              | `Homepage`, `Source`, `Issues`  | PEP 753 well-known labels                        |
|  [04]   | `version`           | Static                          | `uv_build` refuses `dynamic`                     |
|  [05]   | `module-root`       | `""`                            | `rasm/` folder sits in project folder, no `src/` |
|  [06]   | `module-name`       | `rasm.<name>`                   | `uv_build` derives `rasm_<name>` from name       |
|  [07]   | `import-names`      | `rasm.<name>`                   | PEP 794 row naming module `module-name` builds   |
|  [08]   | `import-namespaces` | `["rasm"]`                      | PEP 794 row naming namespace every package joins |
|  [09]   | `requires`          | `uv_build` bounded to its minor | Unbounded row warns on sdist builds              |

Distribution and import names:
- Packages take distribution `rasm-<name>` and import `rasm.<name>`, libraries, products, test support, and tool plugins alike
- `rasm/` holds no `__init__.py`, and every package joins one PEP 420 namespace `rasm`
- Namespace `rasm` prevents top-level collisions in Blender's shared extension `site-packages` and on PyPI
- PEP 561 stub distributions take `<package>-stubs`
- Plugins loaded by entry point name their `rasm.<name>` module (`rasm = "rasm.refurb"`)
- `uv_build` refuses a module root outside its project, so no project folder is itself an import package
- Entry `__init__.py` files forward public names and close on `__all__`, and private modules take a leading `_`
- Refurb plugin also declares `readme` and `license-files` for its own distribution

Editable forms per build backend:

| [INDEX] | [BACKEND]                            | [EDITABLE_FORM]                 | [SYS_PATH]                            |
| :-----: | :----------------------------------- | :------------------------------ | :------------------------------------ |
|  [01]   | `uv_build`, `module-root = ""`       | One `.pth` holding project path | Project folder and every folder in it |
|  [02]   | `hatchling`, `dev-mode-exact = true` | `editables` proxy modules       | Nothing mypy or ty resolve            |
|  [03]   | `setuptools`, any layout             | Import hook finder              | Nothing mypy, ty, or pyright resolve  |

- `dev-mode-exact` adds `Requires-Dist: editables`, which locks omit and `uv sync` never installs
- `ty` reads every path line of `site-packages/*.pth`, and mypy reads interpreter `sys.path` after `site` processes them
- `uv_build` builds editables in process, while hatchling runs a PEP 517 subprocess

Blender extension bundling:
- Blender installs wheels of every enabled extension into `extensions/.local/lib/python<version>/site-packages`, ahead of bundled packages
- `@rasm/nx-blender` `vendored.py` unpacks Darkroom's local wheels into staged extensions and rewrites absolute imports to relative imports
- Blender loads extension roots as package `bl_ext.<repository>.<id>`, and extension modules import each other relatively
- Blender bundles MaterialX, OpenEXR, `pxr`, `opentimelineio`, `openvdb`, `oslquery`, and Imath without dist-info, so PyPI copies shadow them

## [03]-[ENVIRONMENTS]

Environments and tool sources for Python tasks:
- `mise` exports each uv root's `.venv` as `VIRTUAL_ENV`, which ty and mypy rank first
- `@rasm/nx-python` runs root `check--python` (`uv lock --check` and `ty check`) with `uv run --locked`
- `@rasm/nx-python` runs member `check` (`mypy`, `refurb`, `vulture`) with `uv run --frozen`, and `test` and `bench` with `uv run --locked`
- Option `environmentPath` of `nx.json` places one environment per member and dependency group at `.cache/uv-environments/<member>/<group>`
- Tools a member declares run in `<member>/.venv`, with `.mypy_cache`, `.refurb_cache`, and `.pytest_cache` beside each environment
- `uv run --isolated` builds a temporary environment per run where `environmentPath` is absent
- Root tasks pass `--all-packages` and member tasks pass `--package <member>`
- Every task `uv run` passes `--no-default-groups` so task environments hold only required extras and tool groups
- Locked tasks fail when a manifest and its lock disagree, and Nx hashes workspace manifests into those task inputs
- `ruff` and `tombi` come from mise `[tools]` because hk invokes them over changed files
- Root `.venv` runs no Nx task and serves `pixi run --locked python`, editors, ty's language server, and manual `uv run`
- Manual `uv run --exact --package <member>` without `UV_PROJECT_ENVIRONMENT` strips other packages from `.venv`; `mise install` resyncs it
- `UV_PYTHON_PREFERENCE = "only-managed"` limits uv to managed Pythons, and `UV_PYTHON` stays unset so each root's `requires-python` resolves cleanly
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
|  [02]   | `tests/support/python/blender-host` | `==3.13.*` | `rasm_blender_host` (`rasm-blender-pytest`, `rasm.blender_host.bench`)      |

- `rasm.testing.plugin` registers Hypothesis profiles (`default`, `ci`, `thorough`) and loads optional plugins when their extras exist in the venv
- `rasm-testing` keeps base dependencies free of heavy libraries and isolates extras `arrays`, `fonts`, `hosting`, `ocio`, and `telemetry`
- `rasm-blender-host` passes `-p rasm_blender_host` and `-c <root pyproject.toml>` so temporary Blender folders inherit root pytest settings
- No ancestor `conftest.py` crosses the Python 3.15 and Blender 3.13 boundary; only leaf suites with local fixtures keep `conftest.py`

Commands for Python and Blender test suites:
- `nx test rasm-imaging-tests` runs standalone Python pytest suites in locked uv environments, failing when collection finds zero cases
- `nx run rasm-extension-tests:test-host` and `nx run rasm-darkroom-tests:test-host` run `test_*.py` in isolated Blender processes
- `nx run rasm-extension-tests:test-host -c ui` runs `blender_ui` cases in a visible Blender window and checks JUnit reports in `.artifacts/blender/`
- `nx bench rasm-darkroom-bench` measures `bench_*.py` cases inside Blender
- Standalone imaging scripts run through `uv run --locked --only-group imaging python <script>` from repository root

## [06]-[BENCHMARKS]

Python benchmark suites sit under `tests/benchmarks/python/{libraries,imaging,blender/{extension,darkroom}}/` without `fixtures/` adapters:
- `@rasm/nx-python` passes `-p rasm_bench` (and `-p memray` off Windows) and pins `PYTHONHASHSEED=0` and single-thread BLAS, OpenMP, and OIIO env vars
- `nx bench rasm-libraries-bench` and `nx bench rasm-imaging-bench` run `bench_*.py` and write JSON to `.artifacts/pytest-benchmark/<project>/`

Forward pytest-benchmark flags after `--` to name runs or save samples:

```sh
nx bench rasm-imaging-bench -- --benchmark-storage="$ARTIFACTS_DIR/pytest-benchmark/rasm-imaging-bench" --benchmark-save=baseline --benchmark-save-data
```

List and compare saved runs on matching hardware:

```sh
uv run --project libs/python/blender --locked --no-active --isolated --only-group bench \
  pytest-benchmark --storage "$ARTIFACTS_DIR/pytest-benchmark/rasm-imaging-bench" list
uv run --project libs/python/blender --locked --no-active --isolated --only-group bench \
  pytest-benchmark --storage "$ARTIFACTS_DIR/pytest-benchmark/rasm-imaging-bench" compare --between=mean 0001 0002
```

## [07]-[PUBLISHING]

Build, archive contents, versioning, and upload rules:
- Every packaged member is a release project carrying `license = "MIT"`, and classifier `Private :: Do Not Upload` disables PyPI uploads
- `nx build <project>` runs `uv build --no-sources`, building wheels from source distributions by default
- `uv_build` requires the module folder and files `readme` or `license-files` declare, writing `License-File` metadata into both archives
- Standalone distributions of MIT archives require the [repository license](../LICENSE)

Archive contents:

| [INDEX] | [CONTENT]                     | [WHEEL] | [SDIST] | [REASON]                                       |
| :-----: | :---------------------------- | :------ | :------ | :--------------------------------------------- |
|  [01]   | Import package modules        | Yes     | Yes     | `uv_build` packs every module folder file      |
|  [02]   | `py.typed`                    | Yes     | Yes     | Sits in module folder                          |
|  [03]   | License files                 | If set  | If set  | `license-files`                                |
|  [04]   | Readme file                   | No      | If set  | `readme` supplies metadata long description    |
|  [05]   | `pyproject.toml`              | No      | Yes     | `uv_build` adds rewritten manifest and `.orig` |
|  [06]   | Tests, `uv.lock`, other files | No      | No      | Outside module folder                          |

- `source-exclude` applies to sdists and wheels, `wheel-exclude` to wheels alone, and defaults omit `__pycache__`, `*.pyc`, and `*.pyo`
- `@rasm/nx-python` versions Python packages in `pyproject.toml`, and `@rasm/nx-blender` versions Darkroom in `blender_manifest.toml`
- `uv publish` authenticates through OIDC trusted publishing under `id-token: write` to PyPI or the first `[[tool.uv.index]]` `publish-url`
- First PyPI releases register a pending trusted publisher under the project name, and `--dry-run` verifies everything except upload
