# [PYTHON]

Division of Python into categories, packages, folders and modules, the entry each host loads, and the names each level exports.

Use [API design](../API.md) for what callers need from a package, [File organization](../FileOrganization.md) for rules every language shares, and [Python](../Python.md) for manifests, uv roots, editable links and publishing.

## [01]-[CATEGORIES]

Library paths read `libs/python/<category>/<package>/[<subject>/]<module>.py`. Packages on Blender's interpreter sit one level deeper, at `libs/python/blender/<category>/<package>/`.

- Category folders hold packages alone. They have no module, manifest or import name of their own
- Put work that needs no Blender session in a package importing none of Blender's modules, so products and suites run it anywhere
- Packages editing data-blocks, node trees or editors import `bpy` and take their calculations from a portable package
- Generated stub distributions can hold related native bindings and select build inputs by interpreter

| [INDEX] | [BLENDER_CATEGORY] | [RESPONSIBILITY]                                           |
| :-----: | :----------------- | :--------------------------------------------------------- |
|  [01]   | `application`      | IDs, RNA, registration, editors, assets and `.blend` files |
|  [02]   | `scenes`           | Lighting calculations and object, camera and world edits   |
|  [03]   | `authoring`        | Node trees, materials and compositor effects               |
|  [04]   | `imaging`          | Raster processing, Blender images and texture synthesis    |
|  [05]   | `rendering`        | Render queues, native output settings and render execution |

## [02]-[PACKAGES]

Each project is one distribution with one manifest and one import package, in a folder that holds no other project.

- Put a dependency some callers do without behind an extra. Import it in the modules that extra serves and nowhere else
- Take an optional first-party integration as a callable argument. The product imports the function, passes it and declares both packages
- Import a module one platform alone has inside that platform's branch (`if sys.platform == "darwin":`)
- Type members missing from a platform module's stubs with a `runtime_checkable` `Protocol`
- Declare `[project.scripts]` in products, tools and test support. Libraries declare none
- Write each member for the lowest interpreter its `requires-python` accepts. Use [language](../python/Python.md) for the forms of each interpreter

Failures take one shape across packages:
- `rasm.records.faults` holds the fault record, its general reasons and the operations combining results. Every package builds on them
- Packages with failures callers recover from differently declare one `<Concept>Reason` enum in root `errors.py`
- Operations passing on another package's failure keep its reason

| [INDEX] | [SMELL]                                                     | [REBUILD]                                               |
| :-----: | :---------------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | Distribution split to isolate one dependency                | Extra the modules reading that dependency need          |
|  [02]   | Reason enum per module, or an exception class per failure   | One reason enum in root `errors.py`                     |
|  [03]   | Calculation in a package that imports `bpy`                 | Calculation in a portable package, host calls beside it |
|  [04]   | Library declaring `[project.scripts]`                       | Program in a product composing the library              |
|  [05]   | `import_module("<namespace>.<package>")` for an integration | Callable argument the product supplies                  |

## [03]-[NAMESPACES]

Every first-party import starts with one shared namespace, `<namespace>.<package>`. The path is the package's registry identity spelled as an import, as unqualified names (`cli`, `records`) would clash in the one site-packages Blender shares across extensions.

- Only the import path and the distribution name hold the namespace. No folder, module, class, function or string repeats it
- Keep `<namespace>` an implicit namespace package, so Python finds packages of many distributions under it. Each distribution holds its package whole
- Leave categories out of import paths, so a package can change category without changing its readers
- Keep modules beside `pyproject.toml`. The build maps the project folder to `<namespace>/<package>/`
- Products, tools and test support take `<namespace>.<project>`. Tools published for other repositories can use their distribution name at top level
- Hosts name the extensions they load. Blender assigns `bl_ext.<repository>.<id>`, and the extension's folder takes that id

| [INDEX] | [SMELL]                                                      | [REBUILD]                            |
| :-----: | :----------------------------------------------------------- | :----------------------------------- |
|  [01]   | `src/` or `<namespace>/<package>/` inside the project folder | Modules at the project root          |
|  [02]   | `__init__.py` at the shared namespace level                  | Implicit namespace                   |
|  [03]   | Distributions adding modules to one package                  | One distribution holding the package |

