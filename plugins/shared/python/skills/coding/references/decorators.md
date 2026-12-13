# [DECORATORS]

## [01]-[WRAPPERS]

Decorator factories add one change around a call no package decorator covers. `caught` over `np.errstate` returns what the scope raises as faults naming the body:

```python
def caught[**P, T](exception: type[Exception], /, *, reason: StrEnum = Reason.FAILED) -> Callable[[Callable[P, T]], Callable[P, Result[T, Faults]]]:
    return lambda body: wraps(body)(lambda *args, **kwargs: catch(body, exception=exception)(*args, **kwargs).map_error(partial(Fault.of, reason, shown(body))))


@caught(FloatingPointError)
@np.errstate(all="raise")
def normalized(values: npt.NDArray[np.float64], /) -> npt.NDArray[np.float64]:
    return values / np.linalg.norm(values)
```

`normalized(np.zeros(3))` fails with `normalized failed. invalid value encountered in divide`, and `normalized` keeps the body's parameter types:
- `P` and `T` in a factory's return type alone bind once per decorated function
- `shown(body)` names the subject by its `__qualname__`, so a method fails as `<Owner>.<method>` and its fault pickles
- Scopes around a call are `@contextmanager` and `@asynccontextmanager` generators applied as `@<scope>()`
- Each call enters a fresh scope at its first step and leaves it when a decorated generator exhausts or a coroutine returns
- `np.errstate` as a decorator scopes a plain `def` alone, as a generator or coroutine returns before its body runs
- `@classmethod` over `@cache` keys each entry by class, and registration decorators sit outermost

## [02]-[REGISTRIES]

Dispatch other modules extend is `functools.singledispatch`, and `register` reads each implementation's class from its first parameter annotation:

```python
@singledispatch
def rendered(value: object, /) -> str:
    return repr(value)


@rendered.register
def _(value: Decimal | Fraction, /) -> str:
    return f"{value:.2f}"


@rendered.register(Mapping)
def _(value: Mapping[str, object], /) -> str:
    return ", ".join(f"{key}={rendered(item)}" for key, item in value.items())
```

`rendered(frozendict(rate=Fraction(1, 3), count=2))` returns `rate=0.33, count=2`:
- Union annotations register each member, a non-class annotation (`Mapping[str, object]`, `type` union) passes its class or `__value__` to `register`
- `dispatch(kind)` follows MRO and ABC registration, and `frozendict` reaches the `Mapping` implementation
- `rendered.dispatch(kind) is not rendered.dispatch(object)` reads a capability from the registrations
- Implementations in another module register when an eager import loads it, and the dispatcher's module imports none of them
