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

- `Literal` unions listing a table's keys become one enum whose members hold the rows, so keys and rows share one declaration
- Fields a status gates become one tagged case per status, and `Draft | Placed(at)` holding `1 + |datetime|` values becomes `datetime | None`
- Constructors skip `Meta` and store `int` in a `float` field `case float():` misses, and `msgspec.convert(mapping, Order)` validates and converts
- `__match_args__` lists a msgspec record's positional fields, so `case Order(lines, None)` matches by position, and `kw_only=True` empties it
- `NewType("ItemId", int)` brands an identity at no runtime cost, msgspec decodes it as its base, and `Annotated[ItemId, Meta(ge=1)]` bounds it
- `copy.replace(order, placed=at)` checks each keyword of a concrete record, and `msgspec.structs.replace` keeps a union's or type parameter's type
- `msgspec.UNSET` tells an omitted key from `null`, and `sentinel("KEEP")` tells "unchanged" from `None`, matched by `case sentinel():`

## [02]-[FUNCTIONS]

Parameters run dependency, policy, then subject behind `/`, so `partial` binds a prefix, and a prefix building a costly value returns a closure:

```python
def decoder[T](form: TypeForm[T], /) -> Callable[[bytes], Result[T, msgspec.DecodeError]]:
    return catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)
```

- `decoder(Order)` builds one `Decoder` per form, and steps repeating arguments inside one call are cached in a local (`cache(partial(split, table))`)
- `TypeForm[T]` accepts `Annotated` and unions, and constrained `[N: (int, Decimal, Fraction)]` returns the argument's type, each replacing overloads
- `TypeIs[T]` predicates narrow both branches and `filter`, so `tuple(filter(is_order, values))` types `tuple[Order, ...]` with no `cast`
- Decorators keep signatures through `**P`, tie argument tuples through `*Ts` (`Callable[[*Ts], R]`), and prepend parameters through `Concatenate`
- Keyword sets shared across signatures are one `closed=True` `TypedDict` each spreads as `**options: Unpack[Options]`
- `@curry_flip(1)` defines data-last steps (`mapped(f)(source)`), `pipeable(f, *rest)` builds one at a call site, and `Placeholder` fails ty and mypy
- `attrgetter`, `itemgetter`, and `methodcaller` type results `Any`, so point-free accessors are unbound methods (`str.casefold`) or lambdas
- Functions called by name are a `def`, as mypy types a bound lambda untyped, and so are `Result` predicates joining reads by `and` or `or`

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
- `match` has no expression form, so a decision per element is a function returning parts or `()`, unpacked by `*parts(item) for item in items`
- Closed case sets take one `match` per operation, open sets one method per case or one handler per class under `functools.singledispatch`
- Tokens decode once into a member holding its behavior through `msgspec.convert`, which calls `_missing_`, as mypy checks `Unit(x)` against `__new__`
- `Some(x).filter(test).map(f)` and `Ok(x).filter_with(test, fault)` take functions of `x`, other tests are conditionals (`(x,) if test else ()`)
- `min(max(x, low), high)` clamps, and an absent bound or partner holds a comparable value (`-math.inf`, `zip_longest(a, b, fillvalue=0.0)`)
- Independent tests are `(refused, message)` rows one comprehension filters, ordered ones `a if p else b if q else c`, and a tested effect an `if`
- Truth tests (`pipe or BytesIO()`, `filter(find, names)`) read one type with no falsy value, and an optional number or text tests `is None`
- `dict.get`, `next`, `max`, and `or_else` evaluate a default on every call, `default_with` takes a function, and cheap tests precede costly reads
- `IntEnum` floors ascending from zero compare as `int`, so `TIERS[bisect(TIERS, total) - 1]` over `TIERS = tuple(Tier)` replaces a threshold chain

## [04]-[ITERATION]

Loops become the combinator naming their shape, and one generic recursive class serves every fold over its structure:

```python
class Tree[T](msgspec.Struct, frozen=True):
    value: T
    children: tuple[Tree[T], ...] = ()

    def fold[R](self, algebra: Callable[[T, tuple[R, ...]], R], /) -> R:
        return algebra(self.value, tuple(child.fold(algebra) for child in self.children))
```

Algebras receive a node's value and its children's results: `tree.fold(lambda _, depths: 1 + max(depths, default=0))` reads depth:
- Recursion follows data depth alone, as CPython eliminates no tail call and `@tailrec` fails mypy, and `@cache` computes acyclic nodes once
- Recursion takes what its guard reads, a held value's key (`masked(key, held)`) or a cyclic graph's path (`walk(child, *within, node)`)
- `reduce(stepped, commands, order)` folds, `accumulate(commands, stepped, initial=order)` scans states `pairwise` compares, `next` ends at a match
- Walrus filters bind what they test (`*hit.groups() for line in lines if (hit := rx.match(line))`), `for a, b in (f(x),)` what inner clauses share
- `islice(hits, 1)` or `nlargest(1, hits, key=f)` yields one hit or none, and a tuple key (`(at > now, abs(at - now))`) merges ordered searches
- `dict.fromkeys(map(shaped, languages))` keeps distinct results in first-seen order, `dict(sorted(rows, reverse=True))` each key's least row
- Arrays fill from one flat comprehension and `reshape`, row pairs compare by broadcasting (`starts[:, None] - ends`), and `math.inf` marks absence
- State growing with its input stays a local `dict` returned as a `frozendict`, as a union per step copies every entry
- Graph walks call a package's reachability function or visit unseen nodes in `for node in iter(pending.pop, None)` over `pending = [None, *seeds]`
- Fixed points compare whole states, `next(a for a, b in pairwise(iterate(step, seed)) if a == b)`, and `iter(read, b"")` calls `read` to its sentinel
- `groupby` groups rows in key order, `more_itertools.map_reduce` any rows by first-seen key, its `partition` puts failing items first, `Block`'s last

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

