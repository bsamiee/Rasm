# [PYTHON]

Functional, expression-oriented Python 3.15 under ty and mypy strict: shapes, signatures, decisions, traversals, failures, effects, and derivation.

## [01]-[SHAPES]

Each concept is one product holding what every state shares beside a sum of its states, and refinements hold once decoded:

```python
ItemId = NewType("ItemId", int)
type Sku = Annotated[str, msgspec.Meta(pattern=r"^[A-Z]{3}-\d{4}$")]


class Case(msgspec.Struct, frozen=True, kw_only=True, tag_field="kind", tag=str.lower): ...


class Draft(Case, frozen=True, kw_only=True): ...


class Placed(Case, frozen=True, kw_only=True):
    at: Annotated[datetime, msgspec.Meta(tz=True)]


class Order(msgspec.Struct, frozen=True, kw_only=True):
    id: Annotated[ItemId, msgspec.Meta(ge=1)]
    lines: Annotated[frozendict[Sku, Annotated[int, msgspec.Meta(ge=1)]], msgspec.Meta(min_length=1)]
    state: Draft | Placed = Draft()

    def placed(self, at: datetime, /) -> Order:
        return copy.replace(self, state=Placed(at=at))
```

- Constructors skip `Meta` and decoders enforce it, so `msgspec.convert(mapping, Order)` is the smart constructor and `Order(...)` trusts its caller
- Counting values picks the shape: products multiply, sums add, and a status beside fields it gates becomes one case per status
- `NewType` brands an identity at no runtime cost, msgspec decodes it as its base, and `Annotated[ItemId, Meta(ge=1)]` bounds the brand
- Methods and properties form a record's companion namespace, and a `type` alias union holds none, so union operations are module functions
- `copy.replace` checks each changed field's name and type, `structs.replace` takes `**Any`, and `table | {key: value}` copies a `frozendict`
- `KEEP = sentinel("KEEP")` is a value and its own type, so an edit field `str | KEEP | None` tells "unchanged" apart from "cleared"

## [02]-[FUNCTIONS]

Positional parameters order dependency, policy, then subject behind `/`, so `partial` binds a prefix, and caller choices stay keyword-only:

```python
def discounted(rate: Decimal, floor: Decimal, total: Decimal, /) -> Decimal:
    return max(total * (1 - rate), floor)


def provided[D, **P, R](dependency: D, f: Callable[Concatenate[D, P], R], /) -> Callable[P, R]:
    return partial(f, dependency)


def decoded[T](form: TypeForm[T], raw: bytes, /) -> Result[T, msgspec.DecodeError]:
    return catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)(raw)
```

- Methods are the data-first form (`Order.placed(order, at)`), and `pipeable(Order.placed, at)` types the data-last `Callable[[Order], Order]`
- `partial(f, Placeholder, at)` fails ty and mypy, and `@curry_flip(1)` defines data-last `mapped(f)(source)` as expression's `pipe` steps do
- `TypeForm[T]` accepts aliases and unions, and constrained `[N: (int, Decimal, Fraction)]` returns the argument's type, each replacing overloads
- `*Ts` ties an argument tuple to its callable (`Callable[[*Ts], R]`), and `Concatenate` lets a decorator add or strip one leading parameter
- Policy groups become one record or `Unpack[Options]` over a `closed=True` `TypedDict`, and returns are a record, result, or `Never`
- `attrgetter`, `itemgetter`, and `methodcaller` type results `Any`, so point-free accessors are unbound methods (`str.casefold`) or lambdas
- No checker types a higher-kinded parameter, so generic code varies the function over a fixed container, never the container

## [03]-[BRANCHING]

Decisions are one `match` over typed facts, and a tuple subject matches state against command in one arm set:

```python
def stepped(order: Order, command: Add | Place, /) -> Order:
    match order.state, command:
        case Placed(), _:
            return order
        case Draft(), Add(sku=sku):
            return copy.replace(order, lines=order.lines | {sku: order.lines.get(sku, 0) + 1})
        case Draft(), Place(at=at):
            return order.placed(at)
```

`Add` holds `sku` and `Place` holds `at`, and a new case fails the implicit `None` return of every unextended `match`:
- `mypy` narrows each tuple position alone, so arms close one position with `_` where a full cross product of arms leaves it unproven
- `TIERS[bisect(TIERS, total, key=lambda tier: tier.value) - 1]` over `TIERS = tuple(Tier)` of ascending floor values replaces a threshold chain
- `Rule[T]` records over `test: Callable[[T], bool]` defining `__call__`, `__and__`, and `__invert__` make `bulk & ~drafted` one predicate value
- Conditional expressions stay where one test picks between values of one type, and `value or default` conflates `0` and `""` with absence

## [04]-[ITERATION]

Loops become the combinator naming their shape, and one recursion over a generic layer serves every fold of a recursive union:

```python
class Node[R](msgspec.Struct, frozen=True):
    children: tuple[R, ...]


type Tree = int | Node[Tree]
type Layer[R] = int | Node[R]


def cata[R](algebra: Callable[[Layer[R]], R], tree: Tree, /) -> R:
    match tree:
        case int():
            return algebra(tree)
        case Node(children):
            return algebra(Node(tuple(cata(algebra, child) for child in children)))
```

