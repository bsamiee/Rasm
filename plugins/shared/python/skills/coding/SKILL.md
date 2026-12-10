---
name: coding
description: "Use when writing or reviewing Python, covering functional design with result and record types"
---

# [PYTHON_CODING]

Code targets Python 3.15 (`lazy` imports, `frozendict`, `TypeForm`, t-strings, comprehension unpacking), or the lowest release `requires-python` accepts where older. Examples use Expression, msgspec, anyio, and numpy types as standard library.

[REFERENCES]:
- [01]-[FUNCTIONS](references/functions.md): Functions as values, from partial application and dispatch to iteration, topological order, and pipelines
- [02]-[DECORATORS](references/decorators.md): Decorator factories, stacks, and dispatch registries
- [03]-[RECORDS](references/records.md): Record transitions, keyed diffs, dependency graphs, recursive unions, and array fields
- [04]-[RESULTS](references/results.md): Result accumulation, recovery, option combinators, and status mapping
- [05]-[BOUNDARIES](references/boundaries.md): Command flow from process input through streams, templates, file writes, and plans to one outcome
- [06]-[CONCURRENCY](references/concurrency.md): Async Python under anyio with tasks, deadlines, cancellation, and workers
- [07]-[NUMERICS](references/numerics.md): Numeric passes through package members, array ownership, floating-point scopes, random streams, and tables

## [01]-[FUNCTIONS]

Parameter types state every value a function accepts and return types every outcome its caller handles:
- Constraints (`[S: (str, bytes)]`) return the argument's own type in place of overloads, and bounds name a `Protocol` of the operations a body reads
- `**P` captures a wrapped function's parameters, `*Ts` ties an argument tuple to them (`Callable[[*Ts], R]`), `*args: object` erases both
- `Protocol` types a callable `Callable` cannot spell (keyword parameters, `__name__`, overloads) beside the consumer reading it
- Modules pass as a `Protocol` of the members a body reads, a module constant as a `@property` member
- Subjects take positional-only `/` parameters, a value a caller varies is a keyword-only `*` parameter, required unless an owner states its default
- Keyword sets shared across signatures are one `closed=True` `TypedDict` each spreads as `**options: Unpack[Options]`
- Members differing only in a number, flag, type, or applied function are one generic member taking it as a parameter

`smoothstep` takes a scalar or an array and returns the same type:

```python
def smoothstep[V: (float, npt.NDArray[np.float64])](values: V, /) -> V:
    return values * values * (3.0 - values * 2.0)
```

### [01.1]-[TOTAL_FUNCTIONS]

Functions failing on part of their input narrow it to a validated type or widen output to `Option[T]` or `Outcome[T]`:
- `int -> Tier` is incomplete when some integers fail validation, `Quantity -> Tier` over a record validating at construction covers every value
- `dict.get`, `next`, `min`, and `max` take the value for absence as an argument, and `x or default` replaces `0` and `""`
- `TypeIs[T]` predicates narrow both branches and `filter`, and `tuple(filter(<predicate>, values))` types `tuple[T, ...]`
- Behavior a caller selects enters as the function it applies, a `bool` parameter holds data

### [01.2]-[PURITY]

Pure functions read their arguments alone, and mutating a local that stays in its function keeps them pure:
- Clock, randomness, and configuration enter as arguments (`def expired(now: datetime, issued: datetime, lifetime: timedelta) -> bool`)
- Module state and parameter defaults are immutable values built without I/O (`()`, `frozenset()`, `frozendict()`, `NOTHING`, a frozen record)
- State a step changes returns as its next value (`(State, Event) -> State`)
- `functools.cache` memoizes a pure top-level function or a zero-argument builder, a cached method keeps every `self` it receives alive

### [01.3]-[HIGHER_ORDER_FUNCTIONS]

