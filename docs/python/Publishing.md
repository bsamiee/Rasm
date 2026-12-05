# [PUBLISHING]

Wheel and source distribution builds of the Python packages Nx releases.

## [01]-[PRINCIPLES]

Rules every packaged member follows:
- Every packaged member is a release project
- Classifier `Private :: Do Not Upload` disables publishing to a Python package index
- Builds run `uv build --no-sources`
- By default, `uv build` builds the wheel from the source distribution
- `uv_build` requires the module folder and any file a manifest declares through `readme` or `license-files`

## [02]-[LICENSES]

The wheel packages in `libs/` and `products/` declare `license = "MIT"` in `pyproject.toml`. Their wheels and source distributions carry the SPDX expression in package metadata. Standalone distributions of these archives also need the [repository notice](../../LICENSE).

`license-files` globs resolve inside the project folder. Each match becomes a `License-File` metadata entry and appears in both archives.

## [03]-[CONTENTS]

Files each archive holds:

| [INDEX] | [CONTENT]                     | [WHEEL] | [SDIST] | [REASON]                                           |
| :-----: | :---------------------------- | :------ | :------ | :------------------------------------------------- |
|  [01]   | Import package modules        | Yes     | Yes     | `uv_build` packs every module folder file          |
|  [02]   | `py.typed`                    | Yes     | Yes     | Sits in module folder                              |
|  [03]   | License files                 | If set  | If set  | `license-files`                                    |
|  [04]   | Readme file                   | No      | If set  | `readme` supplies the metadata long description    |
|  [05]   | `pyproject.toml`              | No      | Yes     | `uv_build` adds rewritten manifest and its `.orig` |
|  [06]   | Tests, `uv.lock`, other files | No      | No      | Outside module folder                              |

Include and exclude rules:
- `source-exclude` applies to sdists and wheels, `wheel-exclude` to wheels alone, and defaults exclude `__pycache__`, `*.pyc`, and `*.pyo`

## [04]-[VERSIONING]

Version sources:
- `@rasm/nx-uv` versions each packaged member through its own `version-actions`
- `@rasm/nx-distribution` versions Darkroom, a Blender extension, in `blender_manifest.toml`

## [05]-[PUBLISH]

Upload routes and credentials:
- `uv publish` uploads by trusted publishing under `id-token: write` alone, to PyPI, or to the `publish-url` of the first `[[tool.uv.index]]` row holding one
- First PyPI releases register a pending trusted publisher under the project name
- `--dry-run` does everything but the upload
