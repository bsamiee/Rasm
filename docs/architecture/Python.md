# [PYTHON]

`uv` workspace layout, PEP 420 `rasm.<domain>` namespace packages, submodule exports, dependency hygiene, and checks for `libs/python/`.

## [01]-[TAXONOMY]

Python libraries keep package files at `libs/python/<category>/<project>/`. Installed distributions share the implicit `rasm` namespace.

| [INDEX] | [PROJECT]                  | [IMPORT_PATH]     | [BOUNDARY]                  |
| :-----: | :------------------------- | :---------------- | :-------------------------- |
|  [01]   | `blender/extension`        | `rasm.blender`    | Blender API                 |
|  [02]   | `blender/imaging`          | `rasm.imaging`    | OCIO and OIIO image science |
|  [03]   | `blender/rendering`        | `rasm.rendering`  | Render queues and lighting  |
|  [04]   | `data/records`             | `rasm.records`    | Records, faults, and codecs |
|  [05]   | `runtime/cli`              | `rasm.cli`        | CLI invocation              |
|  [06]   | `runtime/telemetry`        | `rasm.telemetry`  | Logging and tracing         |
|  [07]   | `graphics/typography`      | `rasm.typography` | Font outlines and shaping   |
|  [08]   | `blender/opencolorio-stubs` | `PyOpenColorIO`   | Generated stubs             |

## [02]-[BOUNDARIES]

- Distribution names remain stable when import paths change
- Shared source must support every workspace interpreter that loads it
- Separate reusable domain code from host-specific integration

## [03]-[UV_WORKSPACES]

Repository Python code spans separate `uv` workspace roots (`uv.lock` and `libs/python/blender/uv.lock`) matched to interpreter constraints:
- Root `pyproject.toml` (`>=3.15`, `uv.lock`) owns general libraries in `data`, `graphics`, and `runtime`, CLIs, and tools
- Blender root `libs/python/blender/pyproject.toml` (`==3.13.*`, `libs/python/blender/uv.lock`) owns `bpy` libs, stubs, apps, and Blender suites
- Darkroom (`products/apps/blender/darkroom/`) is a `package = false` member of `libs/python/blender/pyproject.toml`, never a separate root
- Cross-workspace `>=3.13` libs (`rasm-records`, `rasm-telemetry`, Refurb, and test support) resolve via `{ workspace = "../../.." }`
- `@rasm/nx-python` isolates task envs at `.cache/uv-environments/<member>/<group>` (`--no-default-groups`); each workspace `.venv` supplies its editor environment
- Root `default-groups` activates `dev`, `test`, `bench`, and imported groups alone; speculative groups stay out to avoid eager `uv.lock` resolution
- Workspace members declare consistent lower-bound dependency pins (`expression>=6.0.1`) in place of mixing unqualified names and bounded specs

## [04]-[PACKAGE_LAYOUT]

Library source files sit directly in the project directory.

```text
libs/python/blender/imaging/
├── pyproject.toml
├── __init__.py
├── py.typed
├── color/
├── files/
├── geometry/
└── sampling/
```

- Setuptools maps the project root to its import package through `tool.setuptools.package-dir`
- Both workspace manifests select Setuptools strict editable mode for those mappings, which exposes the same package names through `.pth` files
- Library wheels include their `py.typed` marker in their exclusive import package
- Hatchling generates `PyOpenColorIO-stubs` from the locked native bindings
- Blender stages local wheels under the extension package and rewrites cross-distribution imports to that package

## [05]-[MODULE_EXPORTS]

Package APIs use focused public domain submodules in place of mega-barrel `__init__.py` dumps over `_private` trees:
- Small single-domain packages keep a thin root `__init__.py` with `__all__` under `[EXPORTS]`
- Multi-domain packages (`rasm.imaging`, `rasm.rendering`, `rasm.typography`, `rasm.blender`) expose domain submodules (`rasm.imaging.color`)
- Flattening multi-domain `_private` subpackages into one root `__init__.py` barrel is banned
- Leading underscores (`_helper.py`, `_name`) mark module-private internals in place of hiding an entire public domain behind one barrel
- Python 3.15-only packages use PEP 810 `lazy from` imports; `>=3.13` packages avoid eager heavy imports at package root

## [06]-[ERRORS]

Domain failures stay immutable, typed, and aligned across packages:
- `rasm.records` owns frozen fault primitives (`Fault`, `Faults`, `Outcome[T]` as `Result[T, Faults]`) on `msgspec.Struct(frozen=True)`
- Functions return `Option[T]` for absence and `Outcome[T]` for domain failures; exceptions stay at I/O boundaries via `catch(..., exception=OSError)`
- Reason enums use domain names without redundant `Failure` suffixes

## [07]-[ENFORCEMENT]

Checks verify typing, linting, formatting, dead code, and workspace layout with zero suppressions:

| [INDEX] | [CHECKER]                    | [ENFORCED_INVARIANTS]                                                                                 |
| :-----: | :--------------------------- | :---------------------------------------------------------------------------------------------------- |
|  [01]   | `ruff check` / `ruff format` | Strict lint set (`N` PEP 8 naming, `import-private-name`, purity, formatting)                         |
|  [02]   | `ty check`                   | Static type checking and `missing-direct-dependency` across each `uv` root                            |
|  [03]   | `mypy` / `vulture`           | `exhaustive-match`, `disallow_any_*`, `warn_unreachable`, unused private symbols                      |
|  [04]   | `refurb` (`rasm-refurb`)     | `FURB` checks and custom Rasm Python structural rules in `tools/refurb/`                              |
|  [05]   | `ast-grep`                   | `bpy`, `msgspec`, stdlib, and syntax rules in `tools/ast-grep/rules/python/`                          |
|  [06]   | `uv lock --check`            | Locked dependency consistency across both `uv` workspace roots (`uv.lock`, `libs/python/blender/`)    |
|  [07]   | `nx conformance:check`       | Workspace, test support, and Python package layout |
