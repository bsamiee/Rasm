# [PYTHON]

Functional, expression-oriented Python 3.15 under ty and mypy strict: shapes, signatures, decisions, traversals, failures, effects, and derivation.

## [01]-[SHAPES]

Shapes exist only for an invariant a constructor or decoder enforces, a case consumers match apart, or operations no package type owns:

```python
type Sku = Annotated[str, msgspec.Meta(pattern=r"^[A-Z]{3}-\d{4}$")]


class Order(msgspec.Struct, frozen=True):
    lines: Annotated[frozendict[Sku, Annotated[int, msgspec.Meta(ge=1)]], msgspec.Meta(min_length=1)]
    placed: Annotated[datetime, msgspec.Meta(tz=True)] | None = None
```

- `Literal` unions listing a table's keys become one enum with members holding the rows, so keys and rows share one declaration
- Fields a status gates become one tagged case per status, and `Draft | Placed(at)` holding `1 + |datetime|` values becomes `datetime | None`
- Constructors skip `Meta`, store `int` in a `float` field `case float():` misses, `msgspec.convert` validates, `__post_init__` checks across fields
- `__match_args__` lists a msgspec record's positional fields, so `case Order(lines, None)` matches by position, and `kw_only=True` empties it
- `frozendict` hashes when its values hash, so a record holding one keys a `dict` or a `@cache`, and `held | {key: value}` returns a new one
- `NewType("ItemId", int)` brands an identity at no runtime cost, msgspec decodes it as its base, and `Annotated[ItemId, Meta(ge=1)]` bounds it
- `copy.replace(order, placed=at)` checks each keyword of a concrete record, `msgspec.structs.replace` keeps a `Self`, union, or type parameter type
- Generic records decode as parametrized (`Box[Order]`), an unparametrized parameter as its bound or `Any`, never its default
- `msgspec.UNSET` tells an omitted key from `null`, and `KEEP = sentinel("KEEP")` tells "unchanged" from `None`, tested by `is KEEP`
- `@case` classes with `tag: Literal["placed"] = tag()` form `TaggedUnion[Draft | Placed]` for a pydantic wire, msgspec `tag_field` records the rest

## [02]-[FUNCTIONS]

Parameters run dependency, policy, then subject behind `/`, so `partial` binds a prefix, and a prefix building a costly value returns a closure:

```python
def decoder[T](form: TypeForm[T], /) -> Callable[[bytes], Result[T, msgspec.DecodeError]]:
    return catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)
```

- `decoder(Order)` builds one `Decoder` per form, and steps repeating arguments inside one call are cached in a local (`cache(partial(split, table))`)
- `TypeForm[T]` accepts `Annotated` and unions, and constrained `[N: (int, Decimal, Fraction)]` returns the argument's type, each replacing overloads
- Bounds name a `Protocol` of the members a body reads (`[R: io.Reader[bytes]]`) in place of a wrapper class per unrelated type
- `TypeIs[T]` predicates narrow both branches and `filter`, so `tuple(filter(is_order, values))` types `tuple[Order, ...]` with no `cast`
- Decorators keep signatures through `**P`, tie argument tuples through `*Ts` (`Callable[[*Ts], R]`), and prepend parameters through `Concatenate`
- Keyword sets shared across signatures are one `closed=True` `TypedDict` spread as `**options: Unpack[Options]`, `extra_items=V` types open objects
- `@curry_flip(1)` defines data-last steps (`mapped(f)(source)`), `pipeable(f, *rest)` builds one at a call site, and `Placeholder` fails ty and mypy
- `pipe(x, f, g)` and `.pipe(f, g)` on an `Option`, `Result`, or `Block` apply steps, `compose(f, g)` returns them, `flip(f)` swaps a pair's order
- `attrgetter`, `itemgetter`, and `methodcaller` type results `Any`, so accessors are unbound methods (`str.casefold`), `fst`, `snd`, or lambdas
- Functions called by name are a `def`, as mypy types a bound lambda untyped, and so are `Result` predicates joining reads by `and` or `or`
- Generic `def`s returning a `Result` bind a prefix through a closure, as ty types their `partial` as `Error`

## [03]-[BRANCHING]

Decisions are one `match` over typed facts, and a tuple subject matches state against command in one arm set:

```python
def stepped(order: Order, command: Add | Place, /) -> Order:
    match order.placed, command:
        case datetime(), _:
            return order
        case None, Add(sku, count):
            return copy.replace(order, lines=order.lines | {sku: order.lines.get(sku, 0) + count})
        case None, Place(at):
            return copy.replace(order, placed=at)
```

