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

- Read-once types stay inline, argument records become keyword parameters, and mirrors (DTO, Raw, Input, Patch, Options) merge into their owner
- `Literal` unions listing a table's keys become one enum whose members hold the rows, so keys and rows share one declaration
- Thin types differing in a type, data, booleans, or same-typed named fields become one generic, enum of rows, `Flag`, or `frozendict[Kind, V]`
- Fields a status gates become one tagged case per status, and `Draft | Placed(at)` holding `1 + |datetime|` values becomes `datetime | None`
- Constructors skip `Meta` and decoders enforce it, so `msgspec.convert(mapping, Order)` is the smart constructor and `Order(...)` trusts its caller
- `__match_args__` lists a msgspec record's positional fields, so `case Order(lines, None)` matches by position, and `kw_only=True` empties it
- `NewType("ItemId", int)` brands an identity at no runtime cost, msgspec decodes it as its base, and `Annotated[ItemId, Meta(ge=1)]` bounds it
- `copy.replace(order, placed=at)` checks each keyword under ty and mypy, and `convert(to_builtins(order) | patch, Order)` validates a patch
- `msgspec.UNSET` tells an omitted key from `null`, and `sentinel("KEEP")` tells "unchanged" from `None`, matched by `case sentinel():`

## [02]-[FUNCTIONS]

Parameters run dependency, policy, then subject behind `/`, so `partial` binds a prefix, and a prefix building a costly value returns a closure:

```python
def decoder[T](form: TypeForm[T], /) -> Callable[[bytes], Result[T, msgspec.DecodeError]]:
    return catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)
```

- `decoder(Order)` builds one `Decoder` per form, where `partial(decoded, Order)` over a two-parameter `decoded` builds one per call
- `catch` wraps a plain return in `Ok`, passes a returned `Result` through, and widens its error type to the union of both
- `TypeForm[T]` accepts aliases and unions, and constrained `[N: (int, Decimal, Fraction)]` returns the argument's type, each replacing overloads
- `TypeIs[T]` predicates narrow both branches and `filter`, so `tuple(filter(is_order, values))` types `tuple[Order, ...]` with no `cast`
- Decorators keep signatures through `**P`, tie argument tuples through `*Ts` (`Callable[[*Ts], R]`), and prepend parameters through `Concatenate`
- Keyword sets shared across signatures are one `closed=True` `TypedDict` each spreads as `**options: Unpack[Options]`
- `@curry_flip(1)` defines data-last steps (`mapped(f)(source)`), `pipeable(f, *rest)` builds one at a call site, and `Placeholder` fails ty and mypy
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
- Tokens decode once into a member holding its behavior through `msgspec.convert`, which calls `_missing_`, as mypy checks `Unit(x)` against `__new__`
- Conditional expressions and lone `if` statements become `Some(x).filter(test).map(f).default_value(x)`, a member's data, or `min` and `max`
- `x or default` treats `0` and `""` as absent, and `dict.get`, `next`, `max`, and `getattr` take the default as an argument
- `__and__`, `__or__`, and `__invert__` on a predicate record make `bulk & ~placed` one value `filter` and `partition` take
- `__missing__` on a `dict` subclass computes an absent key's value in place of a `key in table` test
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
- Annotations evaluate at first read, so `Tree[T]` names itself unquoted and msgspec resolves the recursion at its first decode
- Recursion follows data depth alone, as CPython eliminates no tail call, and `@tailrec` fails mypy where ty types its result `T | TailCall`
- `reduce(stepped, commands, order)` folds a `(State, Event) -> State` step, and `accumulate(commands, stepped, initial=order)` scans every state
- `Block.unfold(step, seed)` grows a collection from an `S -> Option[tuple[T, S]]` step
- Comprehensions unpack parts and walrus filters bind what they test: `frozenset(*hit.groups() for line in lines if (hit := rx.fullmatch(line)))`
- Fixed points read `next(a for a, b in pairwise(iterate(step, seed)) if a == b)`, and `iter(read, b"")` calls `read` until its sentinel
- `map_reduce(items, key, value, reduce)` groups in one pass, `bucket` lazily, `partition` failing items first, `Block.partition` passing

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

