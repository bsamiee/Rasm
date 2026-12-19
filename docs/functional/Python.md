# [PYTHON]

Functional Python under ty and mypy strict. Examples use Python 3.15. Shared packages use the language features supported by every interpreter that imports them.

## [01]-[SHAPES]

Use a record for fields that change together or support operations of their own. Use metadata where a decoder or another consumer reads it.

```python
class Order(msgspec.Struct, frozen=True, kw_only=True):
    lines: frozendict[str, int]
    placed: datetime | None = None
```

- `Literal` unions listing a table's keys become one enum with members holding the rows, so keys and rows share one declaration
- Use a tagged union when cases carry different payloads or behavior. A field with one optional payload can use `datetime | None`
- `msgspec.convert` enforces field constraints from `Meta`. Constructors invoke `__post_init__` for invariants that apply to every construction
- Class patterns name the fields they read, as in `case Order(placed=None)`. Positional patterns depend on `__match_args__`
- `frozendict` hashes when its values hash, so a record holding one keys a `dict` or a `@cache`, and `held | {key: value}` returns a new one
- `NewType("ItemId", int)` brands an identity at no runtime cost, msgspec decodes it as its base, and `Annotated[ItemId, Meta(ge=1)]` bounds it
- `copy.replace(order, placed=at)` checks each keyword of a concrete record, `msgspec.structs.replace` keeps a `Self`, union, or type parameter type
- Generic records decode as parametrized (`Box[Order]`), an unparametrized parameter as its bound or `Any`, never its default
- `msgspec.UNSET` tells an omitted key from `null`, and `KEEP = sentinel("KEEP")` tells "unchanged" from `None`, tested by `is KEEP`
- `@case` classes with `tag: Literal["placed"] = tag()` form `TaggedUnion[Draft | Placed]` for a pydantic wire, msgspec `tag_field` records the rest

## [02]-[FUNCTIONS]

Put dependencies before the subject when callers bind them with `partial`. Use keyword-only parameters for options callers vary by name. A factory can build a reusable decoder and return its bound operation.

```python
def decoder[T](form: TypeForm[T], /) -> Callable[[bytes], Result[T, msgspec.DecodeError]]:
    return catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)
```

- `decoder(Order)` builds one `Decoder` per factory call. Reuse its returned reader across inputs with the same schema
- `TypeForm[T]` couples a decoder's input schema, including unions and `Annotated`, to its output type
- A constrained parameter such as `[N: (int, Decimal, Fraction)]` ties an input and output of the same numeric kind
- Bounds name a `Protocol` of the members a body reads (`[R: io.Reader[bytes]]`) in place of a wrapper class per unrelated type
- `TypeIs[T]` predicates narrow both branches and `filter`, so `tuple(filter(is_order, values))` types `tuple[Order, ...]` with no `cast`
- Use `**P` to preserve a callable signature and `Concatenate` to add positional parameters. Use `*Ts` to relate a tuple to positional arguments
- Use typed overloads when each argument has a distinct payload inside a wrapper and each payload goes to a corresponding callback parameter
- Keyword sets shared across signatures are one `closed=True` `TypedDict` spread as `**options: Unpack[Options]`, `extra_items=V` types open objects
- `@curry_flip(1)` defines data-last steps (`mapped(f)(source)`), `pipeable(f, *rest)` builds one at a call site, and `Placeholder` fails ty and mypy
- `pipe(x, f, g)` and `.pipe(f, g)` on an `Option`, `Result`, or `Block` apply steps, `compose(f, g)` returns them, `flip(f)` swaps a pair's order
- `attrgetter`, `itemgetter`, and `methodcaller` type results `Any`, so accessors are unbound methods (`str.casefold`), `fst`, `snd`, or lambdas
- Functions called by name are a `def`, as mypy types a bound lambda untyped, and so are `Result` predicates joining reads by `and` or `or`
- Generic `def`s returning a `Result` bind a prefix through a closure, as ty types their `partial` as `Error`

## [03]-[BRANCHING]

Use `match` to name and unpack cases. A conditional expression selects between two values. An early return can finish a case before the main path begins.

```python
class Add(msgspec.Struct, frozen=True, kw_only=True):
    sku: str
    count: int


class Place(msgspec.Struct, frozen=True, kw_only=True):
    at: datetime


def stepped(order: Order, command: Add | Place, /) -> Order:
    match order.placed, command:
        case datetime(), _:
            return order
        case None, Add(sku=sku, count=count):
            lines = order.lines | {sku: order.lines.get(sku, 0) + count}
            return copy.replace(order, lines=lines)
        case None, Place(at=at):
            return copy.replace(order, placed=at)
```

