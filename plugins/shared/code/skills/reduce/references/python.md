# [PYTHON]

Python targets hold `.py` and `.pyi` files under each uv root `git ls-files '*uv.lock'` lists and PEP 723 scripts beside their `.py.lock`, with `<uv-root>` naming each target's root, `<project>` uv member folder holding its `pyproject.toml`, `<package>` folder holding `__init__.py`, `<python>` root interpreter `<uv-root>/.venv/bin/python -I -W ignore`, `<paths>` touched files, `<dir>` session scratch folder, `<roots>` folders holding Python code, and `<config>` the folder holding the repository's checker configuration.

## [01]-[SKILLS]

| [INDEX] | [TARGET]            | [SKILLS]                                               | [CONDITION]                                     |
| :-----: | :------------------ | :----------------------------------------------------- | :---------------------------------------------- |
|  [01]   | Any Python          | `python:coding`, `python:expression`, `python:msgspec` | Every session, whatever target imports          |
|  [02]   | Boundary validation | `python:pydantic`                                      | Hand checks of untrusted input or settings      |
|  [03]   | Command line        | `python:cyclopts`                                      | Hand `sys.argv` or `argparse` parsing           |
|  [04]   | Telemetry           | `python:telemetry`                                     | Hand logging setup, `print` diagnostics, timers |
|  [05]   | Docstrings          | `python:document`                                      | Pass writing declarations                       |
|  [06]   | Blender             | `blender:coding`                                       | Imports `bpy`                                   |
|  [07]   | Blender add-on      | `blender:extensions`, `blender:interface`              | `register`, `Panel`, `Menu`, draw handlers      |
|  [08]   | Blender output      | `blender:nodes`, `blender:render`                      | `NodeTree`, `RenderSettings`, compositor        |
|  [09]   | Tests               | `code:test`                                            | Test suite, no Python testing skill             |

`python:coding` states anyio forms in its concurrency reference and numpy forms in its numerics reference, both read whole with it. Members take forms the lowest bound of their own `requires-python` accepts, else their uv workspace root's, and code Blender runs takes forms its bundled interpreter accepts.

## [02]-[SOURCES]

Python targets read core packages `expression`, `msgspec`, `anyio`, and `numpy` every session, their root interpreter's standard library, and Blender's RNA. Package reads, one command per step:
1. Version: release each uv root locks of each core package and each package step 11 adds, as uv roots can resolve one package to different releases
2. Guide: README each distribution's metadata holds, read whole, as wheels hold no agent guide, then its documentation URL through `search:web`
3. `expression`: inventory of every public module read whole, as its results, options, collections, and effects replace hand control flow
4. `msgspec`: inventory of every public module and each `.pyi` stub, as compiled `_core` states its signatures in stubs alone
5. `anyio`: inventory of every public module, for tasks, cancellation, streams, subprocesses, and file I/O coroutines do by hand
6. `numpy`: inventory of every public module, each module naming job's field (`numpy.linalg`, `numpy.random`, `numpy.fft`) read whole
7. Member: source of one member, compiled member signature from its `.pyi` stub through `search:code`
8. Standard library: `builtins`, `functools`, `itertools`, `operator`, `collections`, `enum`, `typing`, and job's module as inventory `<module>`
9. Host: each RNA property and function of `bpy.types` in installed Blender with enum identifiers, as a `bpy` wheel can trail it
10. Workspace: first-party files target imports, each read whole
11. Central manifest: dependency groups of each uv root whole, each package fitting target's job added to its project, its API read through step 3

