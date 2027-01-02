---
name: python-coding
description: "Use when writing or reviewing Python, covering functional design with result and record types"
---

# [PYTHON_CODING]

Build values with expressions and put effects at their owning boundary. Use current Python features supported by the minimum interpreter in the package's `requires-python` or its uv workspace root's declaration. Embedded packages also run on their host's interpreter.

[REFERENCES]:
- [01]-[FUNCTIONS](references/functions.md): Functions as values, from operators and dispatch to iteration, topological order, and pipelines
- [02]-[DECORATORS](references/decorators.md): Decorator factories, stacks, and dispatch registries
- [03]-[RECORDS](references/records.md): Record transitions, keyed diffs, dependency graphs, recursive unions, and array fields
- [04]-[RESULTS](references/results.md): Result accumulation, recovery, option combinators, and status mapping
- [05]-[BOUNDARIES](references/boundaries.md): Command flow from process input through streams, templates, file writes, and plans to one outcome
- [06]-[CONCURRENCY](references/concurrency.md): Async Python under anyio with tasks, deadlines, cancellation, and workers
- [07]-[NUMERICS](references/numerics.md): Numeric passes through package members, array ownership, floating-point scopes, random streams, and tables

## [01]-[FUNCTIONS]

Parameter types state every value a function accepts and return types every outcome its caller handles:
- Constraints (`[S: (str, bytes)]`) select one listed type, promoting subclasses to that type. A bound retains the caller's subtype
- Bounds over structural types name a `Protocol` of the operations the body reads
- `**P` preserves a callable's positional and keyword signature, and `*Ts` relates positional argument types to a tuple (`Callable[[*Ts], R]`)
- `Protocol` types a callable `Callable` cannot spell (keyword parameters, `__name__`, overloads) beside the consumer reading it
- Modules pass as a `Protocol` of the members a body reads, a module constant as a `@property` member
- Subjects take positional-only `/` parameters, a value a caller varies is a keyword-only `*` parameter, required unless an owner states its default
- Use `**options: Unpack[Options]` for shared keyword signatures and `closed=True` for an exact key set (PEP 692 and PEP 728)
- Members differing only in a number, flag, type, or applied function are one generic member taking it as a parameter

`smoothstep` returns a scalar for a scalar and an array for an array:

```python
def smoothstep[V: (float, npt.NDArray[np.float64])](values: V, /) -> V:
    return values * values * (3.0 - values * 2.0)
```

### [01.1]-[TOTAL_FUNCTIONS]

Functions failing on part of their input narrow it to a validated type or widen output to `Option[T]` or `Result[T, E]`:
- `int -> Tier` is incomplete when some integers fail validation, `Quantity -> Tier` over a validated record covers every value
- `dict.get`, `next`, `min`, and `max` take the value for absence as an argument, and `x or default` replaces `0` and `""`
- `TypeIs[T]` narrows the first positional argument in both branches (PEP 742)
- `T` must be assignable to the input type, and the predicate must accept exactly the values that belong to `T`
- Predicates that accept only some values of a type use `bool` or a positive-only `TypeGuard[T]`
- Capture a narrowed value before a callback outlives its mutable source. Read-only interfaces describe access, and copies establish ownership
- Behavior a caller selects enters as the function it applies, a `bool` parameter holds data

`longest_route` selects among nonempty routes. `filter` preserves the nonempty type of each candidate:

```python
def nonempty[T](values: tuple[T, ...], /) -> TypeIs[tuple[T, *tuple[T, ...]]]:
    return bool(values)


def longest_route[T](routes: Iterable[tuple[T, ...]], /) -> tuple[T, *tuple[T, ...]] | None:
    return max(filter(nonempty, routes), key=len, default=None)
```

### [01.2]-[PURITY]

Pure functions read their arguments alone:
- Clock, randomness, and configuration enter as arguments (`def expired(now: datetime, issued: datetime, lifetime: timedelta) -> bool`)
- Module state and parameter defaults are immutable values built without I/O (`()`, `frozenset()`, `frozendict()`, `NOTHING`, a frozen record)
- State a step changes returns as its next value (`(State, Event) -> State`)
- `functools.cache` memoizes a pure top-level function or a zero-argument builder, a cached method keeps every `self` it receives alive

### [01.3]-[HIGHER_ORDER_FUNCTIONS]

