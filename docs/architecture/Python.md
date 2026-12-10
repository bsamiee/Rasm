# [PYTHON]

`uv` workspace layout, PEP 420 `rasm.<domain>` namespace packages, submodule exports, dependency hygiene, and checks for `libs/python/`.

## [01]-[TAXONOMY]

Python libraries use 2-level paths, `libs/python/<category>/<package>/`, aligned with sibling languages in `libs/`. Every distribution installs under the single PEP 420 `rasm` namespace (`from rasm.<domain> import ...`).

| [INDEX] | [CATEGORY]      | [PACKAGES]                       | [IMPORT_PATH]                    | [BOUNDARY]                                     |
| :-----: | :-------------- | :------------------------------- | :------------------------------- | :--------------------------------------------- |
|  [01]   | `blender`       | `extension`, `opencolorio-stubs` | `rasm.blender`, `PyOpenColorIO`  | `bpy`-dependent SDK and OpenColorIO stubs      |
|  [02]   | `data`          | `records`                        | `rasm.records`                   | Frozen `msgspec` records, codecs, faults       |
|  [03]   | `graphics`      | `imaging`, `rendering`           | `rasm.imaging`, `rasm.rendering` | Zero-`bpy` OCIO/OIIO imaging and render queues |
|  [04]   | `observability` | `telemetry`                      | `rasm.telemetry`                 | Structured `structlog` logging and OTel        |
|  [05]   | `system`        | `cli`                            | `rasm.cli`                       | `cyclopts` CLI invocation and exit handling    |
|  [06]   | `typography`    | `fonts`                          | `rasm.typography`                | OpenType font shaping, outlines, and rules     |

Category vocabulary stays shared across `libs/` (`data`, `developer`, `documents`, `drawing`, `geometry`, `graphics`, `macos`, `messaging`, `network`, `observability`, `rhino`, `system`, `typography`, `ui`, `web`) with host domain `blender`. Category rules eliminate misplaced packages and mechanism buckets (`runtime`, `services`, `terminal`, `shared`, `common`, `utils`, `helpers`, `misc`, `types`, `internal`, `bridge`):
- `libs/python/runtime/` retires; `cli` moves to `system/cli` and `telemetry` moves to `observability/telemetry`
- Zero-`bpy` packages (`imaging`, `rendering`) move from `blender/` to `graphics/` with `requires-python = ">=3.13"`
- `typography` promotes from `graphics/typography` to top-level `libs/python/typography/fonts` (matching `libs/typescript/typography/typesetting`)
- Folder `blender/extension` avoids repeating `blender/` while publishing `rasm-blender` (`rasm.blender`)
- Stub distribution `pyopencolorio-stubs` emits `PyOpenColorIO-stubs`

## [02]-[PROMOTION]

Package restructuring follows interpreter, host-SDK, and domain boundaries:

| [INDEX] | [ACTION]        | [CONDITION]                                        | [EXAMPLE]                                              |
| :-----: | :-------------- | :------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Create category | Package enters an unrepresented shared domain      | CLI moves to `system/`, telemetry to `observability/`  |
|  [02]   | Promote nested  | Sub-domain matches a top-level shared category     | `graphics/typography` -> `typography/fonts`            |
|  [03]   | Split off host  | Package runs without `bpy` on Python 3.13 and 3.15 | `blender/{imaging,rendering}` -> `graphics/`           |
|  [04]   | Fold package    | Single-file package holds no distinct floor or dep | Merge into owning `rasm.<domain>` subpackage           |
|  [05]   | Dissolve folder | Subpackage holds one module (`x/x.py`)             | Lift module up one level inside `rasm/<domain>/`       |
|  [06]   | Rename package  | Folder or dist stutters or names a mechanism       | `rasm-extension` -> `rasm-blender`, `typography/fonts` |

## [03]-[UV_WORKSPACES]

Repository Python code spans separate `uv` workspace roots (`uv.lock` and `libs/python/blender/uv.lock`) matched to interpreter constraints:
- Root `pyproject.toml` (`>=3.15`, `uv.lock`) owns general libraries (`data`, `graphics`, `observability`, `system`, `typography`), CLIs, and tools
- Blender root `libs/python/blender/pyproject.toml` (`==3.13.*`, `libs/python/blender/uv.lock`) owns `bpy` libs, stubs, apps, and Blender suites
- Darkroom (`products/apps/blender/darkroom/`) is a `package = false` member of `libs/python/blender/pyproject.toml`, never a separate root
- Cross-workspace `>=3.13` libs (`rasm-records`, `rasm-telemetry`, `rasm-imaging`, `rasm-rendering`) resolve via `{ workspace = "../../.." }`
- `@rasm/nx-python` isolates task envs at `.cache/uv-environments/<member>/<group>` (`--no-default-groups`); root `.venv` serves editors and `mise`
- Root `default-groups` activates `dev`, `test`, `bench`, and imported groups alone; speculative groups stay out to avoid eager `uv.lock` resolution
- Workspace members declare consistent lower-bound dependency pins (`expression>=6.0.1`) in place of mixing unqualified names and bounded specs

## [04]-[PACKAGE_LAYOUT]

Python packages use `uv_build` flat PEP 420 namespace layout with zero `src/` or `internal/` directory:

```text
libs/python/graphics/imaging/
├── pyproject.toml
└── rasm/                    # NO __init__.py (PEP 420 implicit namespace)
    └── imaging/
        ├── __init__.py      # Thin package boundary, zero mega-barrel
        ├── py.typed
        ├── color/
        ├── files/
        ├── geometry/
        └── sampling/
```

Member `pyproject.toml` declares `authors`, `[project.urls]` (`Homepage`, `Source`, `Issues`), PEP 794 metadata, and `uv_build`:

```toml
[project]
name              = "rasm-imaging"
version           = "0.1.0"
description       = "Scene-linear image processing and colorimetry"
license           = "MIT"
classifiers       = ["Private :: Do Not Upload"]
requires-python   = ">=3.13"
import-names      = ["rasm.imaging"]
import-namespaces = ["rasm"]
dependencies      = ["numpy>=2.4.0"]

[build-system]
requires      = ["uv_build>=<version>,<<next minor>"]
build-backend = "uv_build"

[tool.uv.build-backend]
module-name = "rasm.imaging"
module-root = ""
```

Build and vendoring rules:
- `uv_build` with `module-root = ""` and `module-name = "rasm.<domain>"` builds wheels and in-process `.pth` editable installs without `src/`
- `hatchling` stays for packages requiring build hooks alone (`pyopencolorio-stubs` running `hatch_build.py` over `pybind11-stubgen`)
- `rasm/` namespace folders hold zero `__init__.py`; every leaf package includes `py.typed`
- `@rasm/nx-blender` `vendored.py` rewrites dotted `from rasm.<domain> import ...` imports when staging PEP 420 wheels under `stage/rasm/`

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
|  [07]   | `nx conformance:check`       | Target rules to add: `uv_build`, `module-root = ""`, `import-namespaces`, `py.typed`, zero `bpy` leak |