```bash
uv tree --project <uv-root> --frozen --invert --depth 0 --package expression --package msgspec --package anyio --package numpy --package <dist>
<python> -c "import sys; from importlib.metadata import metadata; m = metadata(sys.argv[1]); print(m['Version'], *m.get_all('Project-URL') or (), m.json.get('description', ''), sep='\n')" <dist>
Inventory.write() { <python> -c "import importlib, pkgutil, sys; root = importlib.import_module(sys.argv[1]); print(root.__name__, *(m.name for m in pkgutil.walk_packages(getattr(root, '__path__', ()), f'{root.__name__}.') if not any(p.startswith('_') or p == 'tests' for p in m.name.split('.'))), sep='\n')" "$1" | xargs <python> -m pydoc > "<dir>/inventory-$1.txt"; }
export -f Inventory.write && parallel --halt now,fail=1 Inventory.write ::: expression msgspec anyio numpy <module> && rg -c '^    (class )?\w+\(|^ \|  \w+\(' <dir>/inventory-*.txt
rg -n '^(class|def) |^    def ' -g '*.pyi' "${ <python> -c 'import msgspec, os; print(os.path.dirname(msgspec.__file__))';}"
<python> -m inspect <module>:<qualname>
<python> -c "import sys; print(*sorted(sys.stdlib_module_names), sep='\n')"
blender --background --factory-startup --python-exit-code 1 --python-expr "import bpy; print(*(f'{n}\t{kind}\t{m.identifier}\t{\" \".join(i.identifier for i in getattr(m, \"enum_items\", ()))}\t{m.description}' for n in dir(bpy.types) for rna in [getattr(getattr(bpy.types, n), 'bl_rna', None)] if rna for kind, members in (('property', rna.properties), ('function', rna.functions)) for m in members), sep='\n')" | rg '\t(property|function)\t' > <dir>/inventory-bpy.tsv
ruff analyze graph <target> | jq -r '[.[]] | add | unique[]'
git ls-files '*uv.lock' && yq -p toml -oy '."dependency-groups"' <uv-root>/pyproject.toml && yq -p toml -oy '.project.dependencies' <project>/pyproject.toml
```

Reads hold by root:
- Interpreter: `<python>` reads release its root installs, as `uv pip list` reads the environment `VIRTUAL_ENV` names
- Installs beyond `[tool.uv] default-groups` take `uv sync --locked --group <name>` for one group or `--all-groups` for all
- Imports: inventories import each module, and modules missing optional dependencies print their error in inventory and stay unread
- Members: `<python> -m inspect` reads class members (`expression.core.option:Some.map`), as a union (`Option`) holds no members
- Blender: modules importing `bpy` load inside Blender alone, read through step 9 and `bpy-stubs`, `rna_enums` literals included

## [03]-[MAPPING]

Maps list what each target file declares and exports and who reads it, one command per step, each run once over `<paths>`:
1. Exports: `__all__` size per file and module-level names it omits, each traced to signatures of listed names
2. Name families: module-level names differing by case, underscore, plural, or joined builder word, each family read whole before judging it
3. Constants: upper-case module names with syntax references in the file, including reads inside nested scopes
4. Classes: instance fields, static methods, and methods per class, leads for namespace classes and data classes
5. Operations: module functions with first parameter taking a class their own file declares, each a lead for a member of the class
6. Importers: files importing each unit module, siblings in its distribution apart from other packages and applications
7. Text: sites spelling names as strings (`__all__`, `bl_idname`, `bpy.ops.<category>.<name>`, wire tags, entry points, `importlib`) and mentions
8. Like work: compare the target with sibling implementations across `<roots>`
9. Nesting: block depth per site past one level, deepest first, then local `def` depth per function