Matching both fields keeps the state transition together. A new command introduces a case for an order that has yet to be placed.

- Tuple subjects narrow one position at a time under mypy, so an early arm closes one position with `_` and later arms enumerate the rest
- Guards hold pure tests no pattern states and bind a walrus (`if (left := stock - count) >= 0`), mypy matches `[first, *_]` over `object`, not `T`
- Class patterns match instances of the named class and unpack selected attributes. Alternatives can share an arm when they bind the same names
- Mapping patterns (`{"kind": str(kind)}`) match a `dict` or a `frozendict`, and `case dict():` misses a `frozendict`, which subclasses no `dict`
- A traversal can call a case-specific projection that returns zero or more parts and flatten the results
- Use exhaustive patterns for a closed decision and a method or `functools.singledispatch` where callers can add cases
- Tokens decode once into a member holding its behavior through `msgspec.convert`, which calls `_missing_`, as mypy checks `Unit(x)` against `__new__`
- `Some(x).filter(test).map(f)`, `Ok(x).filter_with(test, fault)`, and `Ok(x).filter(test, error)` take functions of `x`, other tests are conditionals
- `min(max(x, low), high)` clamps, and an absent bound or partner holds a comparable value (`-math.inf`, `zip_longest(a, b, fillvalue=0.0)`)
- Filter rows when every predicate applies independently. Use a guard when a later read depends on an earlier result
- Truth tests (`pipe or BytesIO()`, `filter(find, names)`) read one type with no falsy value, and an optional number or text tests `is None`
- `dict.get`, `next`, `max`, and `or_else` build a default per call, `default_with` and `or_else_with` call a function, on a `Result` with its error
- `IntEnum` floors ascending from zero compare as `int`, so `TIERS[bisect(TIERS, total) - 1]` over `TIERS = tuple(Tier)` replaces a threshold chain

## [04]-[ITERATION]

Traversals take the combinator naming their shape, and one generic recursive class serves every fold over its structure:

```python
class Tree[T](msgspec.Struct, frozen=True):
    value: T
    children: tuple[Tree[T], ...] = ()

    def fold[R](self, algebra: Callable[[T, tuple[R, ...]], R], /) -> R:
        return algebra(self.value, tuple(child.fold(algebra) for child in self.children))
```

`tree.fold(lambda _, depths: 1 + max(depths, default=0))` computes tree depth.

