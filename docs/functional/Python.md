# [PYTHON]

Functional Python under `ty` and strict `mypy`. Examples run on Python 3.15. Use [language](../python/Python.md) for the forms Blender's interpreter takes in their place, and [architecture](../architecture/Python.md) for modules and exports.

## [01]-[SHAPES]

Use a record for fields that change together or support operations of their own. Use metadata where a decoder or another consumer reads it.

```python
class Order(msgspec.Struct, frozen=True, kw_only=True):
    lines: frozendict[str, int]
    placed: datetime | None = None
```

- Turn a `Literal` union listing a table's keys into one enum whose members hold the rows, so keys and rows share one declaration
- Use a tagged union when cases carry different payloads or behavior, and `T | None` for one optional payload
- `Meta` bounds hold at decode and `msgspec.convert`, and constructors skip them. Put an invariant every construction must meet in `__post_init__`
- Name the fields a class pattern reads (`case Order(placed=None)`). Positional patterns depend on the order of `__match_args__`
- `frozendict` hashes when its values hash, so a record holding one keys a `dict` or a `@cache`. `held | {key: value}` returns a new one
- `NewType("ItemId", int)` separates identities for the checker. msgspec decodes it as its base, and `Annotated[ItemId, Meta(ge=1)]` bounds it
- `copy.replace(order, placed=at)` has each keyword checked. Methods returning `Self` use `msgspec.structs.replace`, whose keywords go unchecked
- Decode a generic record as parametrized (`Box[Order]`). An omitted parameter decodes unchecked, even with a default
- `msgspec.UNSET` tells an omitted key from `null`. `KEEP = sentinel("KEEP")` tells "unchanged" from `None`, tested by `is KEEP`
- Derive a record holding arrays from `rasm.records.structs.ArrayRecord`, as `==` over arrays returns an array. It also makes each one read-only
- Look in `rasm.records` before declaring a bounded number (`fields`), a base for union cases (`structs.Case`) or a file write (`files`)

## [02]-[FUNCTIONS]

Put dependencies before the subject when callers bind them with `partial`. Use keyword-only parameters for options callers vary by name. A factory can build a costly value once and return the operation bound to it.

```python
def decoder[T](form: TypeForm[T], /) -> Callable[[bytes], Result[T, msgspec.DecodeError]]:
    return catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)
```

- `decoder(Order)` builds one `Decoder`. Keep the function it returns and call it for each input
- `TypeForm[T]` relates a schema to its decoded type, unions and `Annotated` included. `type[T]` accepts classes alone
- Constrain a parameter to tie an input and output of one listed type (`[N: (int, Decimal, Fraction)]`)
- Bound a parameter by a `Protocol` of the members the body reads, in place of a wrapper class per unrelated type
- `TypeIs[T]` predicates narrow both branches and `filter`, so `tuple(filter(is_order, values))` is a `tuple[Order, ...]` with no `cast`
- Use `**P` to preserve a callable's signature, `Concatenate` to add positional parameters and `*Ts` to relate positional arguments to a tuple
- Write overloads where each argument wraps its payload (`Outcome[A]`, `Outcome[B]`) and a callback takes the payloads, as `*Ts` cannot unwrap them
- Declare keywords shared by signatures as one `closed=True` `TypedDict` and take them as `**options: Unpack[Options]`
- Pass accessors as unbound methods (`str.casefold`), `fst`, `snd` or lambdas. `attrgetter`, `itemgetter` and `methodcaller` return `Any`
- Write a function called by name as a `def`, as mypy leaves a bound lambda untyped
- Bind a prefix of a generic function returning a `Result` through a closure, as ty types its `partial` as `Error` alone

## [03]-[BRANCHING]

Use `match` to name and unpack cases. A conditional expression selects between values. An early return can finish a case before the main path begins.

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

- Close one position of a tuple subject with `_` in an early arm and enumerate the rest in later arms, as mypy narrows one position at a time
- Let guards hold pure tests no pattern states. A walrus in a guard binds the value its arm reads (`if (left := stock - count) >= 0`)
- Share an arm between alternatives binding the same names (`case Circle(size) | Square(size):`)
- Match a mapping by a mapping pattern (`{"kind": str(kind)}`). `case dict():` misses a `frozendict`, which is no subclass of `dict`
- Give each case a projection returning zero or more parts, and flatten the results of one traversal
- Match every case of a closed set, so an added case reaches the checker. Use a method or `functools.singledispatch` where callers add cases
- Decode a token once through `msgspec.convert` into the member holding its behavior
- Chain tests of one value as `Some(x).filter(test).map(f)` or `Ok(x).filter_with(test, fault)`, and use a conditional for tests of other values
- Clamp with `min(max(x, low), high)`. Give an absent bound a value that compares (`-math.inf`, `zip_longest(a, b, fillvalue=0.0)`)
- Test an optional number or text with `is None`. Truth tests read types with no falsy value
- `dict.get`, `next`, `max` and `or_else` build their default on every call. `default_with` and `or_else_with` call a function when it is needed
- Read a tier from sorted floors with `TIERS[bisect(TIERS, total) - 1]` over `TIERS = tuple(Tier)` of an `IntEnum`, in place of a threshold chain

