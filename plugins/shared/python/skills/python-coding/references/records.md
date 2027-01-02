# [RECORDS]

## [01]-[FALLIBLE_TRANSITIONS]

Fallible transitions are methods under `caught` from the decorators reference, and the `ValueError` `__post_init__` raises returns as an `INVALID` fault:

```python
@caught(ValueError, reason=Reason.INVALID)
def reflected(self) -> Ramp:
    return copy.replace(self, stops=tuple((1.0 - at, value) for at, value in reversed(self.stops)))
```

`ramp.reflected()` returns `Result[Ramp, Faults]`, an `INVALID` fault where rounding merges distinct stop positions.

## [02]-[KEYED_DIFFS]

Keyed diffs retain presence separately from each stored value:

```python
def edits[K, V](before: Mapping[K, V], after: Mapping[K, V], /) -> frozendict[K, tuple[Option[V], Option[V]]]:
    old, new = ({key: Some(value) for key, value in side.items()} for side in (before, after))
    return frozendict({key: (old.get(key, NOTHING), new.get(key, NOTHING)) for key in old | new if old.get(key) != new.get(key)})
```

`Some(None)` retains a present null value, `NOTHING` marks absence, and equal present values produce no edit. Keys retain first-seen order across both mappings.

## [03]-[DEPENDENCY_GRAPHS]

`Plan` refuses an unknown dependency or a cycle at decode, `TopologicalSorter.prepare` raises the `CycleError` msgspec reports as `ValidationError`:

```python
class Plan(msgspec.Struct, frozen=True):
    needs: frozendict[str, frozenset[str]]

    def __post_init__(self) -> None:
        match sorted(frozenset(*needed for needed in self.needs.values()) - self.needs.keys()):
            case []:
                TopologicalSorter(self.needs).prepare()
            case unknown:
                raise ValueError(unknown)
```

`msgspec.json.decode(b'{"needs": {"a": ["b"], "b": ["a"]}}', type=Plan)` fails with `('nodes are in a cycle', ['a', 'b', 'a'])`, and `{"a": ["c"]}` with `['c']`. `TopologicalSorter(plan.needs).static_order()` lists each node after its needs:
- Rules a package member checks run in `__post_init__` through that member, and a `ValueError` subclass it raises fails the decode
- `TopologicalSorter` reads a node it never saw as a key as one with no needs, the unknown check states the rule it lacks

## [04]-[RECURSIVE_UNIONS]

Recursive unions take a package type per leaf and one record per node, and each operation over them is one function with one recursive `match`. `unmet` returns the failing parts of a condition, and a condition holds where it returns `()`:

```python
type Condition = str | Group


class Mode(StrEnum):
    ALL = auto()
    ANY = auto()
    NONE = auto()


class Group(msgspec.Struct, frozen=True):
    mode: Mode
    members: tuple[Condition, ...]


def unmet(condition: Condition, facts: frozenset[str], /) -> tuple[Condition, ...]:
    match condition:
        case Group(Mode.ALL, members):
            return tuple(*unmet(member, facts) for member in members)
        case Group(Mode.ANY, members) if any(not unmet(member, facts) for member in members):
            return ()
        case Group(Mode.NONE, members) if all(unmet(member, facts) for member in members):
            return ()
        case str() if condition in facts:
            return ()
        case _:
            return (condition,)
```

`msgspec.json.decode(raw, type=Condition)` reads `{"mode": "all", "members": ["gpu", {"mode": "none", "members": ["busy"]}, {"mode": "any", "members": ["a", "b"]}]}`. `unmet` with facts `{"gpu", "busy"}` returns the `none` and `any` groups, a disjunction failing as one part.

## [05]-[TRANSITIONS]

Transitions are methods of the state record. `reduce(History.added, entries, start)` replays a history, and `accumulate(entries, History.added, initial=start)` yields `start` and each later state. `History` holds its merge interval beside its entries, newest first:

```python
class History[T](msgspec.Struct, frozen=True):
    interval: timedelta
    past: tuple[tuple[datetime, T], ...] = ()

    def added(self, entry: tuple[datetime, T], /) -> History[T]:
        return copy.replace(self, past=(entry, *dropwhile(lambda held: timedelta() <= entry[0] - held[0] < self.interval, self.past)))
```

New entries go first and replace the leading entries within `interval` before them. Entries at `0s`, `0.5s`, and `2s` under a `1s` interval leave `2s` and `0.5s`. Generic records decode per parametrization, and `type=History[str]` refuses an `int` entry at `$.past[0][1]`.

## [06]-[ARRAY_FIELDS]

`Trace` checks its array's shape in `__post_init__`, and each new array derives through a whole-array call:

```python
class Trace(msgspec.Struct, frozen=True, eq=False):
    step: float
    volts: npt.NDArray[np.float64]

    def __post_init__(self) -> None:
        match self.step, self.volts.shape:
            case step, (count,) if step > 0.0 and count >= 2:
                return
            case step, shape:
                raise ValueError(f"step {step} over shape {shape}")

    @property
    def slopes(self) -> npt.NDArray[np.float64]:
        return np.diff(self.volts) / self.step
```

Records holding an array take `eq=False` and compare and hash by identity. Default records raise `ValueError` from `==` on the array's truth value and `TypeError` from `hash`:
- Array elements of a frozen record stay writable, and `copy.replace(trace, volts=trace.volts[start:stop])` views the parent's buffer
- Codecs refuse an `ndarray` field (`` Expected `numpy.ndarray`, got `list` - at `$.volts` ``), and a wire record holds `tuple[float, ...]`
- Per-channel values take the shape their consumer takes whole, a `tuple[float, float, float]` for one color and one `(n, 3)` array for many