Higher-order functions own fixed control flow and take the varying rule as a function, which `partial` binds over a top-level function:
- Parameters run dependency, policy, then subject, and `partial` binds a prefix
- Prefixes building a costly value (a decoder, a compiled pattern) return a closure, where a `partial` builds it per call
- Callables pass as themselves (`map(str.strip, lines)`, `reduce(Box.merged, boxes)`)
- Key functions are lambdas or unbound methods (`str.casefold`), as `attrgetter`, `itemgetter`, and `methodcaller` type results `Any`

`read` owns the catch and its fault once, and each reader is a `partial` over the function it applies, `partial(read, Path.read_text)` for text:

```python
def read[T](reader: Callable[[Path], T], path: Path, /) -> Outcome[T]:
    return catch(reader, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNREADABLE, path))


content = partial(read, Path.read_bytes)
```

## [02]-[EXPRESSIONS]

Build a returned value in one expression (a comprehension, conditional expression, or record constructor):
- Functions return a `tuple`, `frozenset`, or `frozendict` from every arm, a generator stays where laziness bounds memory
- `Option` values flatten through `to_list()` (`tuple(*o.to_list() for o in options)`), `bind(identity)` flattens a nested `Option`
- Reductions take the operator's own member: `sum(terms, start=zero)` over numbers and arrays, `math.prod`, `math.fsum`, `"".join`
- Mapping views are sets: `a.items() ^ b.items()` holds every differing pair, `a.keys() - b.keys()` every key `b` lacks
- Functions that parse return every value one parse yields together, in place of a second reader re-parsing the source
- Callbacks nest one level, and deeper logic reshapes into a `match`, a table, or a relation in place of an extracted helper

Comprehension unpacking flattens each element's parts into one collection, and a walrus binds what a filter tests and the element reads:

```python
def keys(pattern: re.Pattern[str], lines: Iterable[str], /) -> frozenset[str]:
    return frozenset(*hit.groups() for line in lines if (hit := pattern.fullmatch(line.strip())))
```

### [02.1]-[PATTERN_MATCHING]

Matches keep extraction, guards, and results of one decision together. `toggled` derives each transition from the one field that gates it:

```python
class Watch(msgspec.Struct, frozen=True):
    total: timedelta = timedelta()
    since: datetime | None = None

    def toggled(self, at: datetime, /) -> Watch:
        match self.since:
            case None:
                return copy.replace(self, since=at)
            case since if at > since:
                return copy.replace(self, total=self.total + (at - since), since=None)
            case _:
                return self
```

`since` holds the start of a running watch and `None` a paused one, and a toggle at or before `since` returns the watch unchanged:
- Class patterns bind by position through `__match_args__`, and by keyword for a `kw_only` record or a pydantic model, which leave it empty
- `|` alternatives share an arm when each binds the same names (`case Circle(size) | Square(size):`)
- Sequence patterns (`[first, *rest]`) bind `rest` as a `list` and match no `str` or `bytes`, `case (only,):` proves exactly one
- `case (first, *rest): return sum(rest, first)` folds a non-empty sequence with no zero sentinel
- Mapping patterns (`{"key": float(value), **rest}`) decode each key once, dotted value patterns (`Color.RED`) compare members
- Guards test what no pattern expresses, a walrus in a guard binds a derived value its arm reads
- Matches over a closed union return from each arm with no `case _:`, and a match closing on a guarded arm ends in `case _:`
- Tuple subjects match state against command, and mypy checks them total where an early arm closes one position with `_` and later arms list the rest
- Matches over decoded or external input end in `case _:` returning an `Error`

## [03]-[RECORDS]

Domain values no language or package type (`datetime`, `Path`, `ndarray`) states are frozen `msgspec.Struct` records: slotted, hashable, matchable. Fields state constraints as `Meta` bounds every decode enforces, a `type` alias names each bounded domain fields share, and behavior is a method or property. `Ramp` bounds each stop and the stop count, checks stop order in `__post_init__`, and derives a value no field stores:

```python
type Unit = Annotated[float, msgspec.Meta(ge=0.0, le=1.0)]
type Positive = Annotated[float, msgspec.Meta(gt=0.0)]


class Ramp(msgspec.Struct, frozen=True):
    stops: Annotated[tuple[tuple[Unit, Positive], ...], msgspec.Meta(min_length=2)]

    def __post_init__(self) -> None:
        if any(start >= end for (start, _), (end, _) in pairwise(self.stops)):
            raise ValueError(self)

    @property
    def slopes(self) -> tuple[float, ...]:
        return tuple((high - low) / (end - start) for (start, low), (end, high) in pairwise(self.stops))
```

`msgspec.json.decode(raw, type=Ramp)` refuses a stop outside its bound or a lone stop with the refused key path (`$.stops[1][0]`):
- Parts a projection reads together by position are a typed tuple (`tuple[Unit, Positive]`), parts read by name are record fields
- Decoders enforce `Meta` and constructors skip it, `msgspec.convert(mapping, Ramp)` validates and `Ramp(...)` trusts its caller
- `__post_init__` raises `ValueError` for cross-field invariants on every construction, decode, and replacement
- Transitions run `copy.replace`, where ty and mypy check each keyword, and a transition that can break an invariant returns an `Outcome`
- Methods returning `copy.replace(self, ...)` declare the class name, as ty types it apart from `Self`
- Fields hold frozen typed values (`tuple[T, ...]`, `frozenset[T]`, `frozendict[K, V]`, a frozen record), hashing a record hashes every field
- Fields no consumer reads apart from another merge into it, and optional fields set together are one optional record
- `msgspec.inspect.type_info(<record>)` derives a table from wire names, defaults, and constraints
- Keys that outlive a process hash a deterministic encoding, as `hash()` salts `str` and `bytes` per process
- Use `python:msgspec` for msgspec records and codecs

### [03.1]-[UNIONS]

Model each state a consumer inspects as its own case, states differing only by a value as one record of that value, and a two-case union with one payload case as a `T | None` field. One tagged base serves every record union in a package, and a callable `tag` derives each wire tag from its class name. Operations over every case are one function with one `match`:

```python
class Case(msgspec.Struct, frozen=True, tag_field="kind", tag=str.lower): ...


class Circle(Case, frozen=True):
    radius: Positive


class Rect(Case, frozen=True):
    width: Positive
    height: Positive


type Shape = Circle | Rect


def area(shape: Shape, /) -> float:
    match shape:
        case Circle(radius):
            return math.pi * radius**2
        case Rect(width, height):
            return width * height
```

`msgspec.json.decode(raw, type=tuple[Shape, ...])` dispatches each element by `kind` in one pass, and `math.fsum(map(area, shapes))` sums them:
- Consumers take the `Shape` alias, and a new case adds its arm to every `match` over it
- Cases extend the tagged base directly and restate `frozen=True`, as ty and mypy read it per class
- Fields that hold meaning under one value of a status field make one case per value, each holding its own fields

### [03.2]-[DERIVATION]

Behavior derives from a declaration read once at import, callers state what the declaration cannot. Closed value sets are one enum, and each rule-derived fact is a property over a member's value:

```python
class Tier(IntEnum):
    FREE = auto()
    TEAM = auto()
    SCALE = auto()

    @property
    def quota(self) -> int:
        return 1 << (10 * self.value)
```

`Tier.TEAM.quota` is `1 << 20`, and a new member takes every fact from its rank:
- Facts no rule derives are the member's tuple row, `__new__` assigning `_value_` and each field, and `msgspec.convert` decodes the token to it
- `StrEnum` with `auto()` takes each wire token from its member name, an explicit value holds a datum consumers read (a template)
- Tables take each key from the entry's own declaration: a member, a class, or a function's `__name__`
- Labels a host shows derive from their identifier through the host's own member
- Class facts derive at class build through `__init_subclass__` and `__set_name__`
- Constants hold what no owner derives, and values one relation joins (a minimum and maximum, names and their order) are one value
- Code reads facts a tool resolves (canonical names, workspace members, constraints) from its lock file or output in place of re-deriving them