`Add` holds `sku` and `count`, `Place` holds `at`, and a new command fails mypy's `exhaustive-match` (`tuple[None, Cancel]`) and ty:
- Tuple subjects narrow one position at a time under mypy, so an early arm closes one position with `_` and later arms enumerate the rest
- Guards hold pure tests no pattern states and bind a walrus (`if (left := stock - count) >= 0`), mypy matches `[first, *_]` over `object`, not `T`
- Keyword class patterns match any object holding the attributes, and alternatives binding one name share an arm: `Not(expr=part) | Await(value=part)`
- Mapping patterns (`{"kind": str(kind)}`) match a `dict` or a `frozendict`, and `case dict():` misses a `frozendict`, which subclasses no `dict`
- `match` has no expression form, so a decision per element is a function returning parts or `()`, unpacked by `*parts(item) for item in items`
- Closed case sets take one `match` per operation, open sets one method per case or one handler per class under `functools.singledispatch`
- Tokens decode once into a member holding its behavior through `msgspec.convert`, which calls `_missing_`, as mypy checks `Unit(x)` against `__new__`
- `Some(x).filter(test).map(f)`, `Ok(x).filter_with(test, fault)`, and `Ok(x).filter(test, error)` take functions of `x`, other tests are conditionals
- `min(max(x, low), high)` clamps, and an absent bound or partner holds a comparable value (`-math.inf`, `zip_longest(a, b, fillvalue=0.0)`)
- Independent tests are `(refused, message)` rows one comprehension filters, ordered ones `a if p else b if q else c`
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

Algebras receive a node's value and its children's results: `tree.fold(lambda _, depths: 1 + max(depths, default=0))` reads depth:
- Recursion follows data depth, as CPython eliminates no tail call and no checker ties the arguments `@tailrec` replays to its signature
- Recursion takes what its guard reads, a held key (`masked(key, held)`) or a cyclic path (`walk(child, *within, node)`), `@cache` sharing DAG nodes
- `reduce(stepped, commands, order)` folds, `accumulate(commands, stepped, initial=order)` scans states `pairwise` compares, `next` ends at a match
- Comprehensions flatten each element's parts by `*` (`[*hit.groups() for line in lines if (hit := rx.match(line))]`) and merge mappings by `**`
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

Absence and expected failure are values typed by an error union, defects raise, and one boundary converts each raising call:

```python
def validated[T, E](results: Collection[Result[T, E]], /) -> Result[tuple[T, ...], tuple[E, *tuple[E, ...]]]:
    match tuple(*result.swap().to_option().to_list() for result in results):
        case (first, *rest):
            return Error((first, *rest))
        case _:
            return Ok(tuple(*result.to_option().to_list() for result in results))
```

- `bind` stops at the first error, `traverse(f, block)` calls `f` on each item from the last and keeps the first error by input order, `validated` all
- `Result.map2(other, f)` takes its partner first and `Option.map2(f, other)` its function first, each keeping the first absence or error
- Steps failing with different records chain directly: `bind` infers `Error[Missing] | Error[Conflict]`, and returns declare `Missing | Conflict`
- `pipeline(parsed, checked)` composes `Result` steps into one function, `extra.option.pipeline` `Option` steps, and `.apply(Ok(f))` runs a held one
- `@effect.result[T, E]()` binds `T` steps by `x = yield from step` and `return`s the value, `effect.option` alike, and `effect.try_` catches no raise
- `T | None` with `match` holds absence that never nests, and `Option` holds absence that nests (`Option[Option[T]]`) or chains
- Conversions take their member (`to_option()`, `option.of_result`, `option.of_optional`, `to_result_with(f)`), and `merge()` unwraps `Result[T, T]`
- Decoders in msgspec stop at the first refused field, and `pydantic.TypeAdapter(T).validate_json` over a model or `TypedDict` reports every one
- `catch(f, exception=E)` and `@catch(exception=E)` wrap a sync return in `Ok` and pass a returned `Result` through, one class per call
- Stacked `@catch` types the inner `Result` as the success under ty and drops error types under mypy, so a second class reads as a value
- `catch(tuple[T, ...], exception=E)(rows)` converts a raise from any row a generator yields, and the generator's first iterable evaluates outside it
- `except* OSError` and `ExceptionGroup.split` sort a task group's defects, as tasks return expected failures and a raised defect cancels siblings
- Programs with the standard library alone convert at one `try`, `except A, B:` binding no name, `except (A, B) as error:` one its handler reads

## [06]-[EFFECTS]

Cores return effects as data and one shell runs them under structured concurrency, where independent reads share the caller's `CapacityLimiter`:

```python
@catch(exception=OSError)
def read_file(path: Path, /) -> bytes:
    return path.read_bytes()


async def read_files(paths: Iterable[Path], limiter: CapacityLimiter, /) -> tuple[Result[bytes, OSError], ...]:
    return tuple(await amap(lambda path: to_thread.run_sync(read_file, path, limiter=limiter), paths))
```

