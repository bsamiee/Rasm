# [PYTHON]

Package boundaries and dependency ownership for `libs/python/`.

## [01]-[TAXONOMY]

Python libraries keep package files at `libs/python/<category>/<project>/`. Each runtime library declares one import package under the implicit `rasm` namespace.

| [INDEX] | [PROJECT]                   | [IMPORT_PATH]     | [BOUNDARY]                  |
| :-----: | :-------------------------- | :---------------- | :-------------------------- |
|  [01]   | `blender/extension`         | `rasm.blender`    | Blender API                 |
|  [02]   | `blender/imaging`           | `rasm.imaging`    | OCIO and OIIO image science |
|  [03]   | `blender/rendering`         | `rasm.rendering`  | Render queues and lighting  |
|  [04]   | `data/records`              | `rasm.records`    | Records, faults, and codecs |
|  [05]   | `runtime/cli`               | `rasm.cli`        | CLI invocation              |
|  [06]   | `runtime/telemetry`         | `rasm.telemetry`  | Logging and tracing         |
|  [07]   | `graphics/typography`       | `rasm.typography` | Font outlines and shaping   |
|  [08]   | `blender/opencolorio-stubs` | `PyOpenColorIO`   | Generated binding stubs     |

## [02]-[BOUNDARIES]

- Distribution names remain stable when import paths change
- Shared source must support every workspace interpreter that loads it
- Keep reusable `bpy` integration in `rasm.blender`. Imaging and rendering run in standalone Python and resolve through Blender's `uv.lock`
- Each workspace member declares its direct dependencies
- Use [Python tooling](../Python.md) for uv workspaces, manifests, editable installs, and packaging

## [03]-[MODULE_EXPORTS]

- Single-domain packages export their API through root `__init__.py` and list it in `__all__` under `[EXPORTS]`
- Multi-domain packages expose each domain at its own public import path (`rasm.imaging.color`)
- Leading underscores mark private modules, subpackages, and names
- Library distributions use relative imports internally and declared import paths across distributions
- Use `lazy` where a module requires Python 3.15 or later. Keep Python 3.13 package roots free of imports that load optional dependencies

## [04]-[ERRORS]

- `rasm.records` owns frozen `Fault` records, nonempty `Faults` tuples, and `Outcome[T]` (`Result[T, Faults]`)
- Reason enums supply message templates. `Fault.of` renders subject and member to text and preserves the refused value or exception as `cause`
- Use the [functional guide](../functional/Python.md) for absence, failure, and exception handling

## [05]-[ENFORCEMENT]

| [INDEX] | [CHECKER]                    | [SOURCE]                                                                     |
| :-----: | :--------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | `ruff check` / `ruff format` | `[tool.ruff]` in each workspace `pyproject.toml`                             |
|  [02]   | `ty check`                   | `[tool.ty]` in each workspace `pyproject.toml`                               |
|  [03]   | `mypy`                       | `[tool.mypy]` in root `pyproject.toml`                                       |
|  [04]   | `vulture`                    | `[tool.vulture]` in root `pyproject.toml`                                    |
|  [05]   | `refurb`                     | `[tool.refurb]` in root `pyproject.toml` and custom rules in `tools/refurb/` |
|  [06]   | `ast-grep`                   | Rules in `tools/ast-grep/rules/python/`                                      |
|  [07]   | `uv lock --check`            | Each workspace `uv.lock`                                                     |
|  [08]   | `nx conformance:check`       | `tests-layout` rule for Python test support layout and import namespaces     |