Higher-order functions own fixed control flow and take the varying rule as a function, which `partial` binds over a top-level function:
- Parameters run dependency, policy, then subject, and `partial` binds a prefix
- Prefixes building a costly value (a decoder) return a closure, as does a generic `def` returning a `Result`, its `partial` typed `Error` by ty
- Callables pass as themselves (`map(str.strip, lines)`, `reduce(Box.merged, boxes)`)
- Key functions are lambdas or unbound methods (`str.casefold`), as `attrgetter`, `itemgetter`, and `methodcaller` type results `Any`

`read` owns the catch and its fault once and returns the reader a function makes, `read(Path.read_text)` for text:

```python
def read[T](reader: Callable[[Path], T], /) -> Callable[[Path], Result[T, Faults]]:
    return lambda path: catch(reader, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNREADABLE, path))


content = read(Path.read_bytes)
```

## [02]-[EXPRESSIONS]

Build the result from the operations the domain already defines:
- Use arithmetic or a library reduction for a relation, a comprehension for a projection, and a conditional expression for one choice
- Use an ordered lazy search for the first match, a mapping for keyed dispatch, and a case pattern when a branch extracts structured data
- Bind a common projection once and build the result from it. Give dependent choices a typed operation named for the decision they make
- Return immutable snapshots where values outlive traversal, and keep iterators where evaluation must stop early or memory must stay bounded
- Reductions take the operator's own member: `sum(terms, start=zero)` over numbers and arrays, `math.prod`, `math.fsum`, `"".join`
- Mapping key views support set operations. Item views support them when the values are hashable
- Functions that parse return every value one parse yields together, in place of a second reader re-parsing the source
- When a callback combines distinct operations, bind their shared input and pass a named operation for the remaining decision

Comprehension unpacking flattens each element's parts (PEP 798). `keys` accepts lines matching a pattern with a required whitespace-delimited `keys` group:

```python
def keys(pattern: re.Pattern[str], lines: Iterable[str], /) -> frozenset[str]:
    return frozenset(*hit.group("keys").split() for line in lines if (hit := pattern.fullmatch(line)) is not None)
```

### [02.1]-[PATTERN_MATCHING]

Match structured alternatives where a case's extracted fields determine its outcome. `toggled` derives each transition from the watch's running state:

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
- Enumerate a closed union's cases so an added case reaches the type checker. A guarded case can fall through and needs its complementary outcome
- Tuple subjects match state against command, and mypy checks them total where an early arm closes one position with `_` and later arms list the rest
- Decode open input at its owning boundary. A match that performs the decode returns a typed failure for unmatched input

## [03]-[RECORDS]

Domain values no language or package type (`datetime`, `Path`, `ndarray`) states are frozen `msgspec.Struct` records: slotted, hashable, matchable. Fields state constraints as `Meta` bounds, and behavior is a method or property. `type` declares a bounded domain fields share or a union of cases, and every other type is spelled at its use or declared as a record, as an alias hides the type it renames. `Ramp` bounds each stop and the stop count, checks stop order in `__post_init__`, and derives a value no field stores:

```python
type Unit = Annotated[float, msgspec.Meta(ge=0.0, le=1.0)]
type Positive = Annotated[float, msgspec.Meta(gt=0.0)]


class Ramp(msgspec.Struct, frozen=True):
    stops: Annotated[tuple[tuple[Unit, Positive], ...], msgspec.Meta(min_length=2)]

    def __post_init__(self) -> None:
        match tuple((start, end) for (start, _), (end, _) in pairwise(self.stops) if start >= end):
            case ():
                return
            case refused:
                raise ValueError(refused)

    @property
    def slopes(self) -> tuple[float, ...]:
        return tuple((high - low) / (end - start) for (start, low), (end, high) in pairwise(self.stops))
```

`msgspec.json.decode(raw, type=Ramp)` refuses a stop outside its bound or a lone stop with the refused key path (`$.stops[1][0]`):
- Parts a projection reads together by position are a typed tuple (`tuple[Unit, Positive]`), parts read by name are record fields
- Decoders enforce `Meta` and constructors skip it, `msgspec.convert(mapping, Ramp)` validates and `Ramp(...)` trusts its caller
- `__post_init__` raises `ValueError` for cross-field invariants on every construction, decode, and replacement
- Transitions run `copy.replace`, where ty and mypy check each keyword, and a transition that can break an invariant returns a `Result`
- Methods returning `copy.replace(self, ...)` declare the class name, as ty types it apart from `Self`
- Freezing a record or `frozendict` is shallow (PEP 814). Freeze contents too when callers share the value, and keep contents hashable for keys
- Fields no consumer reads apart from another merge into it, and optional fields set together are one optional record
- Keys that outlive a process hash a deterministic encoding, as `hash()` salts `str` and `bytes` per process
- Use `python:msgspec` for msgspec records and codecs

