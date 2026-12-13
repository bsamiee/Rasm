# [PYTHON]

Division of Python into categories, uv workspace members, import packages, folders, and modules, and the public API each level exposes.

Use [File organization](../FileOrganization.md) for rules every language shares, and [Python](../Python.md) for manifests, uv roots, editable links, and publishing.

## [01]-[CATEGORIES]

Library paths read `libs/python/<category>/<package>/[<domain>/]<module>.py`, and host categories hold packages calling the host application's own API (`bpy`, `gpu`):
- Host categories hold the uv root and lock of the host's embedded interpreter, as one lock resolves every member against one `requires-python`
- Stub distributions sit in the category of the field their target library serves

| [INDEX] | [SMELL]                                                  | [REBUILD]                                       |
| :-----: | :------------------------------------------------------- | :---------------------------------------------- |
|  [01]   | Package in a host category calling no host API           | Package joins its field category                |
|  [02]   | Host API imported by a package outside its host category | Host calls move to a package of that category   |
|  [03]   | Separate uv root opened for no separate interpreter      | Root workspace member, extras confining imports |

## [02]-[PACKAGES]

Each package is one uv workspace member: one distribution, one `pyproject.toml`, and one import package at its folder's path:
- Optional dependencies take an extra that only the modules reading them import
- Packages split at the host boundary: a field's model sits in its field package, and calls of the host API on it sit in a host package importing it
- Programs (`[project.scripts]`) sit in products and tools, and a library declares none
- Member folders hold no nested member

Failures take one shape across packages:
- Packages whose operations fail declare one `<Concept>Reason` enum in root `errors.py`, `<Concept>` naming the package's concern
- `Fault`, `Faults`, and result accumulation sit once in the record model package every package builds on, `Fault.reason` taking any package enum

| [INDEX] | [SMELL]                                                             | [REBUILD]                                                  |
| :-----: | :------------------------------------------------------------------ | :--------------------------------------------------------- |
|  [01]   | Distribution split to isolate one dependency                        | Extra the modules reading that dependency need             |
|  [02]   | Reason enum per module, or an exception class per failure           | One reason enum in root `errors.py`                        |
|  [03]   | Host-free model in a host package, or host calls in a field package | Model in its field package, host calls in the host package |
|  [04]   | Library declaring `[project.scripts]`                               | Program moves to a product composing the library           |

## [03]-[NAMESPACES]

Distributions share one implicit namespace package, `<namespace>`, the one segment naming the repository, as PyPI and `site-packages` share one flat top-level space where field words (`typography`, `telemetry`) collide:
- Library import paths repeat the folder path below `libs/python/` (`<namespace>.<category>.<package>`), and moving category moves imports
- `<namespace>` and its category levels hold no `__init__.py`, as one regular package there ends the path scan and hides other leaves
- Every folder at and below a leaf holds `__init__.py`, as a namespace subpackage lets a second distribution add modules to the first's package
- Distribution folder is the import package, its modules beside `pyproject.toml` with no `src/` or `<namespace>/<category>/<package>/` below it
- Internal products, tools, and test support take `<namespace>.<project>`. A published product can own a top-level package matching its distribution name
- Extensions a host loads take the import path the host assigns from their id (`bl_ext.<repository>.<id>`), their folder named by that id

| [INDEX] | [SMELL]                                                                            | [REBUILD]                             |
| :-----: | :--------------------------------------------------------------------------------- | :------------------------------------ |
|  [01]   | Folder path and import path disagree (`<host>/extension/` as `<namespace>.<host>`) | Import path repeating the folder path |
|  [02]   | `src/`, or `<namespace>/<category>/<package>/` inside the member folder            | Modules at the member root            |
|  [03]   | `__init__.py` at the namespace or a category level                                 | Deleted, level left implicit          |
|  [04]   | Distributions adding modules to one leaf                                           | One distribution owning the leaf      |

## [04]-[ENTRY_FILES]

Package roots hold `pyproject.toml`, `py.typed`, `__init__.py`, `errors.py` where operations fail, and the module of the package's own concept:
- `__init__.py` marks a regular package and holds its docstring alone, beside hooks a host calls on a package it imports whole (`register`)
- Python runs every ancestor `__init__.py` before a submodule loads, so imports there load with each module and close cycles with modules reading them
- Consumers import each module at its path (`<namespace>.<category>.<package>.<domain>.<module>`), loading that module and its imports alone
- Programs start at a `[project.scripts]` callable in the module composing their command app
- `__main__.py` exists where `python -m` runs a program, holding one call of that callable

| [INDEX] | [SMELL]                                                                     | [REBUILD]                                            |
| :-----: | :-------------------------------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | `__init__.py` importing and listing module names (`render/__init__.py`)     | Docstring alone, consumers importing module paths    |
|  [02]   | `__init__.py` holding implementation beyond host hooks                      | Code moves to concept modules                        |
|  [03]   | `__lazy_modules__` or module `__getattr__` deferring re-exports             | Deleted with the re-exports                          |
|  [04]   | Host hooks re-exported from a forwarder module (`registration.py`)          | Hooks composed in `__init__.py`                      |
|  [05]   | Entry point naming a private module (`<namespace>.<product>._cli:app.meta`) | Module named for its concept without `_`             |
|  [06]   | `__main__.py` holding commands or domain logic                              | Commands in their modules, one call in `__main__.py` |

## [05]-[FOLDERS]