## [04]-[RESULTS]

Fallible functions return a result type, one type per concern:

| [INDEX] | [TYPE]       | [CONCERN]                                          |
| :-----: | :----------- | :------------------------------------------------- |
|  [01]   | `T \| None`  | Absence one `match` reads                          |
|  [02]   | `Option[T]`  | Absence that nests or chains                       |
|  [03]   | `Outcome[T]` | Expected failure with reasons, first failure stops |

Input boundaries select the result type and functions keep it. One boundary converts it through the member named for its target (`to_result_with`, `to_option`, `option.of_optional`, `to_optional`):
- `default_value` and `default_with` supply a default the domain defines for absence or failure
- Empty `tuple` is a result, `Option[tuple[T, ...]]` exists only where a consumer treats no collection and an empty one apart
- Operational failures stay `Error` through every producer
- Use `python:expression` for expression members

### [04.1]-[ERRORS]

Exceptions mark a violated precondition or a third-party raise a boundary converts. One `Fault` record serves every package, its `reason` an enum member holding the message template, and `message` renders each held value once by its kind. `Fault.of` returns the non-empty tuple every fault builder needs:

```python
type Faults = tuple[Fault, *tuple[Fault, ...]]
type Outcome[T] = Result[T, Faults]


class Reason(StrEnum):
    ABSENT = "{subject} holds no {member}"
    INVALID = "{subject} is invalid. {cause}"
    OUTSIDE = "{subject} accepts {member}, not {cause}"
    UNREADABLE = "{subject} is unreadable. {cause}"
    UNWRITABLE = "{subject} is unwritable. {cause}"
    EXPIRED = "{subject} exceeded {cause}"
    FAILED = "{subject} failed. {cause}"


def shown(value: object, /) -> str:
    match value:
        case str():
            return value
        case os.PathLike():
            return os.fsdecode(value)
        case tuple():
            return shlex.join(map(str, value))
        case type():
            return value.__qualname__
        case _:
            return reprlib.repr(value)


class Fault(msgspec.Struct, frozen=True, kw_only=True):
    reason: StrEnum
    subject: object
    member: object = ""
    cause: object = ""

    @property
    def message(self) -> str:
        return self.reason.format(subject=shown(self.subject), member=shown(self.member), cause=self.cause)

    @classmethod
    def of(cls, reason: StrEnum, subject: object, cause: object = "", /, *, member: object = "") -> Faults:
        return (cls(reason=reason, subject=subject, member=member, cause=cause),)
```

`reason` takes a member of any package's reason enum, with one member and its template per failure a consumer handles apart:
- `subject` holds the refused value and `member` the member or bound it misses, each as its value, and a caught exception stays as `cause`
- Call sites pass a path, an argument tuple, or a type as it is, a `str`, `repr`, or `shlex.join` around it restating `shown`
- No call site spells a sentence: a failure a consumer handles apart is a reason member, and a fact it adds is a field its template prints
- Numbers print through a format spec (`{count:,}`, `{ratio:.2%}`), quantities through `pint`'s `~P`, and durations as their `timedelta`
- `partial(Fault.of, <reason>, <subject>)` serves `map_error` and `filter_with` with the refused value as `cause`, and `to_result_with` with none
- Consumers classify a fault by its `reason` member or by a class pattern on its `cause`
- Suppressed or warned conditions become an `Error` or a `Result` holding the degraded value

`catch(f, exception=E)(arguments)` from `expression.extra.result` covers one raising call and passes the callable itself. `ran` keeps native launch and exit exceptions as its fault cause:

```python
def ran(program: str, /, *args: str, stdout: int | None = None) -> Outcome[subprocess.CompletedProcess[bytes]]:
    try:
        return Ok(subprocess.run((program, *args), stdout=stdout, check=True))
    except (OSError, subprocess.CalledProcessError) as error:
        return Error(Fault.of(Reason.FAILED, (program, *args), error))
```