## [04]-[ITERATION]

Take the combinator that names the traversal. One generic recursive class serves every fold over its structure:

```python
class Tree[T](msgspec.Struct, frozen=True):
    value: T
    children: tuple[Tree[T], ...] = ()

    def fold[R](self, algebra: Callable[[T, tuple[R, ...]], R], /) -> R:
        return algebra(self.value, tuple(child.fold(algebra) for child in self.children))
```

`tree.fold(lambda _, depths: 1 + max(depths, default=0))` computes tree depth.

- Recursive folds use the call stack. Use an explicit frontier when input depth is unbounded and a visited set when nodes can repeat
- Build a large collection in one pass and freeze it at the boundary, as repeated mapping unions copy every entry at each step
- `reduce(stepped, commands, order)` folds. `accumulate(commands, stepped, initial=order)` yields each state for `pairwise` or `next` to read
- Bind what inner clauses share with `for a, b in (f(x),)`, and merge ordered searches into one `min` with a tuple key (`(at > now, abs(at - now))`)
- Hold a source read more than once in a `tuple` or `Block`. `Seq` over a generator iterates once
- `dict.fromkeys(map(shaped, languages))` keeps distinct results in first-seen order
- `dict(reversed(rows))` keeps the first row of each key, and `dict(sorted(rows, reverse=True))` each key's least row
- Fill arrays from one flat comprehension and `reshape`. Compare row pairs by broadcasting (`starts[:, None] - ends`)
- Order dependencies with `graphlib.TopologicalSorter(graph).static_order()`
- Run effects over an iterable with `expression.collections.seq.iter(act)(items)`

| [INDEX] | [SHAPE]   | [STANDARD]                                 | [EXPRESSION]                                            |
| :-----: | :-------- | :----------------------------------------- | :------------------------------------------------------ |
|  [01]   | Choose    | `tuple(*f(x).to_list() for x in xs)`       | `Block.choose(f)`, `Seq.choose(f)`, `Block.collect(f)`  |
|  [02]   | First hit | `next(hits, None)`                         | `Seq.try_pick(f)`, `Block.try_head()`                   |
|  [03]   | Split     | One comprehension per side                 | `Block.partition(test)`, passes first                   |
|  [04]   | Group     | `groupby` over rows sorted by the same key | `Map.change(key, f)` over held `Option`, `Map.try_find` |
|  [05]   | Thread    | `accumulate(xs, f, initial=state)`         | `Seq.scan(f, state)`                                    |
|  [06]   | Unfold    | `iter(read, b"")`                          | `Block.unfold(step, seed)` until `Nothing`              |

## [05]-[FAILURE]

Return a `Result` for a failure a caller can handle. Convert a dependency's expected exception where it is called, and name the subject and reason there.

```python
from rasm.records.faults import Fault, Outcome, Reason

decoded = decoder(Order)


def loaded(path: Path, /) -> Outcome[Order]:
    return (
        catch(Path.read_bytes, exception=OSError)(path)
        .map_error(partial(Fault.of, Reason.UNREADABLE, path))
        .bind(lambda raw: decoded(raw).map_error(partial(Fault.of, Reason.INVALID, path)))
    )


```

`Outcome[T]` is `Result[T, Faults]`, and `Faults` holds one fault or more. `rasm.records.faults` owns how results combine:
- `accumulated(map(loaded, paths))` reads every result and keeps every fault. `completed` stops at the first and leaves later effects unstarted
- `combined(size, name).map(Entry)` keeps the faults of independent results and hands each value over as its own argument, `bind` to a fallible step
- `bind` continues with a step that depends on the value before it and stops at the first fault
- `present(subject, member, value)` returns what an option or an optional value holds, or the fault naming the member its subject lacks