- Recursive folds use the call stack. Use a traversal with an explicit frontier when input depth is unbounded and a visited set when nodes can repeat
- Build a large collection in one pass and freeze it at the boundary. Repeated mapping unions copy accumulated entries at each step
- `reduce(stepped, commands, order)` folds, `accumulate(commands, stepped, initial=order)` scans states `pairwise` compares, `next` ends at a match
- Python 3.15 comprehensions can unpack iterable parts with `*` and merge mappings with `**`. Use `chain.from_iterable` to flatten on earlier hosts. [PEP 798](https://peps.python.org/pep-0798/)
- `for a, b in (f(x),)` binds what inner clauses share, and a tuple key (`(at > now, abs(at - now))`) merges ordered searches into one `min`
- `Seq` over a generator iterates once, and `Block` holds a source read more than once
- `dict.fromkeys(map(shaped, languages))` keeps distinct results in first-seen order, `dict(sorted(rows, reverse=True))` each key's least row
- Arrays fill from one flat comprehension and `reshape`, row pairs compare by broadcasting (`starts[:, None] - ends`), and `math.inf` marks absence
- Dependency orders come from `graphlib.TopologicalSorter(graph).static_order()`, reachability from a package (`networkx.descendants(graph, seed)`)
- Fixed points compare whole states, `next(a for a, b in pairwise(more_itertools.iterate(step, x)) if a == b)`, `iter(read, b"")` reads to a sentinel

Combinators name each traversal shape, the standard form over `tuple` results and the expression form over `Block`, `Seq`, and `Map`:

| [INDEX] | [SHAPE]   | [STANDARD]                                              | [EXPRESSION]                                            |
| :-----: | :-------- | :------------------------------------------------------ | :------------------------------------------------------ |
|  [01]   | Choose    | `tuple(*f(x).to_list() for x in xs)`                    | `Block.choose(f)`, `Seq.choose(f)`, `Block.collect(f)`  |
|  [02]   | First hit | `next(hits, None)`                                      | `Seq.try_pick(f)`, `Block.try_head()`                   |
|  [03]   | Split     | `more_itertools.partition`, failures first              | `Block.partition(test)`, passes first                   |
|  [04]   | Group     | `groupby`, `more_itertools.map_reduce`                  | `Map.change(key, f)` over held `Option`, `Map.try_find` |
|  [05]   | Thread    | `accumulate(xs, f, initial=state)`                      | `Seq.scan(f, state)`, `seq.fold_back(f, xs)(state)`     |
|  [06]   | Unfold    | `more_itertools.iterate(step, seed)`, `iter(read, b"")` | `Block.unfold(step, seed)` until `Nothing`              |

## [05]-[FAILURE]

Use `Result` for expected failures a caller can handle. Convert a dependency's expected exceptions where it is called.

```python
def collected[T, E](results: Collection[Result[T, E]], /) -> Result[tuple[T, ...], tuple[E, *tuple[E, ...]]]:
    match tuple(result.error for result in results if isinstance(result, Error)):
        case (first, *rest):
            return Error((first, *rest))
        case _:
            return Ok(tuple(result.ok for result in results if isinstance(result, Ok)))
```

- `bind` stops at the first error. `traverse(f, block)` calls `f` from last to first and returns the first error in input order. `collected` keeps all errors
- `Result.map2(other, f)` takes its partner first and `Option.map2(f, other)` its function first, each keeping the first absence or error
- Steps failing with different records chain directly: `bind` infers `Error[Missing] | Error[Conflict]`, and returns declare `Missing | Conflict`
- `pipeline(parsed, checked)` composes `Result` steps into one function, `extra.option.pipeline` `Option` steps, and `.apply(Ok(f))` runs a held one
- `@effect.result[T, E]()` binds `T` steps by `x = yield from step` and `return`s the value, `effect.option` alike, and `effect.try_` catches no raise
- `T | None` holds plain absence. `Option` supports chaining and distinguishes a nested absence (`Option[Option[T]]`)
- Conversions take their member (`to_option()`, `option.of_result`, `option.of_optional`, `to_result_with(f)`), and `merge()` unwraps `Result[T, T]`
- Decoders in msgspec stop at the first refused field, and `pydantic.TypeAdapter(T).validate_json` over a model or `TypedDict` reports every one
- `catch(f, exception=E)` and `@catch(exception=E)` wrap a sync return in `Ok` and pass a returned `Result` through, one class per call
- Stacked `@catch` types the inner `Result` as the success under ty and drops error types under mypy, so a second class reads as a value
- `catch(tuple[T, ...], exception=E)(rows)` converts a raise from any row a generator yields, and the generator's first iterable evaluates outside it
- `except* OSError` and `ExceptionGroup.split` sort a task group's defects, as tasks return expected failures and a raised defect cancels siblings
- Programs with the standard library alone convert at one `try`, `except A, B:` binding no name, `except (A, B) as error:` one its handler reads

## [06]-[EFFECTS]

Keep calculations independent of native resources. The operation that owns the resources acquires them, applies effects in order, and releases them. Independent reads can share a caller's worker limit.

```python
@catch(exception=OSError)
def read_file(path: Path, /) -> bytes:
    return path.read_bytes()


async def read_files(paths: Collection[Path], limiter: CapacityLimiter, /) -> tuple[Result[bytes, OSError], ...]:
    return tuple(await amap(lambda path: to_thread.run_sync(read_file, path, limiter=limiter), paths))
```

- `amap` starts one task per input and returns results in input order. Use a bounded stream with a worker pool for unbounded input
- Writes that commit together run in one transaction
- Capabilities (store, clock, random source) enter as one `Protocol` value the shell builds, and `partial` binds it into each step
- Register each release as its resource is acquired. `ExitStack.pop_all()` transfers the completed scope to its owner
- `CapacityLimiter` bounds concurrent work, `fail_after` sets a timeout, and `move_on_after(timeout, shield=True)` shields cleanup from cancellation
- Releases in `finally` hold no `return`, `break`, or `continue`, which discard the raised exception and draw a `SyntaxWarning`
- `to_thread.run_sync` runs blocking calls, `to_interpreter.run_sync` pure CPU work, `to_process.run_sync` work on `msgspec` subinterpreters refuse
- `InterpreterPoolExecutor().map(f, xs)` runs CPU work from sync code, and interpreters re-import `f`'s module, so its top level stays import-safe
- `await outcome.amap(fetch)` and `abind` run an async step inside an `Option` or `Result`
- `@effect.async_result[T, E]()` binds `x = await step` in a body holding `yield`, and a body without one raises `EffectError` from an awaited `Error`
- `anyio.functools.reduce` folds an async iterable through an async step, and `anyio.itertools` holds `batched`, `groupby`, and `pairwise` for one
- `lazy import <module>` defers a module's load, with every import-time effect, to the first read of its name

## [07]-[DENSITY]

Derive behavior from the declaration that owns it. For closed sets with a fixed property per member, keep those properties on the member.

```python
class Unit(StrEnum):
    GRAM = "g", Fraction(1)
    KILOGRAM = "kg", Fraction(1000)
    POUND = "lb", Fraction(45359237, 100000)

    factor: Fraction

    def __new__(cls, symbol: str, factor: Fraction) -> Self:
        unit = str.__new__(cls, symbol)
        unit._value_, unit.factor = symbol, factor
        return unit

    def __call__(self, target: Unit, amount: Fraction, /) -> Fraction:
        return amount * self.factor / target.factor
```

`msgspec.convert("kg", Unit)` and `msgspec.json.decode(raw, type=Unit)` read a symbol, and `partial(Unit.POUND, Unit.GRAM)` converts pounds to grams:
- `_value_` set in `__new__` keys lookup by symbol, and one set in `__init__` keys it by the whole row
- Tables derive from `msgspec.inspect.type_info(Config)` (wire names, defaults, constraints) and `get_args(State.__value__)` (a union's cases)
- Read names and capabilities from native declarations when the host owns them. Explicit wire names keep serialized data independent of Python renames
- Runtime readers of annotations call `annotationlib.get_annotations(cls, format=Format.FORWARDREF)`, which resolves names declared later
- Text a record renders comes from a changed record (`copy.replace(name, suffixes=()).text`) in place of string surgery on its output
- `t"..."` literals iterate as `str` and `Interpolation` parts, so one renderer escapes each value by its target's rule in place of a helper per query
- `__init_subclass__` and `__set_name__` derive class facts at class creation, in place of a registration call per class or a member's name string

## [08]-[SMELLS]

Each smell rebuilds into the form its section teaches:

| [INDEX] | [SMELL]                                                | [REBUILD]                                                                      |
| :-----: | :----------------------------------------------------- | :----------------------------------------------------------------------------- |
|  [01]   | Alias that only shortens a spelling                    | Inline type. Declare a named union where consumers share the cases             |
|  [02]   | Record one signature or decode reads                   | Inline annotation, local, or `decode(raw, type=...)`                           |
|  [03]   | Record carrying one call's arguments                   | Keyword-only parameters of that call                                           |
|  [04]   | Patch, DTO, or wire record mirroring an owner          | Owner with `rename=`, patched by `convert(to_builtins(order) \| patch, Order)` |
|  [05]   | Property rebuilding a collection on each read          | Field holding that collection                                                  |
|  [06]   | Class per kind with the same fields                    | `Enum` of tuple rows set in `__new__`                                          |
|  [07]   | Record of `bool` fields                                | `Flag` members                                                                 |
|  [08]   | Classes differing in one field type                    | One generic class                                                              |
|  [09]   | Record of same-typed fields named by a known set       | `frozendict[Kind, V]`                                                          |
|  [10]   | Class whose sole purpose is a decoder constraint       | `Annotated[T, Meta(...)]` where the decoder enforces it                         |
|  [11]   | Class whose sole purpose is binding arguments          | `partial` or a callable returned by a factory                                  |
|  [12]   | `bool`, enum, or one-use union selecting a path        | Function or package value it selects, passed by its caller                     |
|  [13]   | `isinstance` chain, or a pass per type                 | `match` class patterns in one pass, or `singledispatch`                        |
|  [14]   | String tested for its kind (`":" in key`)              | Union with a type per kind (`str \| int \| None`)                              |
|  [15]   | `id(node)` keys and `enumerate` index sets             | Objects as keys, `held[1:]`, or `zip(*columns)`                                |
|  [16]   | `x = f(item)` then `if x:` in a loop                   | Walrus in a comprehension filter or a guard                                    |
|  [17]   | A loop collecting the first entry per key              | `dict(reversed(rows))` when iteration order is irrelevant                       |
|  [18]   | Rebuilding an immutable mapping for each bulk edit     | Build the new mapping once, then freeze it                                     |
|  [19]   | Searching a source by collecting all matches           | `next(hits, None)` or `Seq.try_pick`                                            |
|  [20]   | Repeated traversal logic for one structure             | A shared traversal, or `fold` with a typed algebra                             |
|  [21]   | Branches manually reconstructing `Ok` and `Error`      | `map`, `bind`, or `map_error` according to the transition                       |
|  [22]   | `try` copied across functions                          | `catch(f, exception=E)`, or `@catch` on each raising `def`                     |
|  [23]   | Eager `or_else(build())` or `dict.get(k, build())`     | `default_with`, `or_else_with`, `filter_with`, or conditional expression       |
|  [24]   | Handle or listener registered outside a scope          | `ExitStack.callback`, or a context manager restoring entry state               |
|  [25]   | One `match` arm spanning a whole algorithm             | Flat chain of owner calls, each unowned step a member of its read type         |