```bash
<python> -c 'import ast, collections, pathlib, sys, symtable
for path in map(pathlib.Path, sys.argv[1:]):
    source = path.read_text(encoding="utf-8")
    tree = ast.parse(source)
    body = tree.body
    classes = {s.name for s in body if isinstance(s, ast.ClassDef)}
    functions = [s for s in body if isinstance(s, (ast.FunctionDef, ast.AsyncFunctionDef))]
    scope = symtable.symtable(source, str(path), "exec")
    public = {s.get_name() for s in scope.get_symbols() if s.is_assigned() and not s.get_name().startswith("_")}
    exports = next((set(ast.literal_eval(s.value)) for s in body if isinstance(s, (ast.AnnAssign, ast.Assign))
                    and any(isinstance(t, ast.Name) and t.id == "__all__" for t in (s.targets if isinstance(s, ast.Assign) else [s.target]))), public)
    print(path, len(exports), sorted(public - exports), sep="\t")
    reads = collections.Counter(n.id for n in ast.walk(tree) if isinstance(n, ast.Name) and isinstance(n.ctx, ast.Load))
    for name in sorted(scope.get_identifiers()):
        if name.isupper() and scope.lookup(name).is_assigned():
            print(path, name, reads[name], sep="\t")
    for fn in functions:
        match [*fn.args.posonlyargs, *fn.args.args]:
            case [ast.arg(annotation=ast.Name(id=name)), *_] if name in classes:
                print(path, fn.name, name, sep="\t")' <paths>
ast-grep outline <paths> --items structure --view expanded --json=stream > <dir>/symbols.jsonl
jq -nr '[inputs | (.path | split("/") | last) as $f | .items[] | select(.name != "__all__") | {name, $f}] | unique
    | group_by(.name | ascii_downcase | sub("^_+"; "") | sub("^(make|run|to|from|new|create|build|get|with|as)_"; "") | sub("(_of|_for|_from|s)$"; "") | gsub("_"; ""))[]
    | select(length > 1) | "\(length)\t\(map("\(.name)@\(.f)") | join(" "))"' <dir>/symbols.jsonl | sort -rn
jq -r '.path as $p | .items[] | select(.symbolType == "class")
    | [.members[]? | select(.name | contains(".") | not)] as $m | ($m | map(select(.symbolType == "method"))) as $f
    | [($m | map(select(.symbolType == "field" and (.signature | test("ClassVar") | not))) | length), ($f | map(select(.signature | test("^@staticmethod"))) | length), ($f | length), $p, .name] | @tsv' <dir>/symbols.jsonl
ruff analyze graph --direction dependents <roots> | jq -r '[.[$ARGS.positional[]][]?] - $ARGS.positional | unique[]' --args <paths>
rg -nw '<name>' .
ruff check --select PLR1702 --config 'lint.pylint.max-nested-blocks=1' --output-format json <paths> |
    jq -r --arg r "$PWD/" '.[] | [(.message | capture("\\((?<n>[0-9]+) > ").n), (.filename | ltrimstr($r)), .location.row] | @tsv' | sort -rn
jq -r '.path as $p | .items[] | (.name, .members[]?.name) | select(contains(".")) | "\(split(".") | length - 1)\t\($p)\t\(.)"' <dir>/symbols.jsonl | sort -rn
```

Commands read by their own rules:
- Exports: read literal `__all__` declarations with `ast.parse`. Trace computed exports and types used in public signatures separately
- Families: class, its default instance, and its builder print as one family (`Clock`, `CLOCK`, `clock`), one concept under each name
- Classes: columns count fields (`ClassVar` none, `__slots__` one), static methods, and methods, `0` fields beside static methods marking a namespace
- Nesting: ruff `PLR1702` counts `if`, `for`, `while`, `try`, `with`, and `match` blocks, exiting 1 on sites past `max-nested-blocks`
- Closures: outline names local `def` by its enclosing path (`completed.held.kept`), a depth neither checker reads outside control flow

## [04]-[MECHANISMS]

Python binds every name at runtime in its module or class namespace, and classes are at once type, constructor, match pattern, and namespace. Most reductions remove a declaration by letting an existing object state it.

[NAMES]:
- Classes: class holds its constructors (`X.of`), defaults (`X()`), shared values (`ClassVar`), and derived facts (`@property`) under one name
- Modules: module is namespace of functions and values, `history.folder` reading as one concept where static-method classes restate it
- Public names: defining module's `__all__` lists names other distributions use, each at one import path
- Internal names: `__all__` omits names siblings alone import, and `_` marks names one file reads
- Imports: statements spell a defining module's installed path in full, and extensions a host names import their own modules relatively
- Keys: `__name__`, `__qualname__`, enum `.name`, `msgspec.structs.fields`, `__set_name__`, and `__init_subclass__` turn declared names into keys
- Enums: member value holds any object (data tuple `__init__` unpacks, `enum.member` callable), and iteration lists every member
- Decoding: `auto()` on `StrEnum` spells each member's lowercase name, and `X[name]` or `X(value)` reads members from boundary strings
- Verbs: functions name returned values by their operation's past participle (`accumulated`, `relinked`), a form naming passes keep