- `bind` and `traverse(f, block)` stop at the first error, `map2` keeps a pair's first, and `validated` every one of a raw `list[Result[T, E]]`
- Steps failing with different records chain directly: `bind` infers `Error[Missing] | Error[Conflict]`, and returns declare `Missing | Conflict`
- `@effect.result[T, E]()` binds steps of differing types through `yield from` in a generator, `await outcome.abind(step)` an async step
- `T | None` with `match` holds absence that never nests, and `Option` holds absence that nests (`Option[Option[T]]`) or chains
- Decoders in msgspec stop at the first refused field, and `pydantic.TypeAdapter(T).validate_json` over a model or `TypedDict` reports every one
- Shells sort defects through `except*` or `ExceptionGroup.split`, as tasks return expected failures and a raised defect alone cancels siblings
- `catch(f, exception=E)` wraps a sync return in `Ok`, passes a `Result` through, and unites error types, where a raising await takes `try`
- `catch(tuple[T, ...], exception=E)(rows)` converts a raise from any row a generator yields, and the generator's first iterable evaluates outside it

## [06]-[EFFECTS]

Cores return effects as data, and one shell interprets them under structured concurrency:

```python
def planned[K, V: Hashable](wanted: Mapping[K, V], live: Mapping[K, V], /) -> frozendict[K, V | None]:
    return frozendict(wanted.items() - live.items()) | dict.fromkeys(live.keys() - wanted.keys())


@catch(exception=OSError)
def applied(path: Path, data: bytes | None, /) -> Path:
    match data:
        case None:
            path.unlink()
        case bytes():
            path.write_bytes(data)
    return path
```

`await anyio.gather(*(to_thread.run_sync(applied, *entry) for entry in plan.items()))` commits the plan a dry run prints, in plan order:
- Capabilities (store, clock, random source) enter as one `Protocol` value the shell builds, and `partial` binds it into each step
- `CapacityLimiter` bounds concurrency, `fail_after` sets a deadline, `ExitStack.callback` adds a release, and `CancelScope(shield=True)` shields it
- `anyio.to_interpreter.run_sync(f, *args)` runs pure CPU-bound work in a subinterpreter with its own GIL, `to_thread.run_sync` a blocking call
- `anyio.functools.reduce` folds an async iterable through an async step, and `anyio.itertools` holds `batched`, `groupby`, and `pairwise` for one
- `lazy import <module>` defers a module's load, with every import-time effect, to the first read of its name

## [07]-[DENSITY]

Repetition collapses into one declaration whose values drive behavior, one derivation from a type, or one generic member:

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
- Member data has no expression form: `__new__` assigns `_value_` and each field, as a `_value_` assigned in `__init__` keys lookup by the whole row
- Tables derive from `msgspec.inspect.type_info(Config)` (wire names, defaults, constraints) and `get_args(State.__value__)` (a union's cases)
- Text a record renders comes from a changed record (`copy.replace(name, suffixes=()).text`) in place of string surgery on its output
- `t"..."` literals iterate as `str` and `Interpolation` parts, so one renderer escapes each value by its target's rule in place of a helper per query
- `__init_subclass__` and `__set_name__` derive class facts at class creation, in place of a registration call per class or a member's name string

## [08]-[SMELLS]

Each smell rebuilds into the form its section teaches:

| [INDEX] | [SMELL]                                          | [REBUILD]                                                                      |
| :-----: | :----------------------------------------------- | :----------------------------------------------------------------------------- |
|  [01]   | Alias of a type, instantiation, or function type | Type spelled at its use, or a record declared for the concept                  |
|  [02]   | Record one signature or decode reads             | Inline annotation, local, or `convert(raw, type=...)`                          |
|  [03]   | Record carrying one call's arguments             | Keyword-only parameters of that call                                           |
|  [04]   | Patch, DTO, or wire record mirroring an owner    | Owner with `rename=`, patched by `convert(to_builtins(order) \| patch, Order)` |
|  [05]   | Property rebuilding a collection on each read    | Field holding that collection                                                  |
|  [06]   | Class per kind with the same fields              | `Enum` of tuple rows set in `__new__`                                          |
|  [07]   | Record of `bool` fields                          | `Flag` members                                                                 |
|  [08]   | Classes differing in one field type              | One generic class                                                              |
|  [09]   | Record of same-typed fields named by a known set | `frozendict[Kind, V]`                                                          |
|  [10]   | Class wrapping one validated value               | `Annotated[T, Meta(...)]` decoded at the boundary                              |
|  [11]   | Class holding configuration and one method       | `partial` over a function, or a function a prefix returns                      |
|  [12]   | `bool`, enum, or one-use union selecting a path  | Function or package value it selects, passed by its caller                     |
|  [13]   | `isinstance` chain, or a pass per type           | `match` class patterns in one pass, or `singledispatch`                        |
|  [14]   | String tested for its kind (`":" in key`)        | Union with a type per kind (`str \| int \| None`)                              |
|  [15]   | `id(node)` keys and `enumerate` index sets       | Objects as keys, `held[1:]`, or `zip(*columns)`                                |
|  [16]   | `held.setdefault(key, value)` in a loop          | `dict(reversed(rows))`, keeping each key's first row                           |
|  [17]   | `for` holding an early `return`                  | `next(hits, None)`, `Seq.try_pick`, or `traverse`                              |
|  [18]   | Accumulators, stack, or trampoline in a walk     | Recursive function, or `fold` with an algebra                                  |
|  [19]   | One `match` arm spanning a whole algorithm       | Function per algorithm returning values the next takes, composed in the arm    |
