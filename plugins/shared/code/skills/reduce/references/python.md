# [PYTHON]

Locate the uv project or script environment that runs the target. Use its interpreter for `.py` and `.pyi` declarations, including scripts with inline dependency metadata.

## [01]-[SKILLS]

| [INDEX] | [TARGET]            | [SKILLS]                                               | [CONDITION]                                     |
| :-----: | :------------------ | :----------------------------------------------------- | :---------------------------------------------- |
|  [01]   | Any Python          | `python:python-coding`                                       | Language and design                             |
|  [02]   | Expressions, codecs | `python:expression`, `python:msgspec`                   | Operations either package owns                 |
|  [03]   | Boundary validation | `python:pydantic`                                      | Hand checks of untrusted input or settings      |
|  [04]   | Command line        | `python:cyclopts`                                      | Hand `sys.argv` or `argparse` parsing           |
|  [05]   | Telemetry           | `python:telemetry`                                     | Hand logging setup, `print` diagnostics, timers |
|  [06]   | Docstrings          | `python:document`                                      | Pass writing declarations                       |
|  [07]   | Blender             | `blender:blender-coding`                                       | Imports `bpy`                                   |
|  [08]   | Blender add-on      | `blender:extensions`, `blender:interface`              | `register`, `Panel`, `Menu`, draw handlers      |
|  [09]   | Blender output      | `blender:nodes`, `blender:render`                      | `NodeTree`, `RenderSettings`, compositor        |
|  [10]   | Tests               | `code:test`                                            | Test design and suite layout                   |

Use the language features supported by the target interpreter. Host scripts follow the interpreter bundled with the host.

## [02]-[SOURCES]

Resolve the distribution in the target's own environment. Separate roots and a host's bundled interpreter can select different releases. Read the relevant module and any compiled member's stub, including `msgspec`'s `.pyi` declarations.

- Functional operations: inspect the actual variant implementing a union member, such as `expression.core.option:Some.map`
- Concurrency: compare cancellation, task ownership, streams, and I/O with the corresponding AnyIO operation
- Numerical work: follow the owning NumPy submodule and its rules for shapes, types, and accumulation
- Host APIs: use the installed host's declarations for runtime identifiers. Blender's RNA can differ from a standalone wheel
- Optional dependencies: a failed module import leaves its API unknown. Read its source and stubs directly

## [03]-[MAPPING]

Trace exports from `__all__`, including computed entries and types needed by public signatures. Follow imports across distributions and search for entry points, `importlib` paths, codec tags, and host registrations such as `bl_idname`.

Compare related functions, classes, and default instances by their roles. An operation on one record can belong to that record. A fieldless class can still represent a union case or a host registration.

Trace nested functions through their captures, type parameters, and callers. A closure can bind state independently of the surrounding control flow.

## [04]-[MECHANISMS]

Python binds every name at runtime in its module or class namespace, and classes are at once type, constructor, match pattern, and namespace. Most reductions remove a declaration by letting an existing object state it.

[NAMES]:
- Classes: class holds its constructors (`X.of`), defaults (`X()`), shared values (`ClassVar`), and derived facts (`@property`) under one name
- Modules: module is namespace of functions and values, `history.folder` reading as one concept where static-method classes restate it
- Public names: defining module's `__all__` lists names other distributions use, each at one import path
- Internal names: `__all__` omits names siblings alone import, and `_` marks names one file reads
- Imports: use the defining module's full path. With `lazy` imports, account for registration or other effects deferred until first use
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
- Mappings: use `frozendict` for fixed associations and key views for set operations (`a.keys() - b.keys()`)
- Callables: unbound methods (`str.casefold`), `operator` functions, and `partial` pass as themselves, `Placeholder` skipping positional arguments
- Getters: ty types `attrgetter` and `methodcaller` results as `Any`, and `lambda item: item.member` stays
- Dispatch: `match` with class, mapping, and sequence patterns and guards, `singledispatch` where another module registers classes
- Memoization: `cache` on zero-argument builders and `cached_property` hold values built once, in place of module globals first calls fill

[RESULTS]:
- Branches: `found.map(f).default_value(y)` takes an already available default. Keep fallible defaults lazy
- Absence: use `option.of_optional(table.get(key))` when a missing key and an explicit `None` have the same meaning
- Raises: `catch(f, exception=E)(arguments)` replaces `try` around one synchronous call returning `Error` from its handler
- Batches: `accumulated` and `paired` combine independent results, `Block.partition` splits and `choose` filters and maps in one pass
- Chains: `bind`, `pipeline`, and direct-style `@effect.result` generators flatten dependent steps nested local `def` closures hold
- State: `Block.unfold` grows chains from seeds, `Map.change` threads keyed state, and `Seq.try_pick` reads first matches lazily

Host, checker, and codec constraints:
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

Exact sync for one member can remove other members' packages from a shared environment. Isolate a different package set with `UV_PROJECT_ENVIRONMENT`.