### [03.1]-[UNIONS]

Give each distinct field set its own case and represent optional payloads with `T | None`. Share tag settings among cases using the same wire format. Derive tags from class names when names are part of the format, and declare explicit tags when wire identities must survive renames:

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
- Consumers take `Shape`, and a new case adds its arm to every `match` over it
- Cases extend the tagged base directly and restate `frozen=True`, as ty and mypy read it per class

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

| [INDEX] | [TYPE]         | [CONCERN]                                          |
| :-----: | :------------- | :------------------------------------------------- |
|  [01]   | `T \| None`    | Absence read with an explicit `None` test          |
|  [02]   | `Option[T]`    | Absence that nests or chains                       |
|  [03]   | `Result[T, E]` | Expected failure with reasons, first failure stops |

Input boundaries select the result type and functions keep it. One boundary converts it through the member named for its target (`to_result_with`, `to_option`, `option.of_optional`, `to_optional`):
- `default_value` and `default_with` supply a default the domain defines for absence or failure
- Empty `tuple` is a result, `Option[tuple[T, ...]]` exists only where a consumer treats no collection and an empty one apart
- Use `python:expression` for expression members

### [04.1]-[ERRORS]

Exceptions mark a violated precondition or a third-party raise a boundary converts. One `Fault` record serves every package, its `reason` an enum member holding the message template, and `message` renders each held value once by its kind. `Faults` holds at least one fault, and `Fault.of` builds it for every fault builder:

```python
class Reason(StrEnum):
    ABSENT = "{subject} holds no {member}"
    INVALID = "{subject} is invalid. {cause}"
    OUTSIDE = "{subject} accepts {member}, not {cause}"
    UNREADABLE = "{subject} is unreadable. {cause}"
    UNWRITABLE = "{subject} is unwritable. {cause}"
    EXPIRED = "{subject} exceeded {cause}"
    FAILED = "{subject} failed. {cause}"


shown = singledispatch(reprlib.repr)
shown.register(str | os.PathLike, os.fsdecode)
shown.register(tuple, lambda value: shlex.join(map(str, value)))
shown.register(type | FunctionType, lambda value: value.__qualname__)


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
        return Faults(cls(reason=reason, subject=subject, member=member, cause=cause))


class Faults(msgspec.Struct, frozen=True):
    first: Fault
    rest: tuple[Fault, ...] = ()

    def __iter__(self) -> Iterator[Fault]:
        return iter((self.first, *self.rest))
```

`reason` takes a member of any package's reason enum, with one member and its template per failure a consumer handles apart:
- `subject` holds the refused value and `member` the member or bound it misses, each as the value `shown` prints, and `cause` a caught exception
- `Result[T, Faults]` fails with faults, and `Result[T, OSError]` with an exception its caller converts
- Numbers print through a format spec (`{count:,}`, `{ratio:.2%}`), quantities through `pint`'s `~P`, and durations as their `timedelta`
- `partial(Fault.of, <reason>, <subject>)` serves `map_error` and `filter_with` with the refused value as `cause`, and `to_result_with` with none
- Consumers classify a fault by its `reason` member or by a class pattern on its `cause`
- Suppressed or warned conditions become an `Error` or a `Result` holding the degraded value

Calls raising one class run under `catch`, an overloaded one in a typed `def` under `@catch`. A second failure a call can report as a value (an exit status) is read as that value, as stacked `@catch` types the inner `Result` as its success under ty and drops error types under mypy. `ran` keeps native launch exceptions and exit statuses as its fault cause:

```python
@catch(exception=OSError)
def launched(command: tuple[str, ...], /, *, stdout: int | None) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(command, stdout=stdout)


def ran(program: str, /, *args: str, stdout: int | None = None) -> Result[subprocess.CompletedProcess[bytes], Faults]:
    return (
        launched((program, *args), stdout=stdout)
        .map_error(partial(Fault.of, Reason.FAILED, (program, *args)))
        .filter_with(lambda done: done.returncode == 0, lambda done: Fault.of(Reason.FAILED, done.args, subprocess.CalledProcessError(done.returncode, done.args)))
    )
```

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

Checks reading a value alone are `Meta` bounds or `__post_init__` on its record, and chains hold checks reading a runtime value (a range, a held set). Independent checks combine through `paired`:

```python
def accepted(sizes: range, names: frozenset[str], entry: Entry, /) -> Result[Entry, Faults]:
    return paired(
        Ok(entry.size).filter_with(sizes.__contains__, partial(Fault.of, Reason.OUTSIDE, "size", member=sizes)),
        Ok(entry.name).filter_with(names.__contains__, partial(Fault.of, Reason.OUTSIDE, "name", member=names)),
    ).map(lambda _: entry)
```