- `amap` returns results in input order, and unbounded input takes a bounded memory stream a fixed number of worker tasks read
- Writes that commit together run in one transaction
- Capabilities (store, clock, random source) enter as one `Protocol` value the shell builds, and `partial` binds it into each step
- `CapacityLimiter` bounds concurrency, `fail_after` sets a deadline, `ExitStack.callback` adds a release, `move_on_after(5, shield=True)` shields it
- Releases in `finally` hold no `return`, `break`, or `continue`, which discard the raised exception and draw a `SyntaxWarning`
- `to_thread.run_sync` runs blocking calls, `to_interpreter.run_sync` pure CPU work, `to_process.run_sync` work on `msgspec` subinterpreters refuse
- `InterpreterPoolExecutor().map(f, xs)` runs CPU work from sync code, and interpreters re-import `f`'s module, so its top level stays import-safe
- `await outcome.amap(fetch)` and `abind` run an async step inside an `Option` or `Result`
- `@effect.async_result[T, E]()` binds `x = await step` in a body holding `yield`, and a body without one raises `EffectError` from an awaited `Error`
- `anyio.functools.reduce` folds an async iterable through an async step, and `anyio.itertools` holds `batched`, `groupby`, and `pairwise` for one
- `lazy import <module>` defers a module's load, with every import-time effect, to the first read of its name

## [07]-[DENSITY]

Repetition collapses into one declaration with values driving behavior, one derivation from a type, or one generic member:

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
- Runtime readers of annotations call `annotationlib.get_annotations(cls, format=Format.FORWARDREF)`, which resolves names declared later
- Text a record renders comes from a changed record (`copy.replace(name, suffixes=()).text`) in place of string surgery on its output
- `t"..."` literals iterate as `str` and `Interpolation` parts, so one renderer escapes each value by its target's rule in place of a helper per query
- `__init_subclass__` and `__set_name__` derive class facts at class creation, in place of a registration call per class or a member's name string

## [08]-[SMELLS]

Each smell rebuilds into the form its section teaches:

| [INDEX] | [SMELL]                                                | [REBUILD]                                                                      |
| :-----: | :----------------------------------------------------- | :----------------------------------------------------------------------------- |
|  [01]   | Alias of a type, instantiation, or function type       | Type spelled at its use, or a record declared for the concept                  |
|  [02]   | Record one signature or decode reads                   | Inline annotation, local, or `decode(raw, type=...)`                           |
|  [03]   | Record carrying one call's arguments                   | Keyword-only parameters of that call                                           |
|  [04]   | Patch, DTO, or wire record mirroring an owner          | Owner with `rename=`, patched by `convert(to_builtins(order) \| patch, Order)` |
|  [05]   | Property rebuilding a collection on each read          | Field holding that collection                                                  |
|  [06]   | Class per kind with the same fields                    | `Enum` of tuple rows set in `__new__`                                          |
|  [07]   | Record of `bool` fields                                | `Flag` members                                                                 |
|  [08]   | Classes differing in one field type                    | One generic class                                                              |
|  [09]   | Record of same-typed fields named by a known set       | `frozendict[Kind, V]`                                                          |
|  [10]   | Class wrapping one validated value                     | `Annotated[T, Meta(...)]` decoded at boundary                                  |
|  [11]   | Class holding configuration and one method             | `partial` over a function, or a closure returned by a prefix                   |
|  [12]   | `bool`, enum, or one-use union selecting a path        | Function or package value it selects, passed by its caller                     |
|  [13]   | `isinstance` chain, or a pass per type                 | `match` class patterns in one pass, or `singledispatch`                        |
|  [14]   | String tested for its kind (`":" in key`)              | Union with a type per kind (`str \| int \| None`)                              |
|  [15]   | `id(node)` keys and `enumerate` index sets             | Objects as keys, `held[1:]`, or `zip(*columns)`                                |
|  [16]   | `x = f(item)` then `if x:` in a loop                   | Walrus in a comprehension filter or a guard                                    |
|  [17]   | `held.setdefault(key, value)` in a loop                | `dict(reversed(rows))`, keeping each key's first row                           |
|  [18]   | `pop` and `update` on a `dict` inside a loop           | `reduce` returning `held \| {key: value}` over a `frozendict`                  |
|  [19]   | `for` holding an early `return`                        | `next(hits, None)`, `Seq.try_pick`, or `bind` folded by `reduce`               |
|  [20]   | Accumulators, stack, or trampoline in a walk           | Recursive function, or `fold` with an algebra                                  |
|  [21]   | `match` re-wrapping `Ok` and `Error`, or `.value` read | `map`, `bind`, `map_error`, `default_with`, or one boundary `match`            |
|  [22]   | `try` copied across functions                          | `catch(f, exception=E)`, or `@catch` on each raising `def`                     |
|  [23]   | Eager `or_else(build())` or `dict.get(k, build())`     | `default_with`, `or_else_with`, `filter_with`, or conditional expression       |
|  [24]   | Handle or listener registered outside a scope          | `ExitStack.callback`, or a context manager restoring entry state               |
|  [25]   | One `match` arm spanning a whole algorithm             | Flat chain of owner calls, each unowned step a member of its read type         |