[RECORDS]:
- Generated: frozen `msgspec.Struct` generates `__init__`, equality, hash, `__match_args__`, `__replace__`, codec, and schema from its fields
- Copies: `msgspec.structs.replace` changes fields of one record, `msgspec.convert(<object>, T, from_attributes=True)` reads same-named fields
- Builtins: `msgspec.to_builtins` and `msgspec.structs.asdict` write record mappings, in place of dict literals spelling each field
- Shapes: `msgspec.inspect.type_info` lists fields with wire names, defaults, and bounds, and flag, column, and key lists derive from records
- Unions: `type Shape = Circle | Rect` over cases of one tagged base, folded by one `match` with class patterns, `@case` where no codec reads it
- Types: `typing.get_args` over the `__value__` of a `type` lists `Literal` or union members at runtime, `Self` and `type(self)` name the class
- Signatures: `**P` with `Concatenate`, `*Ts`, and `Unpack[TypedDict]` state wrapper parameters from their callee, `TypeForm` type arguments

[EXPRESSIONS]:
- Comprehensions: more than one `for` clause, walrus, and unpacking (`*hit.groups() for hit in hits`) build what loops append
- Folds: `functools.reduce` folds carried state, `itertools.accumulate` yields each state, `sum(start=)` and `math.prod` reduce numbers
- Totals: `max(default=)`, `min(key=)`, `any`, `all`, and `next(<iterator>, <default>)` read flags or extremes loops set
- Iteration: `itertools` (`groupby`, `pairwise`, `batched`, `product`, `starmap`) over index loops, `dict.fromkeys` for ordered unique keys
- Sets: mapping views compare as sets (`a.keys() - b.keys()`), and CPython folds set literals in `in` tests into one `frozenset` constant
- Callables: unbound methods (`str.casefold`), `operator` functions, and `partial` pass as themselves, `Placeholder` skipping positional arguments
- Getters: ty types `attrgetter` and `methodcaller` results as `Any`, and `lambda item: item.member` stays
- Dispatch: `match` with class, mapping, and sequence patterns and guards, `singledispatch` where another module registers classes
- Memoization: `cache` on zero-argument builders and `cached_property` hold values built once, in place of module globals first calls fill

[RESULTS]:
- Branches: `found.map(f).default_value(y)` replaces `f(...) if found.is_some() else y`, `merge()` a two-arm `match` over `Result[T, T]`
- Absence: `option.of_optional(table.get(key))` and `option.of_optional(try_downcast(kind, value))` replace `Some(...) if ... else NOTHING`
- Raises: `catch(f, exception=E)(arguments)` replaces `try` around one synchronous call returning `Error` from its handler
- Batches: `accumulated` and `paired` combine independent results, `Block.partition` splits and `choose` filters and maps in one pass
- Chains: `bind`, `pipeline`, and direct-style `@effect.result` generators flatten dependent steps nested local `def` closures hold
- State: `Block.unfold` grows chains from seeds, `Map.change` threads keyed state, and `Seq.try_pick` reads first matches lazily

[VERSIONS]:
- Releases: 3.15 adds `lazy` imports, `frozendict`, comprehension unpacking, and `TypeForm`, 3.14 `Placeholder` and `operator.is_not_none`

Host, checker, and codec rules bind where they read code, each read from its source or proved by one probe:
- Blender classes: classes Blender registers by type (`Operator`, `Panel`, `PropertyGroup`) stay classes holding `bpy.props` annotations
- Blender enums: identifiers come from `rna_enums` literals of `bpy-stubs`, module with no runtime object, imported under `TYPE_CHECKING`
- Blender writes: calls with host side effects (`animation_data_create()`, depsgraph tags) are writes, and reads guarding them stay
- Bounds: msgspec runs `Meta` constraints at decode and `convert` alone, and `__post_init__` checks of records code constructs stay
- Wire names: `tag=str.lower` and `tag=True` derive wire tags from class names, and class renames change wire tags unless `tag=` keeps them
- Variance: ty infers PEP 695 parameters of frozen `msgspec.Struct` invariant, and records read covariantly keep `TypeVar(..., covariant=True)`
- Generators: `yield` and `yield from` inside comprehensions raise `SyntaxError`
- Docstrings: none is redundant, as ruff `D` and `DOC` rules require one per declaration and `msgspec.json.schema` reads records' as `description`