- Algebras are one non-recursive `match` over `Layer[R]`, depth reading `case Node(children): return 1 + max(children, default=0)`
- `reduce(stepped, commands, order)` folds a `(State, Event) -> State` step, and `accumulate(commands, stepped, initial=order)` scans every state
- `Block.unfold(step, seed)` grows from an `S -> Option[tuple[T, S]]` step, as `@tailrec` fails mypy and ty types its result `T | TailCall`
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
- `@effect.result[T, E]()` binds steps of differing types through `yield from` a generator comprehension, `await outcome.abind(step)` an async step
- `T | None` with `match` holds absence that never nests, and `Option` holds absence that nests (`Option[Option[T]]`) or chains
- `catch(f, exception=E)` converts one raising call, and shells sort defects through `except*` or `ExceptionGroup.split`

## [06]-[EFFECTS]

Cores return effects as data, and one shell interprets them under structured concurrency:

```python
def planned(wanted: Mapping[Path, bytes], live: Mapping[Path, bytes], /) -> tuple[Change, ...]:
    return (
        *(Write(path=path, data=data) for path, data in wanted.items() if live.get(path) != data),
        *(Remove(path=path) for path in live.keys() - wanted.keys()),
    )


async def applied(change: Change, /) -> Result[Path, OSError]:
    try:
        match change:
            case Write(path=path, data=data):
                await anyio.Path(path).write_bytes(data)
            case Remove(path=path):
                await anyio.Path(path).unlink()
    except OSError as error:
        return Error(error)
    return Ok(change.path)
```

`Change` unions `Write` and `Remove` cases, and `validated(await anyio.amap(applied, planned(wanted, live)))` commits a plan a dry run prints:
- Capabilities (store, clock, random source) enter as one `Protocol` record the shell builds, and `provided` binds it into each step
- `await anyio.gather(read(), count())` types `tuple[bytes, int]`, and tasks return results, so only a raised defect cancels siblings
- `CapacityLimiter` bounds concurrency, `fail_after` scopes a deadline, and `CancelScope(shield=True)` protects a release
- `anyio.to_interpreter.run_sync(f, *args)` runs pure CPU-bound work in a subinterpreter with its own GIL, `to_thread.run_sync` a blocking call

## [07]-[DENSITY]

Repetition collapses into one declaration whose values drive behavior, one derivation from a type, or one generic member:

```python
def leaves(info: msgspec.inspect.Type, prefix: tuple[str, ...] = (), /) -> tuple[tuple[tuple[str, ...], msgspec.inspect.Type], ...]:
    match info:
        case msgspec.inspect.StructType(fields=fields):
            return tuple(*leaves(field.type, (*prefix, field.encode_name)) for field in fields)
        case msgspec.inspect.Metadata(type=inner):
            return leaves(inner, prefix)
        case _:
            return ((prefix, info),)
```

- Enum values hold rows (`GRAM = Fraction(1)`), so `Unit.to(target, amount)` over `self.value / target.value` replaces a function per pair
- `leaves(msgspec.inspect.type_info(Order))` lists field paths by wire name and `get_args(State.__value__)` union cases, so tables derive from them
- `t"..."` literals iterate as `str` and `Interpolation` parts, so one renderer escapes each value by its target's rule in place of a helper per query
- `__init_subclass__` and `__set_name__` derive class facts at class creation, in place of a registration call per class or `getattr` by name
- `@catch(exception=OSError)` over each raising `def` replaces copied `try` blocks, and decorator factories keep each signature through `**P`

## [08]-[SMELLS]

Each smell rebuilds into the form its section teaches:

| [INDEX] | [SMELL]                                        | [REBUILD]                                                                 |
| :-----: | :--------------------------------------------- | :------------------------------------------------------------------------ |
|  [01]   | `groups.setdefault(key, []).append(item)`      | `map_reduce` or `bucket`                                                  |
|  [02]   | `for` holding an early `return`                | `try_pick`, `first_true`, or `traverse`                                   |
|  [03]   | `pop` and `update` on a `dict` inside a loop   | `reduce` over `Map.change` or `frozendict` union                          |
|  [04]   | `{item.key: item for item in items}[key]`      | `Block(items).filter(lambda item: item.key == key).try_head()`            |
|  [05]   | `option.of_optional(next(gen, None))`          | `Seq.of_iterable(source).try_pick(chooser)`                               |
|  [06]   | `max(xs, default=None) or min(ys)`             | `option.of_optional(max(xs, default=None)).default_with(lambda: min(ys))` |
|  [07]   | `list` and `dict` accumulators in a walk       | `cata` with an algebra                                                    |
|  [08]   | `tuple[tuple[str, float \| str], ...]` returns | `tuple[Record, ...]` or one tagged case per row kind                      |
|  [09]   | `native: bool` selecting a code path           | Function each path runs, passed by its caller                             |
|  [10]   | One `match` arm spanning a whole algorithm     | One arm per case calling the case's own method                            |