## [04]-[ENTRY_FILES]

Package roots hold `pyproject.toml`, `py.typed`, `__init__.py`, `errors.py` where the package has failures of its own, and the module of its main concept.

### [04.1]-[INIT]

`__init__.py` marks a folder as a package and holds its docstring. Python runs every ancestor `__init__.py` before a submodule loads, so an import there loads with each module and can close a cycle.

Code belongs in it for these cases alone:
- Extension roots compose the entry their host calls
- Packages reading host state while they load call the host's setup first (`bpy.utils.expose_bundled_modules()` before `pxr` and `MaterialX`)

### [04.2]-[EXTENSION]

Blender imports the extension's root and calls its `register` and `unregister`. Each module lists what it adds, and the root composes those lists into one registration:

```python
from rasm.addons.registration.declarations import Registration

from . import sidebar
from .render import workflow

# --- [COMPOSITION] ----------------------------------------------------------------------

_registration = Registration(__name__, (*workflow.rows, *sidebar.rows))
register, unregister = _registration.register, _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
```

- Pass `__name__` of the root to the registration, as Blender keys preferences by it and `__package__` in a nested module names its subpackage
- Module bodies declare and register nothing. `register` acquires, and `unregister` releases in reverse
- Import the extension's own modules relatively, as its absolute name depends on the repository holding it. Import installed packages by full path

### [04.3]-[COMMAND]

`cli.py` composes a program and exports `app`, which `[project.scripts]` names. Name, summary and version come from the installed distribution:

```python
from importlib import metadata

from cyclopts import App

# --- [COMPOSITION] ----------------------------------------------------------------------

_PACKAGE = __name__.rpartition(".")[0]
_DISTRIBUTION = metadata.distribution(_PACKAGE)
(_CONSOLE,) = _DISTRIBUTION.entry_points.select(group="console_scripts", module=__name__)
app = App(name=_CONSOLE.name, help=_DISTRIBUTION.metadata["Summary"], version=_DISTRIBUTION.version)
app.command(f"{_PACKAGE}.commands:build", help="Compile the selected faces whose inputs changed.")

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["app"]
```

- Register each of a program's commands by path, so help and completion load no command module. State `help=`, as the summary is blank without it
- In a program with one command, import its function and call `app.default(<function>)`, which accepts no path
- Point the script at `app.meta` when process settings are read before the command, else at `app`
- Keep `__main__.py` for programs `python -m` runs. It holds one call of the app

| [INDEX] | [SMELL]                                                   | [REBUILD]                                       |
| :-----: | :-------------------------------------------------------- | :---------------------------------------------- |
|  [01]   | `__init__.py` importing and listing names of its modules  | Docstring alone, readers importing module paths |
|  [02]   | `__init__.py` holding implementation                      | Code in the module of its concept               |
|  [03]   | Module `__getattr__` or `__lazy_modules__` for re-exports | Both deleted with the re-exports                |
|  [04]   | Host entry forwarded from another module                  | Entry composed in the extension's `__init__.py` |
|  [05]   | Command body in `cli.py` or `__main__.py`                 | Command in the module of its subject            |
|  [06]   | Program name, summary or version as a literal             | Distribution metadata                           |

## [05]-[FOLDERS]

Folders are packages of one subject, each with an `__init__.py`.

- Keep a data file beside the module reading it through `importlib.resources`, and a set of one kind in a folder named by its plural
- Test doubles callers use implement the package's `Protocol` and take the name of what they are (`memory.py`)

| [INDEX] | [SMELL]                                                      | [REBUILD]                                            |
| :-----: | :----------------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | `data/`, `assets/` or `resources/` folder of mixed files     | Files beside their reader, one kind under its plural |
|  [02]   | `<concept>.py` beside `<concept>/`, which Python never loads | Module inside the folder                             |

## [06]-[MODULES]

Modules hold one concept whole: a record with its methods, a tagged union with its cases and the functions matching them, or an enum with its facts. Functions that all take the same first argument are methods missing from its type.

- Name the module for its concept, in the singular for one concept and the plural for a concept's kinds (`shapes.py` with a `Shape` union and its cases)
- Group independent functions in a module, never in a class of static methods or a `SimpleNamespace`