Folders are subpackages, each holding one domain of its package's field:
- Data files sit beside the module reading them through `importlib.resources`, 2 or more files of one kind in a folder under their plural
- Test doubles consumers use implement the package's `Protocol` under the name of what they are (`memory.py`)

| [INDEX] | [SMELL]                                                   | [REBUILD]                                                  |
| :-----: | :-------------------------------------------------------- | :--------------------------------------------------------- |
|  [01]   | `data/`, `assets/`, or `resources/` folder of mixed files | Files beside their reader, one kind's set under its plural |

## [06]-[MODULES]

Modules hold one concept whole, named in snake_case by the field's noun for it:
- Concepts are a record with its methods, a tagged union with its cases and matching functions, or an enum with its facts
- Modules holding a concept's kinds take its plural (`shapes.py` declaring a `Shape` union and its cases, `filters.py` of filter functions)
- Python loads a regular package over a module of the same stem, so a `<concept>.py` beside `<concept>/` never runs

| [INDEX] | [SMELL]                                                         | [REBUILD]                                           |
| :-----: | :-------------------------------------------------------------- | :-------------------------------------------------- |
|  [01]   | Class of static methods or `SimpleNamespace` grouping functions | Module-level functions, or methods of their record  |
|  [02]   | `<concept>.py` beside a `<concept>/` folder                     | Module moves into the folder under its concept name |

## [07]-[EXPORTS]

Each module's `__all__` is its export list, naming what it defines for other modules, and every module another module imports declares one:
- Each name has one import path, its defining module, and `__all__` lists names its module defines alone
- Readers import names `__all__` lists, and names left out stay private to their module with no `_`
- `__all__` holds one concept's names: its record or function, the cases consumers match, and companions consumers name apart
- Modules import their own import package relatively (`from .<module> import <Name>`) up to its root, as vendoring and host loading relocate it
- Modules import other packages by absolute path, each name as its module declares it

| [INDEX] | [SMELL]                                                           | [REBUILD]                                            |
| :-----: | :---------------------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | `__all__` listing an imported name                                | Readers import from the defining module              |
|  [02]   | `from .<module> import *`                                         | Named imports from the defining module               |
|  [03]   | `from <module> import <a> as <b>`, or `<b> = <a>` at module level | Name as declared, read through its module on a clash |
|  [04]   | Module another module imports declaring no `__all__`              | `__all__` naming what it defines for its readers     |
|  [05]   | Import of a name its module leaves out of `__all__`               | Name listed where readers need it, or reader rebuilt |
|  [06]   | Relative import past the import package root                      | Absolute path of the other package                   |

## [08]-[VISIBILITY]

Each scope has one mechanism, applied once at the narrowest scope covering every reader:

| [INDEX] | [SCOPE]  | [MECHANISM]                                                 |
| :-----: | :------- | :---------------------------------------------------------- |
|  [01]   | Function | Nested function, lambda, or local                           |
|  [02]   | Class    | `_name` attribute or method                                 |
|  [03]   | Module   | Name left out of `__all__`                                  |
|  [04]   | Package  | `_<concept>.py` module or `_<domain>/` folder siblings read |
|  [05]   | Public   | Module path and its `__all__`                               |

Underscores mark a name where no export list reaches it:
- Package-private modules hold steps that assume invariants public modules establish, and consumers reach that capability through public modules
- Modules inside a private folder, and names inside a private module, take no second marker
- Projects no other project imports (products, tools) mark no module private
- Suites import public module paths, and a case needing a private name marks capability a public module lacks

| [INDEX] | [SMELL]                                                             | [REBUILD]                                                     |
| :-----: | :------------------------------------------------------------------ | :------------------------------------------------------------ |
|  [01]   | `_` folder of `_` modules of `_` names (`render/_sessions/`)        | One marker at the narrowest scope, none where `__all__` hides |
|  [02]   | `_name` at module level beside `__all__`                            | Name unmarked, left out of `__all__`                          |
|  [03]   | `_module` whose names consumers import through `__init__.py`        | Public module consumers import at its path                    |
|  [04]   | Domain folder mixing `_` and public modules (`scene/_materials.py`) | Public modules, steps left out of `__all__`                   |
|  [05]   | Per-file ignore importing another first-party package's `_` name    | Name public in its package, or reader rebuilt                 |

## [09]-[NAMES]

Names derive from path and concept, each fact sitting in one place, with identifier casing from `docs/Naming.md`:

| [INDEX] | [NAME]            | [FORM]                                                                      |
| :-----: | :---------------- | :-------------------------------------------------------------------------- |
|  [01]   | Category          | Field term or host name in snake_case, one term across languages            |
|  [02]   | Package folder    | Concept word in snake_case, no category word                                |
|  [03]   | Import path       | `<namespace>.<category>.<package>`, `<namespace>.<project>` outside `libs/` |
|  [04]   | Distribution      | Import path in kebab case (`<namespace>-<category>-<package>`)              |
|  [05]   | Stub distribution | `<target>-stubs` folder and distribution, outside `<namespace>`             |
|  [06]   | Domain folder     | Field term in snake_case, plural for kinds of one concept                   |
|  [07]   | Module            | Concept noun in snake_case, plural for a concept's kinds                    |
|  [08]   | Errors            | `errors.py` declaring `<Concept>Reason`                                     |

| [INDEX] | [SMELL]                                                               | [REBUILD]          |
| :-----: | :-------------------------------------------------------------------- | :----------------- |
|  [01]   | Repository word or `<namespace>_` prefix on a module, folder, or name | Concept word alone |
