# [RESULTS]

## [01]-[ACCUMULATION]

`accumulated` combines any count of independent results and `paired` a fixed arity:

```python
def accumulated[T](results: Iterable[Result[T, Faults]], /) -> Result[tuple[T, ...], Faults]:
    held = tuple(results)
    faults = chain.from_iterable(result.error for result in held if isinstance(result, Error))
    first = next(faults, None)
    return Ok(tuple(result.ok for result in held if isinstance(result, Ok))) if first is None else Error(Faults(first, tuple(faults)))


@overload
def paired[A, B](a: Result[A, Faults], b: Result[B, Faults], /) -> Result[tuple[A, B], Faults]: ...
@overload
def paired[A, B, C](a: Result[A, Faults], b: Result[B, Faults], c: Result[C, Faults], /) -> Result[tuple[A, B, C], Faults]: ...
def paired(*results: Result[object, Faults]) -> Result[tuple[object, ...], Faults]:
    return accumulated(results)
```

`accumulated` consumes each input once and keeps faults in input order. It collects the tail only after finding a first fault. An empty batch returns `Ok(())`.

Overloads preserve the type of each position when combining heterogeneous outcomes. `TypeVarTuple` preserves an existing positional pack and has no operation to wrap each member in `Result` (PEP 646).

`priced` reads each line against a catalog and reports every unknown SKU at once. `Line` is a decoded record of `sku` and a `Meta`-bounded `count`:

```python
def priced(prices: Mapping[str, Decimal], lines: Iterable[Line], /) -> Result[Decimal, Faults]:
    return accumulated(
        option.of_optional(prices.get(line.sku)).map(lambda price: price * line.count).to_result_with(partial(Fault.of, Reason.ABSENT, "catalog", member=line.sku)) for line in lines
    ).map(lambda costs: sum(costs, start=Decimal()))
```

Each unknown SKU adds one `catalog holds no <sku>` fault, and a fully priced batch returns its exact `Decimal` total:
- Checks reading one item and context run per item inside `accumulated`, a check across items reads the batch once and combines through `paired`
- Rules sharing `T -> Result[T, Faults]` run as `accumulated(rule(value) for rule in rules).map(lambda _: value)`

## [02]-[RECOVERY]

`recovered` answers a lone fault from one exception class with a fallback, and `ended` runs a marking step after a failure and appends its fault:

```python
def recovered[T](kind: type[Exception], fallback: T, faults: Faults, /) -> Result[T, Faults]:
    match faults:
        case Faults(Fault(cause=cause), ()) if isinstance(cause, kind):
            return Ok(fallback)
        case _:
            return Error(faults)


def ended(mark: Callable[[], Result[None, Faults]], faults: Faults, /) -> Faults:
    return copy.replace(faults, rest=(*faults.rest, *mark().swap().default_value(())))
```

`content(path).or_else_with(lambda faults: recovered(FileNotFoundError, b"", faults))` reads a missing file as empty. A directory, a denied read, or a missing file beside a second fault keeps its faults. `work.map_error(partial(ended, mark))` skips the marking step on success and returns the work faults followed by the marking fault.

## [03]-[OPTIONS]

Options combine where every part must be present, and `collected` returns every part's value or `NOTHING` where one is absent:

```python
def collected[T](options: Iterable[Option[T]], /) -> Option[tuple[T, ...]]:
    held = tuple(options)
    return NOTHING if NOTHING in held else Some(tuple(*part.to_list() for part in held))
```

`collected` returns `Some(())` for no parts, and `found.map(Ok).default_with(partial(fetched, key))` runs a costly fallible load only on a miss.

## [04]-[STATUS_MAPPING]

`STATUS` maps each reason a client causes to its HTTP status, and `responded` answers an outcome with a status and a JSON body:

```python
STATUS = frozendict[StrEnum, HTTPStatus]({Reason.ABSENT: HTTPStatus.NOT_FOUND, Reason.INVALID: HTTPStatus.BAD_REQUEST, Reason.OUTSIDE: HTTPStatus.BAD_REQUEST})


def responded(outcome: Result[object, Faults], /) -> tuple[HTTPStatus, bytes]:
    match outcome:
        case Ok(value):
            return HTTPStatus.OK, msgspec.json.encode(value)
        case Error(faults):
            return max(STATUS.get(fault.reason, HTTPStatus.INTERNAL_SERVER_ERROR) for fault in faults), msgspec.json.encode([fault.message for fault in faults])
```

Reasons with no row answer `500`, and the highest status answers for every fault, `500` for an absent and an unreadable one together. `max` takes no default, as `Faults` holds at least one.