`Entry` has `name` and `size`. `accepted(range(5), frozenset({"a"}), Entry("b", 9))` produces faults for both fields. A fold over `Result.bind` skips later step calls after a failure and still consumes the remaining input. Use a short-circuiting consumer when reading the next item is itself work.

### [04.3]-[MATCHING]

Values stay inside a result through a pipeline, and the entry point reads it once. Unix commands map reasons to native `sysexits` statuses, `status` picks one for a command's faults, and `exited` writes their messages:

```python
EXITS = frozendict[StrEnum, int]({
    **dict.fromkeys((Reason.ABSENT, Reason.INVALID, Reason.OUTSIDE), os.EX_DATAERR),
    Reason.UNREADABLE: os.EX_NOINPUT,
    Reason.UNWRITABLE: os.EX_CANTCREAT,
    Reason.EXPIRED: os.EX_TEMPFAIL,
    Reason.FAILED: os.EX_UNAVAILABLE,
})


def status(faults: Faults, /) -> int:
    match faults:
        case Faults(Fault(cause=subprocess.CalledProcessError(returncode=code)), ()):
            return code
        case Faults(first):
            return EXITS[first.reason]


def exited(outcome: Result[int, Faults], /) -> int:
    sys.stderr.writelines(f"{fault.message}\n" for fault in outcome.swap().default_value(()))
    return outcome.map_error(status).merge()
```

Lone failed children exit with their own status, other faults with the status of the first fault's reason, and a reason with no row raises `KeyError` as a defect.

## [05]-[BOUNDARIES]

### [05.1]-[CODECS]

Decode external bytes or builtins in one typed call. `TypeForm[T]` relates a runtime type expression to the decoded value's type, including unions and `Annotated` (PEP 747). Use `type[T]` when the operation needs a class. `stored` builds one decoder per form and returns the reader of its files:

```python
def stored[T](form: TypeForm[T], /) -> Callable[[Path], Result[T, Faults]]:
    decode = catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)
    return lambda path: content(path).bind(lambda raw: decode(raw).map_error(partial(Fault.of, Reason.INVALID, path)))
```

`stored(tuple[Annotated[int, msgspec.Meta(ge=1, le=65535)], ...])(path)` reads as `Result[tuple[int, ...], Faults]`:
- `DecodeError` covers malformed input and its subclass `ValidationError` a schema mismatch
- Wire records apart from domain records exist only where units or nesting differ, and `rename=` covers names
- Files a program owns are read by key path at their use site, schemas validate input a program does not own
- Text with a grammar parses through its grammar's parser (`tomllib`, `ast`, `string.Formatter().parse`, a markdown parser)
- Use `python:pydantic` for validation that reports every error at once or publishes a schema

### [05.2]-[RESOURCES]

Inject a snapshot value, an on-demand function, or a `Protocol` each platform implements in full. Scopes yield acquisition results, and `catch` over `tuple` converts a raise inside the generator `tuple` consumes:

```python
@contextmanager
def opened(paths: Sequence[Path], /) -> Generator[Result[tuple[BufferedReader, ...], Faults]]:
    with ExitStack() as stack:
        yield catch(tuple, exception=OSError)(stack.enter_context(path.open("rb")) for path in paths).map_error(partial(Fault.of, Reason.UNREADABLE, tuple(paths)))
```

Failed opens release every stream opened before them at scope exit, and the body receives one fault in place of an exception:
- Commits are a step after the work, outside its release
- Handle owners excluding fields from equality or `repr` are frozen `dataclass` records with `field(compare=False, repr=False)`
- Use `python:telemetry` for logs, traces, and measurements

### [05.3]-[CONCURRENCY]

Concurrent regions are anyio task groups, tasks return results that cancel no sibling on an expected failure, and exception groups hold defects. `catch` and `bind` span no `await`, so a coroutine runs a caught blocking call through `to_thread.run_sync` and awaits its `Result`:

```python
async def loaded(path: Path, /) -> Result[bytes, Faults]:
    return await to_thread.run_sync(content, path)
```

`await anyio.amap(loaded, paths)` returns each path's outcome in input order, a missing file's fault beside its siblings' bytes:
- Blocking calls inside a coroutine take their anyio member (`anyio.Path`, `anyio.open_file`, `anyio.run_process`, `anyio.sleep`)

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
- Fields and parameters hold a `timedelta` in place of a number with a unit suffix, `delta.total_seconds()` hands a numeric API its `float`
- `delta // step` counts whole steps and `delta % step` returns the rest, exact to the microsecond
- Datetimes sharing one `ZoneInfo` subtract as wall clocks (`1 day` across a 23-hour DST day), elapsed spans subtract in UTC
- Elapsed intervals read a monotonic clock (`time.monotonic_ns()`, `anyio.current_time()`) no wall clock adjustment moves

