# [PYTHON]

Functional, expression-oriented Python 3.15 under ty and mypy strict: shapes, signatures, decisions, traversals, failures, effects, and derivation.

## [01]-[SHAPES]

Counting values picks each shape: products multiply, sums add, and between shapes of equal count the one with fewer declarations stays:

```python
type Sku = Annotated[str, msgspec.Meta(pattern=r"^[A-Z]{3}-\d{4}$")]


class Order(msgspec.Struct, frozen=True):
    lines: Annotated[frozendict[Sku, Annotated[int, msgspec.Meta(ge=1)]], msgspec.Meta(min_length=1)]
    placed: Annotated[datetime, msgspec.Meta(tz=True)] | None = None
```

- `Draft | Placed(at)` holds `1 + |datetime|` values as `placed: datetime | None` does, so a sum with one payload case is an optional field
- Classes hold a decoded invariant, a case consumers match apart, or operations no package type owns, and others become aliases or functions
- One richer type replaces a family of thin ones: a type parameter, member data, `Flag` members, or a key type holds what each class restated
- Constructors skip `Meta` and decoders enforce it, so `msgspec.convert(mapping, Order)` is the smart constructor and `Order(...)` trusts its caller
- `__match_args__` lists a msgspec record's positional fields, so `case Order(lines, None)` matches by position, and `kw_only=True` empties it
- `NewType("ItemId", int)` brands an identity at no runtime cost, msgspec decodes it as its base, and `Annotated[ItemId, Meta(ge=1)]` bounds it
- `copy.replace(order, placed=at)` states a transition at its call site, ty checks each keyword against the fields, and mypy checks none
- `msgspec.UNSET` as a field default tells an omitted key from `null`, and `sentinel("KEEP")` tells "unchanged" from `None` in process code
- `case sentinel():` matches a sentinel, as a bare `case KEEP:` is a capture pattern binding every value

## [02]-[FUNCTIONS]

Parameters run dependency, policy, then subject behind `/`, so `partial` binds a prefix, and a prefix building a costly value returns a closure:

```python
def decoder[T](form: TypeForm[T], /) -> Callable[[bytes], Result[T, msgspec.DecodeError]]:
    return catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)
```

- `decoder(Order)` builds one `Decoder` per form, where `partial(decoded, Order)` over a two-parameter `decoded` builds one per call
- `catch` wraps a plain return in `Ok`, passes a returned `Result` through, and widens its error type to the union of both
- `TypeForm[T]` accepts aliases and unions, and constrained `[N: (int, Decimal, Fraction)]` returns the argument's type, each replacing overloads
- `*Ts` ties an argument tuple to its callable (`Callable[[*Ts], R]`), and `Concatenate` lets a decorator add or strip one leading parameter
- Policy groups become one record or `Unpack[Options]` over a `closed=True` `TypedDict`, and returns are a record, result, or `Never`
- `@curry_flip(1)` turns a data-first definition into data-last steps (`mapped(f)(source)`), and `pipeable(f, *rest)` does so at a call site
- `partial(f, Placeholder, at)` fails ty, and mypy types it `partial[R]` with no parameter check
- `attrgetter`, `itemgetter`, and `methodcaller` type results `Any`, so point-free accessors are unbound methods (`str.casefold`) or lambdas
- No checker types a higher-kinded parameter, so generic code varies the function over a fixed container, never the container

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
- Guards test what no pattern states and bind a walrus their arm reads (`if (left := stock - count) >= 0`), and a failed guard falls through
- Closed case sets with growing operations take one `match` per operation, open case sets with fixed operations one method per case
- `functools.singledispatch` selects a handler by the first argument's class from each handler's annotation, `singledispatchmethod` after `self`
- Tokens decode once into an enum member holding its behavior, so `Unit("kg")` replaces an `if` chain over strings and `_missing_` maps aliases
- `__and__`, `__or__`, and `__invert__` on a predicate record make `bulk & ~placed` one value `filter` and `partition` take
- `__missing__` on a `dict` subclass computes an absent key's value in place of a `key in table` test
- `IntEnum` floors ascending from zero compare as `int`, so `TIERS[bisect(TIERS, total) - 1]` over `TIERS = tuple(Tier)` replaces a threshold chain
- `x or default` treats `0` and `""` as absent, and `dict.get`, `next`, `max`, and `getattr` take the default as an argument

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
- Recursion follows data depth alone, as CPython eliminates no tail call, and ty types a `@tailrec` result `T | TailCall`
- `reduce(stepped, commands, order)` folds a `(State, Event) -> State` step, and `accumulate(commands, stepped, initial=order)` scans every state
- `Block.unfold(step, seed)` grows a collection from an `S -> Option[tuple[T, S]]` step
- Walrus filters bind what they test and the element reads: `frozenset(*hit.groups() for line in lines if (hit := pattern.fullmatch(line)))`
- Fixed points read `next(a for a, b in pairwise(iterate(step, seed)) if a == b)`, and `iter(read, b"")` calls `read` until its sentinel
- `map_reduce(items, key, value, reduce)` groups in one pass, `bucket` lazily, `partition` failing items first, `Block.partition` passing

## [05]-[FAILURE]

Absence and expected failure are values typed by an error union, defects raise, and one boundary converts each raising call:

```python
def validated[T, E](results: Iterable[Result[T, E]], /) -> Result[tuple[T, ...], tuple[E, *tuple[E, ...]]]:
    held = tuple(results)
    match tuple(*result.swap().to_option().to_list() for result in held):
        case (first, *rest):
            return Error((first, *rest))
        case _:
            return Ok(tuple(*result.to_option().to_list() for result in held))
```

- `bind` and `traverse(f, block)` stop at the first error, `map2` keeps the first error of a pair, and `validated` keeps every error
- Steps failing with different records chain directly: `bind` infers `Error[Missing] | Error[Conflict]`, and returns declare `Missing | Conflict`
- `@effect.result[T, E]()` binds steps of differing types through `yield from` in a generator, `await outcome.abind(step)` an async step
- `T | None` with `match` holds absence that never nests, and `Option` holds absence that nests (`Option[Option[T]]`) or chains
- `catch(f, exception=E)` converts one raising call, and shells sort defects through `except*` or `ExceptionGroup.split`

## [06]-[EFFECTS]

Cores return effects as data, and one shell interprets them under structured concurrency:

```python
def planned[K, V: Hashable](wanted: Mapping[K, V], live: Mapping[K, V], /) -> frozendict[K, V | None]:
    return frozendict(wanted.items() - live.items()) | dict.fromkeys(live.keys() - wanted.keys())


async def applied(path: anyio.Path, data: bytes | None, /) -> Result[anyio.Path, OSError]:
    try:
        match data:
            case None:
                await path.unlink()
            case bytes():
                await path.write_bytes(data)
    except OSError as error:
        return Error(error)
    return Ok(path)
```

`Write(path, data) | Remove(path)` counts as `(path, bytes | None)`, so one mapping is the plan a dry run prints and `gather` commits:
- `await anyio.gather(*map(applied, plan, plan.values()))` returns results in plan order, and `anyio.as_completed` yields each task as it finishes
- Capabilities (store, clock, random source) enter as one `Protocol` record the shell builds, and `partial` binds it into each step
- Tasks return results, so only a raised defect cancels siblings
- `CapacityLimiter` bounds concurrency, `fail_after` scopes a deadline, and `CancelScope(shield=True)` protects a release
- `anyio.to_interpreter.run_sync(f, *args)` runs pure CPU-bound work in a subinterpreter with its own GIL, `to_thread.run_sync` a blocking call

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

`Unit("kg")` and `msgspec.json.decode(raw, type=Unit)` read a symbol, and `partial(Unit.POUND, Unit.GRAM)` converts pounds to grams:
- `__new__` sets each member's `_value_`, as a `_value_` set in `__init__` leaves lookup by value unregistered
- `enum.member(f)` keeps a function as a member value, and `nonmember(x)` keeps a constant out of the members
- `msgspec.inspect.type_info(Order)` lists fields by wire name and `get_args(State.__value__)` a union alias's cases, so tables derive from them
- `t"..."` literals iterate as `str` and `Interpolation` parts, so one renderer escapes each value by its target's rule in place of a helper per query
- `__init_subclass__` and `__set_name__` derive class facts at class creation, in place of a registration call per class or `getattr` by name
- `@catch(exception=OSError)` over each raising `def` replaces copied `try` blocks, and decorator factories keep each signature through `**P`

## [08]-[SMELLS]

Each smell rebuilds into the form its section teaches:

| [INDEX] | [SMELL]                                          | [REBUILD]                                                 |
| :-----: | :----------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Two-case union with one payload case             | `T \| None` field                                         |
|  [02]   | Class per kind with the same fields              | `Enum` of tuple rows set in `__new__`                     |
|  [03]   | Record of `bool` fields                          | `Flag` members                                            |
|  [04]   | Classes differing in one field type              | One generic class                                         |
|  [05]   | Record of same-typed fields named by a known set | `frozendict[Kind, V]`                                     |
|  [06]   | Class wrapping one validated value               | `Annotated[T, Meta(...)]` alias decoded at the boundary   |
|  [07]   | Class holding configuration and one method       | `partial` over a function, or a function a prefix returns |
|  [08]   | Method wrapping `copy.replace`                   | `copy.replace` at the call site                           |
|  [09]   | Wire record mirroring a domain record            | One record with `rename=`                                 |
|  [10]   | Command union applied once and never stored      | Functions the caller passes                               |
|  [11]   | `if`/`elif` over string tokens                   | Enum decoded once, member data or `__call__`              |
|  [12]   | `isinstance` chain                               | `match` class patterns or `singledispatch`                |
|  [13]   | `x = f(item)` then `if x:` in a loop             | Walrus in a comprehension filter or guard                 |
|  [14]   | `groups.setdefault(key, []).append(item)`        | `map_reduce` or `bucket`                                  |
|  [15]   | `for` holding an early `return`                  | `first_true`, `Seq.try_pick`, or `traverse`               |
|  [16]   | `pop` and `update` on a `dict` inside a loop     | `reduce` over a `frozendict` union                        |
|  [17]   | `{item.key: item for item in items}[key]`        | Mapping built once, `first_true` for a single read        |
|  [18]   | `max(xs, default=None) or min(ys)`               | `max(xs, default=min(ys))`                                |
|  [19]   | `list` and `dict` accumulators in a walk         | `fold` with an algebra                                    |
|  [20]   | `native: bool` selecting a code path             | Function each path runs, passed by its caller             |
|  [21]   | Per-call `try` copied across functions           | `@catch(exception=E)` on each raising `def`               |
|  [22]   | One `match` arm spanning a whole algorithm       | One arm per case calling the case's own method            |