Members of `Result` and `Option` cover the rest:
- `traverse(f, block)` calls `f` from last to first and returns the first error in input order, so keep `f` free of effects
- `Result.map2(other, f)` takes its partner first and `Option.map2(f, other)` its function first
- Steps failing with different records chain through `bind`, and the function's return type declares both (`Result[T, Missing | Conflict]`)
- Declare an optional parameter or field as `T | None`, so callers pass the value itself
- Return an `Option` where callers chain it, or where it tells a missing row from an empty one (`Option[Option[T]]`)
- Convert through the member named for its target (`to_option()`, `option.of_optional`, `to_result_with(f)`). `merge()` unwraps `Result[T, T]`
- `catch(f, exception=E)` wraps a return in `Ok` and passes a returned `Result` through. It takes one class
- Convert more than one class in one `try` whose `except (A, B) as error:` returns the fault, as nested `catch` types the inner `Result` as a success
- `catch(tuple, exception=E)(rows)` converts a raise from any row a generator yields. The generator's first iterable evaluates outside it
- `except*` and `ExceptionGroup.split` sort a task group's defects. Tasks return expected failures, as a raised one cancels its siblings

## [06]-[EFFECTS]

Keep calculations independent of native resources. The operation that owns resources acquires them, applies effects in order and releases them. Independent reads can share a caller's worker limit.

```python
async def orders(paths: Collection[Path], limiter: CapacityLimiter, /) -> Outcome[tuple[Order, ...]]:
    async with create_task_group() as group:
        tasks = tuple(group.create_task(to_thread.run_sync(loaded, path, limiter=limiter)) for path in paths)
    return accumulated(task.return_value for task in tasks)
```

- Leaving the group waits for every task, and `return_value` then reads them in input order. Members on 3.15 alone can call `amap`
- Bound the tasks with a worker stream when the input is unbounded
- Pass a capability (store, clock, random source) as one `Protocol` value the program builds, and bind it into each step with `partial`
- Register each release as its resource is acquired, on an `ExitStack`. `pop_all()` hands the finished scope to its owner
- Run writes that commit together in one transaction
- `CapacityLimiter` bounds concurrent work, `fail_after` sets a timeout and `move_on_after(limit, shield=True)` shields cleanup from cancellation
- Keep `return`, `break` and `continue` out of `finally`, where they discard the raised exception
- `to_thread.run_sync` runs blocking calls, `to_interpreter.run_sync` pure Python work and `to_process.run_sync` work on msgspec or NumPy
- Keep the module of a function sent to an interpreter or process free of effects at its top level, as the worker imports it again
- `await outcome.amap(fetch)` and `await outcome.abind(step)` run an async step inside a `Result`

## [07]-[BLENDER]

Blender's objects are native state with their own lifetimes, names and failures. Take the ID, context or `BlendData` an operation acts on as an argument. Read what it needs into values, compute on the values, on other threads where that helps, and write every result in one pass at the end, so a failed computation has changed nothing.

Operators that raise or return `CANCELLED` keep their writes, as Blender undoes none. Undo every edit of a step that fails:

```python
def textured(target: IdReference[bpy.types.Material], planes: Mapping[str, NDArray[float32]], /) -> Outcome[tuple[bpy.types.Image, ...]]:
    with ExitStack() as rollback:
        images = completed(remove_on_exit(rollback, bpy.data.images.remove, blank(name, plane)).bind(partial(filled, plane)) for name, plane in planes.items())
        return commit(combined(target.resolve(), images).bind(partial(shown, rollback)), rollback)
```

`blank` makes an image, `filled` writes its pixels, and `shown` links the images and registers what they replaced on `rollback`. `remove_on_exit` and `commit` come from `rasm.records.transactions`. The first registers each image's removal, and the second drops every undo step once all of it succeeded. `build_id` of `rasm.datablocks.ids.blocks` does both for one block.

- Register the inverse of each write on the rollback before the next write, so any later failure restores what the artist had
- Restore borrowed state (render engine, active UV map, `temp_override`) through a second scope, which closes after success too
- Take the caller's `ExitStack` as `scope` in an operation others compose, so a later failure undoes it as well
- Hold an ID across events by `session_uid` and resolve it again on use, as undo, file loads and removal free the object behind a reference
- Let `draw`, `poll` and enum `items` read held values alone, as they run on every redraw. They write, load and compute nothing
- Request a value `draw` lacks once, under a key of all it depends on (content, size, theme), and tag the region for redraw when it arrives
- Lists draw only the rows in view, so requests from `draw_item` load pictures as they scroll in. Drop a request once its row leaves
- Cut long main-thread work into short steps that each return the rest, run by one timer the extension's registration owns
- Push an undo step after a write outside an operator (`bpy.ops.ed.undo_push(message=...)`), as it joins the artist's next step without one
- Name RNA members through their class (`bpy.types.Light.bl_rna.properties["type"]`), and read labels, limits and enum items from that definition
- Type an identifier Blender defines by its `rna_enums` literal, and a closed choice of your own by an enum
- Turn a `None` return into an absent fault with `present(scene, "camera", scene.camera)`, and catch the class a call raises (`RuntimeError` from an operator)
- Prefer data-block members to `bpy.ops`, which reads the context and acts on the whole selection
- Call an RNA function on its object (`lambda image: image.reload()`). Of these the class holds the static ones alone, though the stubs declare `bpy.types.Image.reload` too
- Edit under one scope and report once. Operators, scripts and commands call the same function and differ in how they show its result
- Read `bpy.context` and `bpy.data` inside functions, as both are restricted while Blender imports and registers an extension
- Read and write arrays of elements with `foreach_get` and `foreach_set`
- Unpack a `mathutils` vector or matrix row (`(*row,)`) or read it in a comprehension. Its type has no `__iter__`, so `tuple(row)` and `map` fail the type check