## [05]-[PATTERNS]

Python code repeats patterns below, each a lead the map confirms before any rebuild:

| [INDEX] | [PATTERN]         | [LOOK_FOR]                                                           | [REBUILD]                                     |
| :-----: | :---------------- | :------------------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | Statement loops   | Loops appending, counting, or flagging for later reads, index loops  | Comprehension, fold, builtin, `itertools`     |
|  [02]   | Hand results      | `.is_some()` arms, `Some(v) if c else NOTHING`, one-call `try`       | Combinator, `of_optional`, `catch`            |
|  [03]   | Result batches    | Results appended before `accumulated`, `values, faults` lists        | `accumulated` over a generator, `partition`   |
|  [04]   | Namespace classes | No instance fields, `@staticmethod` members, `ClassVar` state        | Module functions and values                   |
|  [05]   | Loose operations  | Functions taking their file's own record first (`lattice_of`)        | Record method or property                     |
|  [06]   | Hand records      | `__init__` storing fields, `@dataclass`, `dict`, `X(a=y.a, b=y.b)`   | Frozen `msgspec.Struct`, `replace`, `convert` |
|  [07]   | Name families     | `X` beside `X_DEFAULT`, `x`, `x_of`, `make_x`, `x_` prefix           | One class with defaults and `X.of`            |
|  [08]   | Keyed constants   | `_WIDTH = Socket(key="width")`, name restating its string key        | Fields or members named as keys               |
|  [09]   | Case branches     | `X if self is M.A else Y`, `case "MIX":` arms, `isinstance` chains   | Member value, tagged union, class patterns    |
|  [10]   | Restated sources  | `Literal` of host identifiers, record copying host or package type   | `rna_enums` literal, source type              |
|  [11]   | Nested local defs | Local `def` holding another (`a.b.c`), each passed to `bind`         | Flat chain, tuple `match`, `effect.result`    |
|  [12]   | Public names      | Omitted type a listed signature names, imported name `__all__` lists | Listed by its defining module alone           |

Rebuilds skip code matching each condition:
- Row [02] -> entry points reading a result once through `match` stay
- Row [04] -> classes Blender registers or readers pass as values (`place=(History, key)`) stay classes
- Row [04] -> fieldless cases overriding static methods of their base (`MirrorBall` under `Panorama`) are union cases and stay
- Row [05] -> functions hosts or registries call by name, or reading each of their records alike, stay module functions
- Row [06] -> handle holders needing `field(compare=False, repr=False)` keep frozen `dataclass`, and services owning a resource keep their class
- Row [07] -> values of other types built from `X` (`Panel.of("clock", Clock())`) and functions doing other jobs keep their own names
- Row [08] -> keys hosts spell outside identifier rules (`"Standard Modal Map"`) stay one literal their readers share
- Row [09] -> identifiers Blender or wire formats spell keep their value, and arms computing different results over shared data stay one `match`
- Row [10] -> wire records differing from their domain record in names, units, or nesting stay
- Row [11] -> local `def` holding type parameters stay
- Row [12] -> names Blender or codecs read by name (`register`, operator functions) take no `_`, listed or not

## [06]-[TOOLS]

Tool behavior passes meet:
- Environments: `uv run --exact --package <member>` syncs root `.venv` to one member and uninstalls every other package
- Isolation: `UV_PROJECT_ENVIRONMENT` naming another environment spares root `.venv`, and root `uv sync --locked --all-packages` restores it
- Blender: `blender --command extension validate <folder>` is Blender's own extension validator