- `bind` and `traverse(f, block)` stop at the first error, `map2` keeps the first error of a pair, and `validated` keeps every error
- Steps failing with different records chain directly: `bind` infers `Error[Missing] | Error[Conflict]`, and returns declare `Missing | Conflict`
- `type Outcome[T, E = Faults] = Result[T, E]` serves every error through a type parameter default, as `Outcome[int]` or `Outcome[int, OSError]`
- `@effect.result[T, E]()` binds steps of differing types through `yield from` in a generator, `await outcome.abind(step)` an async step
- `T | None` with `match` holds absence that never nests, and `Option` holds absence that nests (`Option[Option[T]]`) or chains
- Decoders in msgspec stop at the first refused field, and `pydantic.TypeAdapter(T).validate_json` over a model or `TypedDict` reports every one
- Shells sort defects through `except*` or `ExceptionGroup.split`, as tasks return expected failures and a raised defect alone cancels siblings
- `catch(f, exception=E)` and `@catch(exception=E)` convert sync raising calls, and with no `try` expression, coroutines wrap a raising await in `try`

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
- `CapacityLimiter` bounds concurrency, `fail_after` scopes a deadline, and `CancelScope(shield=True)` protects a release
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
- `t"..."` literals iterate as `str` and `Interpolation` parts, so one renderer escapes each value by its target's rule in place of a helper per query
- `__init_subclass__` and `__set_name__` derive class facts at class creation, in place of a registration call per class or `getattr` by name

## [08]-[SMELLS]

Each smell rebuilds into the form its section teaches:

| [INDEX] | [SMELL]                                          | [REBUILD]                                                 |
| :-----: | :----------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Alias or record one signature reads              | Inline annotation or inferred local                       |
|  [02]   | Record carrying one call's arguments             | Keyword-only parameters of that call                      |
|  [03]   | Patch or Input record mirroring an owner         | `msgspec.convert` over the owner's builtins and the patch |
|  [04]   | Wire record mirroring a domain record            | One record with `rename=`                                 |
|  [05]   | `Literal` union listing a table's keys           | `Enum` whose members hold the rows                        |
|  [06]   | Two-case union with one payload case             | `T \| None` field                                         |
|  [07]   | Class per kind with the same fields              | `Enum` of tuple rows set in `__new__`                     |
|  [08]   | Record of `bool` fields                          | `Flag` members                                            |
|  [09]   | Classes differing in one field type              | One generic class                                         |
|  [10]   | Record of same-typed fields named by a known set | `frozendict[Kind, V]`                                     |
|  [11]   | Class wrapping one validated value               | `Annotated[T, Meta(...)]` alias decoded at the boundary   |
|  [12]   | Class holding configuration and one method       | `partial` over a function, or a function a prefix returns |
|  [13]   | Command union applied once and never stored      | Functions the caller passes                               |
|  [14]   | `if`/`elif` over string tokens                   | Enum decoded once, member data or `__call__`              |
|  [15]   | `isinstance` chain                               | `match` class patterns or `singledispatch`                |
|  [16]   | `native: bool` selecting a code path             | Function each path runs, passed by its caller             |
|  [17]   | `x = f(item)` then `if x:` in a loop             | Walrus in a comprehension filter or guard                 |
|  [18]   | `groups.setdefault(key, []).append(item)`        | `map_reduce` or `bucket`                                  |
|  [19]   | `for` holding an early `return`                  | `first_true`, `Seq.try_pick`, or `traverse`               |
|  [20]   | `pop` and `update` on a `dict` inside a loop     | `reduce` over a `frozendict` union                        |
|  [21]   | `list` and `dict` accumulators in a walk         | `fold` with an algebra                                    |
|  [22]   | Per-call `try` copied across functions           | `@catch(exception=E)` on each raising `def`               |
|  [23]   | One `match` arm spanning a whole algorithm       | One arm per case calling the case's own method            |