## [06]-[MODULES]

Each public module owns its declarations and lists the public ones in `__all__`. Imports name the defining module by its full installed path:

```python
from expression.extra.result import catch
lazy import numpy

lazy from signals import Trace


@catch(exception=ValueError)
def level(trace: Trace, share: float, /) -> float:
    return float(numpy.quantile(trace.volts, share))


__all__ = ["level"]
```

`expression` loads with the module for the decorator `level` reads, `numpy` at the first call, and `Trace` at the first read of the function's annotations:
- Sources take one statement, `import <module>` read through attributes or `from <module> import <names>`
- Imports bind each name as its source declares it
- Names another import or definition holds read through their module (`msgspec.Struct`)
- `__all__` lists each operation other distributions use and each type of its signature their code constructs, matches, implements, or receives
- Names `__all__` omits stay open to siblings of the distribution, and `_` keeps a name to its own file
- Modules siblings alone import declare `__all__ = ()`
- Private modules and internal subpackages take `_`, and siblings import each name from its declaration
- Package initializers hold their docstring, beside hooks a host calls and setup its modules need before they load
- Modules a host loads under a name it assigns (an extension) import each other relatively
- Names a host or codec derives from (command key, wire tag) stay public or state the derived value
- Annotations stay unquoted, runtime readers call `annotationlib.get_annotations`
- Program modules hold boundary code alone in import-safe top-level code, `to_process` and `to_interpreter` workers re-import them
- Use `blender:blender-coding` for `bpy` code
- Use `python:cyclopts` for command-line applications
- Use `python:document` for docstrings
- Use `writing:prose` for names, messages, and descriptions

### [06.1]-[LAZINESS]

`lazy` binds a proxy and loads its module at the first read of the name, a saving only for a module nothing loads at startup or import time (`sys`, `os`, `abc`, a module an eager import loads):
- Import-time reads (base, decorator, default argument, module constant, class body) reify a name, and its import stays eager
- Class bodies and decorators that evaluate annotations resolve lazy names while the class is defined
- Function annotations and `type` values resolve lazy names when evaluated (PEP 810)
- Use `annotationlib.get_annotations` with `Format.FORWARDREF` when unresolved names are valid input (PEP 649 and PEP 749)
- `lazy import a.b.c` binds `a`, and a read of `a.b.c.X` loads `a`, `a.b`, then `a.b.c`
- Failed loads raise at the first read, chained to the `lazy` statement, and each later read retries
- `lazy` imports raise `SyntaxError` inside `try`, a function, or a class body, and as `lazy from <module> import *`
- Names type checking alone reads take a `lazy` import in place of a `TYPE_CHECKING` block
- `-X lazy_imports=all` and `sys.set_lazy_imports_filter` set process policy at an application entry point, never in a library
- `python -X importtime` prints each module's self and cumulative microseconds after its children, a lazy import under the read that reified it

### [06.2]-[DYNAMIC_IMPORTS]

Modules a value names at runtime load through the standard library member owning their case:

| [INDEX] | [CASE]                 | [MEMBER]                                                                    |
| :-----: | :--------------------- | :-------------------------------------------------------------------------- |
|  [01]   | Module name            | `importlib.import_module(name)`, `package=` for a relative name             |
|  [02]   | `<module>:<attribute>` | `pkgutil.resolve_name`                                                      |
|  [03]   | Installed plugin       | `importlib.metadata.entry_points(group=<group>)`, then `EntryPoint.load`    |
|  [04]   | Package data file      | `importlib.resources.files(<module>).joinpath(<part>, ...)`                 |
|  [05]   | Platform module        | `importlib.import_module(f"._{sys.platform}", __name__.rpartition(".")[0])` |

- Optional integrations enter as a function argument, as a packer relocating packages rewrites import statements and misses module names in strings
- Strings a framework resolves derive from `__name__` (`f"{__name__.rpartition('.')[0]}.<module>:<attribute>"`), which follows a relocated package
- `importlib.util.find_spec("<package>.<module>")` runs the package's `__init__.py`, a top-level name alone probes without import
- `importlib.util.LazyLoader` defers a module a runtime value names, `lazy` covers every name the source spells
- `importlib.reload` re-executes into the same module object, and names a `from` import bound keep their old objects
