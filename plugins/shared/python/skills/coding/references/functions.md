# [FUNCTIONS]

## [01]-[OPERATOR_OVERLOADING]

Members that differ by the function they apply are one method and one `partialmethod` per member. `Term` is an expression over named inputs, each operator binds the function it applies, and nothing evaluates until `at` reads an environment:

```python
class Term(msgspec.Struct, frozen=True):
    at: Callable[[Mapping[str, float]], float]

    def _joined(self, op: Callable[[float, float], float], other: Term | float, /) -> Term:
        return Term(lambda env: op(self.at(env), other.at(env) if isinstance(other, Term) else other))

    __add__ = __radd__ = partialmethod(_joined, operator.add)
    __mul__ = __rmul__ = partialmethod(_joined, operator.mul)
    __sub__ = partialmethod(_joined, operator.sub)
    __rsub__ = partialmethod(_joined, flip(operator.sub))
    __truediv__ = partialmethod(_joined, operator.truediv)
```

`x = Term(lambda env: env["x"])` reads one input, and `(1.0 - 0.5 * x * x).at({"x": 2.0})` returns `-1.0`:
- Commutative operators bind the forward and reflected names to one `partialmethod`, a noncommutative reflected operator binds `flip(op)`
- `partialmethod` passes the instance before its bound arguments, and a `partial` class attribute passes it after them

## [02]-[DISPATCH]

Decisions over values read a member that states the decision or a table built once. `graded` grades the worst error through sorted breaks:

```python
class Grade(IntEnum):
    PASS = 0
    WARN = 1
    FAIL = 2


def graded(errors: Iterable[float], /, *, breaks: tuple[float, float]) -> Grade:
    return Grade(bisect(breaks, max(errors, default=-math.inf)))
```

`Grade` values count the breaks below each grade, `breaks` types one caller break per member past the first (a stated tolerance, a quantile of a measured baseline), and empty input grades `PASS`. Tables keyed by a tuple of members hold every combination, `TABLE[kind, tier]` reads one, and a missing pair raises `KeyError` as a defect.

Table values are callables when selection must precede computation. A tuple of call results evaluates every member before the lookup.

## [03]-[ITERATION]

Select the member by the operation:

| [INDEX] | [OPERATION]               | [MEMBER]                                                      |
| :-----: | :------------------------ | :------------------------------------------------------------ |
|  [01]   | Neighbor pairs with ends  | `pairwise((None, *items, None))`                              |
|  [02]   | Groups in one pass        | `more_itertools.map_reduce(items, key, value, reduce)`        |
|  [03]   | Failing and passing items | `more_itertools.partition(predicate, items)`                  |
|  [04]   | Sorted merge              | `heapq.merge(*runs, key=f)` over sorted inputs                |
|  [05]   | Chunked reads             | `iter(partial(stream.read, size), b"")`                       |
|  [06]   | Fixed point               | `next(a for a, b in pairwise(iterate(step, seed)) if a == b)` |

`filled` repeats each reading across the ticks before the next one, each adjacent pair bounding one `range`:

```python
def filled[V](readings: Sequence[tuple[int, V]], /, *, step: int) -> tuple[tuple[int, V], ...]:
    return (*((tick, value) for (start, value), (end, _) in pairwise(readings) for tick in range(start, end, step)), *readings[-1:])
```

`filled(((0, 1.0), (3, 2.0)), step=1)` returns `((0, 1.0), (1, 1.0), (2, 1.0), (3, 2.0))`. `readings[-1:]` closes with the last reading, or nothing for empty input.

- Use `next`, `any`, or `all` over a generator when a decisive item ends the read
- Use `chain.from_iterable` or successive comprehension clauses on hosts whose parser lacks comprehension unpacking
- Use `yield from` when a generator delegates `send`, `throw`, and `close`. Starred generator expressions forward values alone (PEP 798)
- Mapping comprehensions keep the last value of a repeated key. Preserve key positions and choose collision behavior before merging changes

## [04]-[TOPOLOGICAL_ORDER]

Walks over an acyclic graph with shared successors run through `graphlib.TopologicalSorter`, with no recursion depth and no node visited twice. `generations` yields each batch of nodes with every predecessor done, one batch per longest-path layer, from a sorter it owns, and `iter` calls the step marking each batch done until the empty tuple `get_ready` returns once every node is done:

```python
def generations[K: Hashable](graph: Mapping[K, Iterable[K]], /) -> Iterator[tuple[K, ...]]:
    sorter = TopologicalSorter(graph)
    sorter.prepare()
    return iter(lambda: sorter.done(*(ready := sorter.get_ready())) or ready, ())
```

`graph` maps each node to its predecessors, `{"c": ("a", "b"), "b": ("a",), "d": ()}` yields `a` and `d`, then `b`, then `c`. Nodes of one batch can run in parallel. A scheduler calling `done` per finished node in place of per batch starts each node once its own predecessors finish.

## [05]-[PIPELINES]

`compose(f, g)` names a pipeline of unary steps once and applies it where each value enters, and `pipe(value, f, g)` runs steps on one value. `slug` normalizes text left to right, and `tide` applies it before a raising enum lookup that `catch` converts:

```python
slug: Callable[[str], str] = compose(str.strip, str.casefold, partial(re.compile(r"[\s-]+").sub, "_"))


def tide(text: str, /) -> Result[Tide, Faults]:
    return catch(Tide, exception=ValueError)(slug(text)).map_error(partial(Fault.of, Reason.INVALID, text))
```

`Tide` is a `StrEnum` with an `auto()` member `HIGH_WATER`, and `tide(" High-Water ")` returns it:
- Steps fixing a later argument bind a method of the fixed object, `partial(pattern.sub, "_")` leaves the text parameter open
- `compose` types at most nine steps and `pipe` sixteen, and a longer chain splits into named compositions
- `compose` returns a closure no worker pickles, and a step crossing `to_process` or `to_interpreter` is a top-level `def` or a `partial` over one

## [06]-[STRATEGIES]

Behavior varying by format or backend is one generic function taking each varying function as a parameter, typed by the value those functions exchange. `report` splits text into numbered units of its own type and applies rules over that type:

```python
def report[U](units: Callable[[str], Iterable[tuple[int, U]]], rules: Mapping[str, Callable[[U], bool]], text: str, /) -> tuple[str, ...]:
    return tuple(f"{line}: {message}" for line, unit in units(text) for message, rule in rules.items() if rule(unit))
```

`partial(report, <units>, <rules>)` is one format's reporter. `report(lambda text: ((token.start[0], token) for token in tokenize.generate_tokens(io.StringIO(text).readline)), {"shouted comment": lambda token: token.type == tokenize.COMMENT and token.string.isupper()}, "x = 1  # LOUD\n")` returns `("1: shouted comment",)`:
- `U` is the unit type `units` yields (`TokenInfo` for `tokenize`), and each rule takes it
- Reporters over different unit types share `Callable[[str], tuple[str, ...]]`, and a table keyed by suffix holds one `partial` per format