## [07]-[EXPORTS]

Each name has one definition and one import path, the module that defines it. Readers inside and outside the distribution import it from there.

In a library, every module ends with `__all__`:
- List each operation an outside caller can use, and each type of its signature that caller constructs, matches, implements or receives
- Judge a name by what a program outside this repository needs. Names nothing here reads can belong in the list
- Leave out a step of another operation. Names that differ by one input are one name with that parameter
- Write `__all__ = ()` in a module only its siblings read
- Names left out are internal to the distribution. Siblings can import them, as `__all__` limits a star import alone

In a product, only the module its host or script loads declares `__all__`, naming the entry. No outside project imports the rest.

Imports name the defining module by its full path (`from <namespace>.<package>.<subject>.<module> import <Name>`), inside the importing package too:
- Read a name through its module when imports clash (`from <namespace>.<package> import <module>`, then `<module>.<name>`)
- Build a string a framework resolves from `__name__`, as packing an extension moves its packages and rewrites `import` statements alone

| [INDEX] | [SMELL]                                              | [REBUILD]                                            |
| :-----: | :--------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | `__all__` listing an imported name                   | Readers importing from the defining module           |
|  [02]   | `from <module> import *`                             | Named imports from the defining module               |
|  [03]   | `from <module> import <a> as <b>`, or `<b> = <a>`    | Name as declared, read through its module on a clash |
|  [04]   | Library module declaring no `__all__`                | `__all__` naming what other distributions can use    |
|  [05]   | Import of another distribution's unlisted name       | Name listed at its definition, or reader rebuilt     |
|  [06]   | Public signature naming a type callers cannot import | Type listed beside its operation                     |
|  [07]   | Relative import in an installed package              | Full path from the namespace                         |

## [08]-[VISIBILITY]

Each scope has one mechanism. Apply it once, at the narrowest scope that covers every reader:

| [INDEX] | [SCOPE]      | [MECHANISM]                                                                |
| :-----: | :----------- | :------------------------------------------------------------------------- |
|  [01]   | Function     | Nested function, lambda or local                                           |
|  [02]   | Class        | `_name` attribute or method                                                |
|  [03]   | Module       | `_name` at module level                                                    |
|  [04]   | Distribution | Name left out of `__all__`, `_<concept>.py` module or `_<subject>/` folder |
|  [05]   | Public       | Module path and its `__all__`                                              |

One `_` covers everything beneath it:
- Mark a module private when its steps assume something public modules establish. Callers reach that capability through the public modules
- Modules inside a private folder and names inside a private module take no second marker
- Products and tools mark no module private, as no project imports them
- Suites import public module paths. Cases that need a private name show a capability the public module lacks

| [INDEX] | [SMELL]                                            | [REBUILD]                                     |
| :-----: | :------------------------------------------------- | :-------------------------------------------- |
|  [01]   | `_` folder of `_` modules of `_` names             | `_` on the folder alone                       |
|  [02]   | `_name` a sibling module imports                   | Name unmarked and left out of `__all__`       |
|  [03]   | Subject folder mixing `_` and public modules       | Public modules, steps left out of `__all__`   |
|  [04]   | Lint exception to import another package's `_name` | Name public in its package, or reader rebuilt |

## [09]-[NAMES]

Use [Naming](../Naming.md) for casing and word choice. Python projects also take these forms:

| [INDEX] | [NAME]                                   | [FORM]                             |
| :-----: | :--------------------------------------- | :--------------------------------- |
|  [01]   | Import path                              | `rasm.<package>`                   |
|  [02]   | Distribution                             | `rasm-<package>` in kebab case     |
|  [03]   | Distribution importing Blender's modules | `rasm-blender-<package>`           |
|  [04]   | Stub distribution                        | `<binding>-stubs`, `<field>-stubs` |
|  [05]   | Suite                                    | `<subject>-tests`                  |
|  [06]   | Failure reasons                          | `<Concept>Reason` in `errors.py`   |

Folders and import paths carry no host word, so `rasm-blender-materials` in `authoring/materials` imports as `rasm.materials`. `import-names` in the manifest states the path for each distribution.