## [08]-[DENSITY]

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
- Set `_value_` in `__new__` to look members up by symbol. Set in `__init__`, the whole row is the key
- Derive tables from `msgspec.inspect.type_info(Config)` (wire names, defaults, constraints) and `get_args(State.__value__)` (a union's cases)
- Read names and capabilities from the host's own declarations. State wire names explicitly where stored data must survive a rename
- Change a record and render it (`copy.replace(name, suffixes=()).text`) in place of editing its rendered text
- Iterate a `t"..."` literal to escape each value by its target's rule in one renderer
- Derive class facts in `__init_subclass__` and `__set_name__`, in place of a registration call per class or a member's name as a string

## [09]-[SMELLS]

Each smell rebuilds into the form its section teaches:

| [INDEX] | [SMELL]                                            | [REBUILD]                                                                      |
| :-----: | :------------------------------------------------- | :----------------------------------------------------------------------------- |
|  [01]   | Alias that only shortens a spelling                | Inline type. Declare a named union where consumers share the cases             |
|  [02]   | Record one signature or decode reads               | Inline annotation, local, or `decode(raw, type=...)`                           |
|  [03]   | Record carrying one call's arguments               | Keyword-only parameters of that call                                           |
|  [04]   | Patch or wire record repeating another's fields    | Owner with `rename=`, patched by `convert(to_builtins(order) \| patch, Order)` |
|  [05]   | Property rebuilding a collection on each read      | Field holding that collection                                                  |
|  [06]   | Class per kind with the same fields                | `Enum` of tuple rows set in `__new__`                                          |
|  [07]   | Record of `bool` fields                            | `Flag` members                                                                 |
|  [08]   | Classes differing in one field type                | One generic class                                                              |
|  [09]   | Record of same-typed fields named by a known set   | `frozendict[Kind, V]`                                                          |
|  [10]   | Class whose sole purpose is a decoder constraint   | `Annotated[T, Meta(...)]` where the decoder enforces it                        |
|  [11]   | Class whose sole purpose is binding arguments      | `partial` or a callable returned by a factory                                  |
|  [12]   | `bool`, enum or one-use union selecting a path     | Function or package value it selects, passed by its caller                     |
|  [13]   | `isinstance` chain, or a pass per type             | `match` class patterns in one pass, or `singledispatch`                        |
|  [14]   | String tested for its kind (`":" in key`)          | Union with a type per kind (`str \| int \| None`)                              |
|  [15]   | `id(node)` keys and `enumerate` index sets         | Objects as keys, `held[1:]` or `zip(*columns)`                                 |
|  [16]   | `x = f(item)` then `if x:` in a loop               | Walrus in a comprehension filter or a guard                                    |
|  [17]   | Loop collecting the first entry per key            | `dict(reversed(rows))` when iteration order is irrelevant                      |
|  [18]   | Rebuilding an immutable mapping for each bulk edit | New mapping built once, then frozen                                            |
|  [19]   | Searching a source by collecting all matches       | `next(hits, None)` or `Seq.try_pick`                                           |
|  [20]   | Repeated traversal logic for one structure         | Shared traversal, or `fold` with a typed algebra                               |
|  [21]   | Branches rebuilding `Ok` and `Error` by hand       | `map`, `bind` or `map_error` according to the transition                       |
|  [22]   | `try` copied across functions                      | `catch(f, exception=E)`, or `@catch` on each raising `def`                     |
|  [23]   | Results combined by hand                           | `accumulated`, `completed` or `combined`                                       |
|  [24]   | Eager `or_else(build())` or `dict.get(k, build())` | `default_with`, `or_else_with`, `filter_with` or a conditional expression      |
|  [25]   | Handle or listener registered outside a scope      | `ExitStack.callback`, or a context manager restoring entry state               |
|  [26]   | One `match` arm spanning a whole algorithm         | Flat chain of owner calls, each unowned step a member of its read type         |
|  [27]   | Blender data made before the values it holds       | Values computed first, then one scope of writes                                |