Overloaded calls take a typed `def` under `@catch`, and calls raising unrelated classes take a `try`.

### [04.2]-[COMPOSITION]

Give each step a function, and select its operator by signature and by whether steps depend on each other:

| [INDEX] | [SIGNATURE]                 | [OPERATOR]              | [BEHAVIOR]                                           |
| :-----: | :-------------------------- | :---------------------- | :--------------------------------------------------- |
|  [01]   | `T -> R`                    | `.map`                  | Transforms a present value, keeps the result type    |
|  [02]   | `T -> bool` on `Result`     | `.filter_with`          | Keeps a passing value, else fails with built faults  |
|  [03]   | `T -> bool` on `Option`     | `.filter`               | Keeps a passing value, else empties it               |
|  [04]   | `T -> Result[R, E]`         | `.bind`                 | Continues with a dependent step, first failure stops |
|  [05]   | `E -> F`                    | `.map_error`            | Translates a failure into package faults             |
|  [06]   | `E -> Result[T, E]`         | `.or_else_with`         | Recovers one failure shape, else keeps the faults    |
|  [07]   | `Option[T] -> Result[T, E]` | `.to_result_with(f)`    | Promotes absence where its reason is known           |
|  [08]   | Independent results         | `paired`, `accumulated` | Keeps every value, or every fault in input order     |

Checks reading a value alone are `Meta` bounds or `__post_init__` on its record, and chains hold checks reading a runtime value (a limit, a held set). Independent checks combine through `paired`:

```python
def accepted(limit: int, taken: frozenset[str], entry: Entry, /) -> Outcome[Entry]:
    return paired(
        Ok(entry.size).filter_with(lambda size: size <= limit, partial(Fault.of, Reason.OUTSIDE, "size", member=f"at most {limit}")),
        Ok(entry.name).filter_with(lambda name: name not in taken, partial(Fault.of, Reason.OUTSIDE, "name", member="an unused name")),
    ).map(lambda _: entry)
```

`Entry` is a record of `name` and `size`, and an entry over the limit with a taken name fails with both faults:
- `reduce(lambda held, item: held.bind(lambda state: step(state, item)), items, Ok(seed))` folds dependent steps until the first refused item
- Steps a chain binds are named functions declared `-> Outcome[T]`
- Checks one member states run through it (`filter_with`, `to_result_with`, `Some(x).filter`)

### [04.3]-[MATCHING]

Values stay inside a result through a pipeline, and the entry point reads it once through `match`. Unix commands map reasons to native `sysexits` statuses:

```python
EXITS = frozendict[StrEnum, int]({
    **dict.fromkeys((Reason.ABSENT, Reason.INVALID, Reason.OUTSIDE), os.EX_DATAERR),
    Reason.UNREADABLE: os.EX_NOINPUT,
    Reason.UNWRITABLE: os.EX_CANTCREAT,
    Reason.EXPIRED: os.EX_TEMPFAIL,
    Reason.FAILED: os.EX_UNAVAILABLE,
})


def exited(outcome: Outcome[int], /) -> int:
    match outcome:
        case Ok(code):
            return code
        case Error((Fault(cause=subprocess.CalledProcessError(returncode=code)) as fault,)):
            sys.stderr.write(f"{fault.message}\n")
            return code
        case Error(faults):
            sys.stderr.writelines(f"{fault.message}\n" for fault in faults)
            return EXITS[faults[0].reason]
```

`EXITS` maps every reason the command's packages raise to its `sysexits` status. A lone failed child exits with its own status, other faults with the first fault's reason status, and a reason with no row raises `KeyError` as a defect.

## [05]-[BOUNDARIES]

### [05.1]-[CODECS]

Decode external bytes or builtins in one typed call through `msgspec.<format>.decode(raw, type=T)` or `msgspec.convert`. Module-level codecs hold a fixed type or decoder-only options (JSON `float_hook`). `TypeForm[T]` parameters accept any type form, a `type` alias over `Annotated` included, and type the result as `T`. `stored` builds one decoder per form and returns the reader of its files:

```python
def stored[T](form: TypeForm[T], /) -> Callable[[Path], Outcome[T]]:
    decode = catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)
    return lambda path: content(path).bind(lambda raw: decode(raw).map_error(partial(Fault.of, Reason.INVALID, path)))
```

`stored(Ports)(path)` over `type Ports = tuple[Annotated[int, msgspec.Meta(ge=1, le=65535)], ...]` reads as `Outcome[tuple[int, ...]]`:
- `DecodeError` covers malformed input and its subclass `ValidationError` a schema mismatch
- Wire records apart from domain records exist only where units or nesting differ, and `rename=` covers names
- Files a program owns are read by key path at their use site, schemas validate input a program does not own
- Text with a grammar parses through its grammar's parser (`tomllib`, `ast`, `string.Formatter().parse`, a markdown parser)
- Use `python:pydantic` for validation that reports every error at once or publishes a schema

### [05.2]-[RESOURCES]

Inject a snapshot value, an on-demand function, or a `Protocol` each platform implements in full. Scopes yield acquisition results, and `catch` over `tuple` converts a raise inside the generator `tuple` consumes:

```python
@contextmanager
def opened(paths: Sequence[Path], /) -> Generator[Outcome[tuple[BufferedReader, ...]]]:
    with ExitStack() as stack:
        yield catch(tuple, exception=OSError)(stack.enter_context(path.open("rb")) for path in paths).map_error(partial(Fault.of, Reason.UNREADABLE, tuple(paths)))
```

Failed opens release every stream opened before them at scope exit, and the body receives one fault in place of an exception:
- `@contextmanager` and `@asynccontextmanager` return `Generator[T]` or `AsyncGenerator[T]`, and `ExitStack` owns every release
- Commits are a step after the work, outside its release
- Handle owners excluding fields from equality or `repr` are frozen `dataclass` records with `field(compare=False, repr=False)`
- Custom `__init__` methods of a frozen dataclass assign each field through `object.__setattr__`
- Use `python:telemetry` for logs, traces, and measurements

### [05.3]-[CONCURRENCY]

Concurrent regions are anyio task groups, tasks return results that cancel no sibling on an expected failure, and exception groups hold defects. `catch` and `bind` span no `await`, and an `async def` holds an awaited raising call in `try` and returns `Error` from its handler:

```python
async def loaded(path: anyio.Path, /) -> Outcome[bytes]:
    try:
        data = await path.read_bytes()
    except OSError as error:
        return Error(Fault.of(Reason.UNREADABLE, path, error))
    return Ok(data)
```

`await anyio.amap(loaded, paths)` returns each path's outcome in input order, a missing file's fault beside its siblings' bytes:
- Blocking calls inside a coroutine take their anyio member (`anyio.Path`, `anyio.open_file`, `anyio.run_process`, `anyio.sleep`)
- `except*` handlers hold no `return`, a handler binds the fault and the function returns it after the `try`

### [05.4]-[TIME]

Instants are aware `datetime` values and durations are `timedelta` values, in fields, parameters, and arithmetic alike. `Lease` refuses a naive `issued` at decode and computes from a `now` its caller reads once:

```python
class Lease(msgspec.Struct, frozen=True):
    issued: Annotated[datetime, msgspec.Meta(tz=True)]
    lifetime: timedelta

    def left(self, now: datetime, /) -> timedelta:
        return max(self.issued + self.lifetime - now, timedelta())
```

`Lease` decodes `lifetime` from an ISO 8601 duration (`PT1H`):
- Fields and parameters hold a `timedelta` in place of a number with a unit suffix, `delta / timedelta(seconds=1)` hands a numeric API its `float`
- `delta // step` counts whole steps and `delta % step` returns the rest, exact to the microsecond
- Datetimes sharing one `ZoneInfo` subtract as wall clocks (`1 day` across a 23-hour DST day), elapsed spans subtract in UTC
- Elapsed intervals read a monotonic clock (`time.monotonic_ns()`, `anyio.current_time()`) no wall clock adjustment moves

