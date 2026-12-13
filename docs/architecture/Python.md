# [PYTHON]

Categories, distribution boundaries, and module layout of `libs/python/`.

## [01]-[CATEGORIES]

Distributions sit at `libs/python/<category>/<project>/` under these categories:

| [INDEX] | [CATEGORY] | [FIELD]                                                        |
| :-----: | :--------- | :------------------------------------------------------------- |
|  [01]   | `blender`  | `bpy` adapters and packages resolving through Blender's Python |
|  [02]   | `data`     | Records, faults, and codecs                                    |
|  [03]   | `graphics` | Font engineering                                               |
|  [04]   | `runtime`  | Command-line process entry and telemetry                       |

## [02]-[DISTRIBUTIONS]

Root `pyproject.toml` joins members through `libs/python/*/*`, and `libs/python/blender/` is its own uv root at Blender's interpreter:
- Sources sit at the project root under one `rasm` import leaf naming the distribution's concept, declared and mapped as [Python](../Python.md) states
- `bpy` calls sit in `rasm.blender` alone, and Blender's lock holds `libs/python/blender/` members with the Blender products, suites, and benchmarks
- Blender's uv root pins `requires-python` to Blender's bundled Python minor, which root distributions it loads must meet
- `rasm.records` holds `Fault`, `Faults`, and `Outcome`, and each distribution declares its reason enums beside its operations

## [03]-[MODULES]

Distributions expose their surface by import path:
- Single-domain distributions export from root `__init__.py` through `__all__`, and multi-domain ones expose each domain at its own import path
- Leading underscores mark modules, subpackages, and names private to their distribution
- Modules import their own distribution relatively and others by import path

## [04]-[ENFORCEMENT]

| [INDEX] | [CHECK]               | [REFUSES]                                                 | [SOURCE]                               |
| :-----: | :-------------------- | :-------------------------------------------------------- | :------------------------------------- |
|  [01]   | `import-private-name` | Private names imported across distributions               | `[tool.ruff.lint]` in `pyproject.toml` |
|  [02]   | `tests-layout`        | Support packages outside namespace `rasm` or project root | `nx.json` `conformance.rules`          |