## [06]-[MODULES]

Each module holds one owner, and imports point down its layers, absolute from its package root:

```python
from expression.extra.result import catch
lazy import numpy as np

lazy from signals import Samples


@catch(exception=ValueError)
def smoothed(values: Samples, weights: Samples, /) -> Samples:
    return np.convolve(values, weights / weights.sum(), mode="same")
```

`expression` loads with the module for the decorator `smoothed` reads, `numpy` at the first call, and `Samples` at the first read of the function's annotations:
- Sources take one statement, `import <module>` read through attributes or `from <module> import <names>`
- Imports bind each name as its source declares it or as its import convention aliases it (`np`)
- Names another import or definition holds read through their module (`msgspec.Struct`)
- Names a module defines take no import of the same name
- Each package's `__init__.py` is its entry: a docstring, one import per private module of its public names, and `__all__`
- Private modules and internal subpackages take `_`, siblings import them by that path and re-export nothing
- Consumers import entries alone, so a module or subpackage no consumer imports stays private
- Names a sibling module imports are public in their private module's `__all__`, names one file alone reads take `_` and leave every `__all__`
- Names a host or codec derives from (command key, wire tag) stay public or state the derived value
- Annotations stay unquoted, runtime readers call `annotationlib.get_annotations`
- Program modules hold boundary code alone in import-safe top-level code, `to_process` and `to_interpreter` workers re-import them
- Use `blender:coding` for `bpy` code
- Use `python:cyclopts` for command-line applications
- Use `python:document` for docstrings
- Use `writing:prose` for names, messages, and descriptions

### [06.1]-[LAZINESS]

`lazy` binds a proxy and loads its module at the first read of the name, a saving only for a module nothing loads at startup or import time (`sys`, `os`, `abc`, a module an eager import loads):
- Import-time reads (base, decorator, default argument, module constant, class body) reify a name, and its import stays eager
- Records read their field annotations at class creation (`msgspec.Struct`, dataclass, `NamedTuple`), and those names reify there
- Function annotations and `type` alias values reify at their first read
- `lazy import a.b.c` binds `a`, and a read of `a.b.c.X` loads `a`, `a.b`, then `a.b.c`
- Failed loads raise at the first read, chained to the `lazy` statement, and each later read retries
- `lazy` imports raise `SyntaxError` inside `try`, a function, or a class body, and as `lazy from <module> import *`
- Names type checking alone reads take a `lazy` import in place of a `TYPE_CHECKING` block
- `-X lazy_imports=all` and `sys.set_lazy_imports_filter` set process policy at an application entry point, never in a library
- `python -X importtime` prints each module's self and cumulative microseconds after its children, a lazy import under the read that reified it

### [06.2]-[DYNAMIC_IMPORTS]

Modules a value names at runtime load through the standard library member owning their case:

| [INDEX] | [CASE]                 | [MEMBER]                                                                 |
| :-----: | :--------------------- | :----------------------------------------------------------------------- |
|  [01]   | Module name            | `importlib.import_module(name)`, `package=` for a relative name          |
|  [02]   | `<module>:<attribute>` | `pkgutil.resolve_name`                                                   |
|  [03]   | Installed plugin       | `importlib.metadata.entry_points(group=<group>)`, then `EntryPoint.load` |
|  [04]   | Package data file      | `importlib.resources.files(<module>).joinpath(<part>, ...)`              |
|  [05]   | Platform module        | Module-level `if sys.platform == "<platform>":` branch                   |

- `importlib.util.find_spec("<package>.<module>")` runs the package's `__init__.py`, a top-level name alone probes without import
- `importlib.util.LazyLoader` defers a module a runtime value names, `lazy` covers every name the source spells
- `importlib.reload` re-executes into the same module object, and names a `from` import bound keep their old objects
- Platform branches type-check under mypy for the `--platform` value alone and under ty for every platform `python-platform = "all"` selects
