# [PYTHON]

What CPython does at run time, and the forms each interpreter of the workspace accepts. Use [functional](../functional/Python.md) for the shape of an expression and [architecture](../architecture/Python.md) for modules and exports.

## [01]-[INTERPRETERS]

Blender embeds Python 3.13, so its packages, its extensions and the products reading its libraries run there. Every other member runs 3.15. `requires-python` in a member's manifest states its range, and members reaching down to 3.13 take its column throughout:

| [INDEX] | [NEED]                           | [PYTHON_315]                           | [PYTHON_313]                                           |
| :-----: | :------------------------------- | :------------------------------------- | :----------------------------------------------------- |
|  [01]   | Frozen mapping                   | `frozendict(a=1)`                      | `MappingProxyType({"a": 1})`                           |
|  [02]   | Deferred load                    | `lazy import`, `lazy from`             | Eager import                                           |
|  [03]   | Name a checker alone reads       | `lazy from <module> import <Name>`     | `if TYPE_CHECKING:` import, quoted annotation          |
|  [04]   | Name declared later              | Unquoted annotation                    | Quoted annotation                                      |
|  [05]   | Flattened parts                  | `tuple(*parts for parts in rows)`      | `tuple(chain.from_iterable(rows))`                     |
|  [06]   | Merged mappings                  | `{**layer for layer in layers}`        | `{k: v for layer in layers for k, v in layer.items()}` |
|  [07]   | `TypeForm`, closed `TypedDict`   | `typing`                               | `typing_extensions`                                    |
|  [08]   | Marker for an omitted value      | `sentinel("KEEP")`                     | `msgspec.UNSET`                                        |
|  [09]   | Text another program parses      | `t"..."` rendered by its target's rule | Each value escaped as it is formatted (`shlex.join`)   |
|  [10]   | Handler for more than one class  | `except OSError, ValueError:`          | `except (OSError, ValueError):`                        |
|  [11]   | Equal lengths in a mapped call   | `map(f, xs, ys, strict=True)`          | `starmap(f, zip(xs, ys, strict=True))`                 |
|  [12]   | Run-time subscript               | `memoryview[int]`                      | Quoted annotation                                      |
|  [13]   | Context variable set for a block | `with variable.set(value):`            | `variable.reset(token)` in `finally`                   |
|  [14]   | File copied or moved             | `Path.copy`, `Path.move`               | `shutil.copy2`, `shutil.move`                          |
|  [15]   | Text file                        | UTF-8 by default                       | `encoding="utf-8"` stated                              |
|  [16]   | Zstandard                        | `compression.zstd`                     | `zstandard`, which Blender bundles                     |
|  [17]   | Bytes handed over from a buffer  | `buffer.take_bytes(count)`             | `bytes(buffer[:count])`, then `del buffer[:count]`     |
|  [18]   | One coroutine per item           | `await amap(f, items)`, `gather`       | `create_task` per item, `return_value` after the group |
|  [19]   | Annotations of one class         | `annotationlib.get_annotations`        | `inspect.get_annotations(<class>, eval_str=True)`      |

- `__lazy_modules__ = ("<module>",)` above the imports defers those modules on 3.15 and does nothing on 3.13, for packages both interpreters load
- `MappingProxyType` is a view over a mapping nothing else should hold. Over a `dict` it has no hash, and pickle and msgspec refuse it
- Blender's lock holds a package to what the releases Blender bundles allow. AnyIO stays there without `amap`, `gather`, `as_completed` and `Future`
- Look a member up in the release the member's own lock names, `libs/python/blender/uv.lock` for code Blender loads
- `copy.replace`, type parameter defaults, `TypeIs`, `ReadOnly`, `ExceptionGroup` and `itertools.batched` are the same on both
- Blender's stubs declare `bpy.stub_internal`, which no running Blender holds, so `rna_enums` takes the `TYPE_CHECKING` form
- Release notes list the rest: [3.14](https://docs.python.org/3.14/whatsnew/3.14.html), [3.15](https://docs.python.org/3.15/whatsnew/3.15.html)
- Python 3.16 is an alpha no shell supplies. Forms that need it (`??`, `\p{...}` in `re`, callable `aiter`) fail on both interpreters

## [02]-[EVALUATION]

Python evaluates operands, arguments and elements left to right, each once. Chained comparisons (`low <= read() < high`) call `read` once and stop at the first false link.

- Generator expressions evaluate their first iterable when written and everything after it on demand
- Closures read a variable when they run. Lambdas made in a loop all see its last value, and `partial(f, i)` keeps each
- Comprehensions in a class body see the class's names in their first iterable alone
- Walrus targets inside a comprehension bind in the function around it
- `f(**defaults, **override)` raises on a repeated keyword. `{**defaults, **override}` keeps the later value at the first position
- `held[0] += [1]` on a tuple changes the list and then raises, as the operator mutates before the assignment
- `except E as error` deletes `error` when the handler ends. Bind the value to another name to keep it

### [02.1]-[PATTERNS]

Patterns test in order and bind as they go. Read no name from a pattern that failed, as part of it can be bound.

- Unqualified names capture. Dotted names compare with `==`, and `None`, `True` and `False` compare by identity
- `case int()` accepts `True`. Put `case bool()` first where they differ
- Class patterns call `isinstance` and read attributes, which runs properties and descriptors
- Mapping patterns accept extra keys and never call `__missing__`
- Sequence patterns refuse `str`, `bytes` and `bytearray`, and a starred name binds a `list`

## [03]-[ATTRIBUTES]

Attribute reads try these in order, and `__getattr__` runs when all of them miss:
1. Descriptors on the class with `__set__` or `__delete__`, properties included
2. Instance `__dict__`
3. Descriptors with `__get__` alone, methods included, and plain class values

Descriptors can answer the class and its instances differently. `Column` returns a value on a row and itself on the class:

```python
class Row(msgspec.Struct, frozen=True):
    cells: tuple[str, ...]
    layout: Mapping[str, int]


class Column[T]:
    def __init__(self, decode: Callable[[str], T], /) -> None:
        self.decode = decode

    def __set_name__(self, owner: type, name: str, /) -> None:
        self.name = name

    @overload
    def __get__(self, row: None, owner: type, /) -> Self: ...
    @overload
    def __get__(self, row: Row, owner: type | None = None, /) -> T: ...
    def __get__(self, row: Row | None, owner: type | None = None, /) -> Self | T:
        return self if row is None else self.decode(row.cells[row.layout[self.name]])

    def where(self, accepts: Callable[[T], bool], /) -> Callable[[Mapping[str, int]], Callable[[tuple[str, ...]], bool]]:
        def bound(layout: Mapping[str, int], /) -> Callable[[tuple[str, ...]], bool]:
            offset = layout[self.name]
            return lambda cells: accepts(self.decode(cells[offset]))

        return bound


class Exposure(Row, frozen=True):
    instrument = Column(str)
    seconds = Column(float)
```

`Exposure(cells, layout).seconds` is a `float`. `Exposure.seconds.where(lambda seconds: seconds < 5)` is a query that finds its column once per layout and then tests raw rows. A misspelled column raises when the query binds, before any row is read.

- Special methods (`len`, `+`, `with`) look at the type and skip the instance
- `cached_property` stores its value in the instance's `__dict__`, which a msgspec record has under `dict=True` alone
- Weak references to a msgspec record need `weakref=True` on its class, and to a slotted dataclass `weakref_slot=True`
- Msgspec classes answer a field's name with its descriptor (`Stack.layers`). Name a field that way in place of a string, so a rename reaches it
- `@cache` on a method keeps every instance it was called on alive. Cache a function of plain values instead
- Each read of a method builds a new bound object. Compare methods with `==`, and hold one weakly through `weakref.WeakMethod`
- Defining `__eq__` sets `__hash__` to `None` unless the class defines both
- Binary operators return `NotImplemented` to let the other operand answer. Raising ends the dispatch

### [03.1]-[CLASS_CREATION]

Class bodies run first, then each `__set_name__`, then the parent's `__init_subclass__`, then the decorators from the bottom up.

- `@dataclass(slots=True)` returns a second class and runs both hooks again. Register a class from a decorator above it
- `__init_subclass__` of a msgspec record runs before `__struct_fields__` exists
- Descriptors assigned to a second name keep the last name they were told. Write one per attribute
- Inherited hooks take their own keywords and pass the rest to `super()`

## [04]-[CALLS]

- Defaults evaluate once, when the function is defined
- `partial` fills positional parameters from the left. `functools.Placeholder` skips one at run time, and ty and mypy both refuse it
- `partialmethod` puts its arguments after the receiver. In a class body, `partial` puts them before it on 3.15 and drops it on 3.13
- `functools.wraps` copies the name and signature tools show. Arguments still bind to the wrapper's own parameters
- `ParamSpec` keeps names and kinds of parameters. `TypeVarTuple` keeps positional types and loses keywords
- `singledispatch` reads the class of its first argument, accepts unions at registration and refuses parametrized types (`list[int]`)
- `cache` stores no failure, and concurrent first calls can each run the function

## [05]-[ANNOTATIONS]

Python 3.15 stores annotations as code and evaluates them when something reads them. Python 3.13 evaluates them as the function or class is defined.

| [INDEX] | [FORMAT]            | [RETURNS]                                                           |
| :-----: | :------------------ | :------------------------------------------------------------------ |
|  [01]   | `Format.VALUE`      | Evaluated values, raising `NameError` on a name nothing defines yet |
|  [02]   | `Format.FORWARDREF` | Values, with a `ForwardRef` for each such name                      |
|  [03]   | `Format.STRING`     | Approximate source text, for display alone                          |

- Read them through `annotationlib.get_annotations(<object>, format=...)` on 3.15, where the formats above exist
- `typing.get_type_hints(<class>, include_extras=True)` adds inherited ones on both interpreters
- `ForwardRef.evaluate(owner=<class>)` resolves a saved name once its class exists
- `type` statements are lazy on both interpreters. `<Alias>.__value__` evaluates the right side, and `isinstance` refuses the alias
- Names in annotations must exist when msgspec, cyclopts or `bpy.utils.register_class` reads them

## [06]-[TYPES]

- `TypeIs[T]` promises that exactly the values of `T` pass. A predicate accepting some of them (positive integers) returns `bool` or `TypeGuard[T]`
- Narrowing holds until something else can write. Bind the narrowed value to a name before a callback or an `await`
- Test a union of a tuple and a callable for the tuple, as `callable` narrows to a callable without a known signature. A collection takes a `TypeIs` over the callable's full type
- Mark a record nothing extends `@final`. An `isinstance` test for a tuple or mapping keeps every other class of the union that a subclass could make one
- Write an answer that changes between two reads as a method. Checkers take a property that answered once to answer the same again
- Type parameters a class returns alone are covariant, those it accepts alone are contravariant, and the rest are invariant
- Declare a field of a generic record `Final` (`form: Final[type[G]]`) where `Attached[Sun]` should pass as `Attached`. Records take their fields again in `__replace__`, which makes the parameter of a plain field invariant. Return a `Mapping` or `tuple` of it, as a `dict` or `list` is invariant too
- Take `Sequence`, `Mapping` or `Iterable` in parameters, so a caller's narrower element type fits
- `isinstance` against a `runtime_checkable` protocol tests that names exist, and reads neither signatures nor meaning
- Constrained parameters (`[T: (str, bytes)]`) pick one listed type. Bounds keep the caller's subtype
- `Annotated` and `NewType` change nothing at run time. Constraints hold where a decoder reads them
- `ReadOnly`, `Required` and `closed=True` describe a `TypedDict` to the checker, and the value stays a plain `dict`
- `StrEnum` and `IntEnum` members equal their plain value, so a key typed as one still finds the other

## [07]-[ITERATORS]

Generators hand out values and can return one more at their end. `yield from` forwards the values and evaluates to the returned one:

```python
def records(lines: Iterator[bytes], /) -> Generator[bytes, None, int]:
    count = 0
    for count, line in enumerate(iter(lines.__next__, b"END\n"), 1):
        yield line
    return count


def framed(lines: Iterator[bytes], /) -> Iterator[bytes]:
    count = yield from records(lines)
    yield f"rows={count}\n".encode()


def stored(database: str, lines: Iterator[bytes], /) -> None:
    with closing(connect(database, autocommit=False)) as db, db:
        db.executemany("INSERT INTO chunks(data) VALUES (?)", zip(framed(lines)))
```

`stored` writes the rows and their count in one transaction and holds one row in memory. `db` commits when the block ends and rolls back when `lines` raises, and `closing` closes the connection after either. Looping over `records` with `for` would lose the count.

- Iterators run once. Accept `Iterable` for one pass and `Collection` or `Sequence` for more
- `groupby` groups neighbors alone, and moving to the next group empties the last. Sort by the same key first
- `tee` keeps every value its slowest branch has yet to read
- `StopIteration` raised inside a generator becomes `RuntimeError`
- Closing a generator raises at its `yield`, so `finally` runs and later lines do not. Finish work before the last `yield`
- `with` blocks in a generator stay open while its caller runs, so `numpy.errstate` or `temp_override` in one changes the caller's code too
- `@contextmanager` functions that catch at their `yield` and return swallow the exception
- `ExitStack` unwinds in reverse. `pop_all()` moves its callbacks to a new stack, for a resource that outlives the function opening it
- `math.fsum` rounds once over all terms. `sum` over floats compensates its error, and `reduce` with `+` does not
- `min`, `max` and sorting give order-dependent answers over NaN. Drop NaN first, or use NumPy's `nan` functions

### [07.1]-[EXCEPTIONS]

- `raise <new> from <cause>` keeps the cause for the report, and `error.add_note(<text>)` adds context to the exception itself
- `except*` takes the matching part of a group and lets the rest continue. `group.split(<class>)` returns both parts as values
- `return`, `break` or `continue` in `finally` discards the active exception, and 3.15 warns about it

## [08]-[CONCURRENCY]

AnyIO is the one concurrency interface of code in an event loop, and Ruff refuses `asyncio` and `concurrent.futures`. A task group owns its tasks: it waits for all of them, and one that raises cancels its siblings.

`deliver` fetches ahead and commits in source order. A credit covers one item from the moment it is pulled until it is committed, so at most `window` items are held whatever finishes first:

```python
async def deliver[X, Y](
    source: AsyncIterator[X], fetch: Callable[[X], Coroutine[object, object, Y]], commit: Callable[[Y], Awaitable[None]], /, *, window: int
) -> None:
    credits = Semaphore(window)
    send, receive = create_memory_object_stream[TaskHandle[Y]](window)

    async def schedule() -> None:
        async with send:
            await credits.acquire()
            async for request in source:
                await send.send(group.create_task(fetch(request)))
                await credits.acquire()

    async with create_task_group() as group, receive:
        group.start_soon(schedule)
        async for task in receive:
            await commit(await task)
            credits.release()
```

Closing `send` ends the loop once the queued tasks are read. Wrap the call in `fail_after(<seconds>)` for a deadline. Items already committed stay committed when it is cancelled.

- AnyIO cancels a whole scope, and raises again at each `await` until the scope ends. Shield cleanup that has to await
- `to_thread.run_sync` waits for its function even when cancelled. `abandon_on_cancel=True` returns at once and leaves the function running
- Tasks copy the context variables of their parent. Setting one in a child changes nothing outside it
- `anyio.to_thread` copies context into the thread. `threading.Thread` and `ThreadPoolExecutor` start with an empty one
- Members run with the GIL on, so threads help while native code or I/O releases it. Python code gains from `to_interpreter` or `to_process`
- Subinterpreters refuse msgspec and NumPy on import. Send that work to a process
- `multiprocessing` starts by `fork` on Linux under 3.13 and by `forkserver` or `spawn` elsewhere. State the context in code Blender loads
- Call `bpy` from the main thread. Other threads hand their results to a timer

### [08.1]-[RESULTS_AS_THEY_FINISH]

Async generators must not yield inside a task group or timeout of their own. A task that raises cancels the caller's code, and the program ends with a bare cancellation in place of the error. A caller that stops early leaves the group open. Open the group in an `@asynccontextmanager` that hands out its stream:

```python
@asynccontextmanager
async def finished[T](steps: Iterable[Callable[[], Awaitable[T]]], /) -> AsyncGenerator[MemoryObjectReceiveStream[T]]:
    send, receive = create_memory_object_stream[T]()

    async def run(step: Callable[[], Awaitable[T]], results: MemoryObjectSendStream[T], /) -> None:
        async with results:
            await results.send(await step())

    async with create_task_group() as group, receive:
        async with send:
            for step in steps:
                group.start_soon(run, step, send.clone())
        yield receive
        group.cancel()
```

`async with finished(steps) as results` gives a stream `async for` reads in the order steps end. Leaving the block early cancels the rest. The generator a command returns can yield from inside that block, as `rasm.cli` closes the generator and awaits nothing between items.

### [08.2]-[THREADS_WITHOUT_A_LOOP]

Library functions Blender calls run in no event loop. A pure calculation there shares its rows among threads through a `ThreadPoolExecutor`, with a `banned-api` row for its file in the root `pyproject.toml`.

- Submit `copy_context().run` with the function, one copy per call. Without it the threads lose `numpy.errstate` and bound log fields
- Read `result()` of every future, as a failure no one reads stays silent
- Nothing stops a running thread. Long work checks an `Event` between its parts, or `anyio.from_thread.check_cancelled()` under a task

## [09]-[IMPORTS]

Python adds a module to `sys.modules` and then runs its body, so an import inside a cycle can meet a module with half its names. Move the shared part to a module both import. On 3.15 `lazy from` on both sides also works where neither body reads the other's names.

- `lazy` loads the module at the first read of the name. A decorator, base class, default or module constant reads it at once
- Lazy imports are refused inside `try`, functions and classes, and as `import *`. `with` and `if` blocks take them
- Failed loads raise where the name is first read, and again at each later read
- `sys.set_lazy_imports_filter` and `-X lazy_imports=all` belong to a program's entry, never to a library
- `python -X importtime=2 -c "import <module>"` lists each load with its time, cached ones included
- `importlib.metadata.entry_points(group="<group>")` finds plugins without importing them. `<point>.load()` imports one
- `importlib.reload` runs the module again in the same namespace. Names other modules imported keep the old objects

## [10]-[TEXT]

- `t"{seconds:.3f}s"` keeps each value with its expression, conversion and format, so a renderer decides how to escape or round it
- Templates hold references. Copy a mutable value first when the text records one moment
- `==` on text compares code points. Normalize with `unicodedata.normalize("NFC", text)` and fold case with `casefold` before comparing
- `len` and slices count code points, and a letter with its marks can take more than one
- `str.isdecimal` accepts what `int` reads, Persian and Arabic digits included. `isdigit` also accepts `²`, which `int` refuses
- `f"{value!r}"` calls `repr`, and a nested field sets the format (`f"{text:>{width}}"`)

## [11]-[BUFFERS]

`bytes`, `bytearray`, NumPy arrays and `memoryview` share memory through the buffer protocol. A view keeps the whole of its source alive, and a `bytearray` with a view open refuses to change size.

```python
def weighted(encoded: Buffer, weights: NDArray[float64], /) -> NDArray[float64]:
    return frombuffer(encoded, dtype=float32).reshape((-1, weights.size)) @ weights
```

`frombuffer` and `reshape` read `encoded` in place. The matrix product adds in `float64`, the wider type, and skips the array of products that `(rows * weights).sum(axis=1)` builds.

- Slicing an array shares its memory. Indexing by a list or a mask copies, and `reshape` copies when the order in memory differs
- Arrays over `bytes` are read-only, and arrays over a `bytearray` write through to it
- `array.setflags(write=False)` protects one array and the views made after it. Views made before can still write
- `array.astype(<dtype>, copy=False)` returns the array itself when the type already matches
- Python numbers take the array's type (`float32 + 1.0` is `float32`). Sums over `float32` stay `float32`, so name a wider `dtype` for many
- `nan != nan`, so compare results with `numpy.array_equal(a, b, equal_nan=True)`
- Broadcasting builds every pair (`a[:, None] - b`). For a nearest value in a sorted array, use `searchsorted` and look at both neighbors

### [11.1]-[NATIVE_LIBRARIES]

`ctypes` passes what a function's `argtypes` say, and assumes an `int` result until `restype` says otherwise.

```python
class Surface(Structure):
    """Object the library owns, its layout hidden."""


def library(path: Path, /) -> CDLL:
    image = CDLL(path)
    handle, plane = POINTER(Surface), ndpointer(float32, ndim=2, flags=("C_CONTIGUOUS", "WRITEABLE"))
    image.surface_open.argtypes, image.surface_open.restype = (c_char_p, POINTER(handle)), c_int
    image.surface_read.argtypes, image.surface_read.restype = (handle, plane, c_size_t, c_size_t), c_int
    image.surface_destroy.argtypes, image.surface_destroy.restype = (handle,), None
    return image


def opened(image: CDLL, path: Path, /) -> "Outcome[ctypes._Pointer[Surface]]":
    handle = POINTER(Surface)()
    match image.surface_open(bytes(path), byref(handle)):
        case 0:
            finalize(handle, image.surface_destroy, type(handle).from_buffer_copy(handle))
            return Ok(handle)
        case status:
            return Error(Fault.of(Reason.FAILED, path, status))
```

- State `argtypes` and `restype` once, where the library is opened. A pointer returned as an `int` loses its upper half
- Give each opaque object an empty `Structure`. Its `POINTER` refuses a handle of another kind, and `c_void_p` accepts any
- Type a record from the layout the library's build measured, and refuse a library of another digest. Fields copied by hand go wrong silently
- `ndpointer` refuses an array of another type, order or access. With `c_void_p` the library reads or writes past it
- Pass inputs through `numpy.require(<array>, float32, ("C", "A"))`, which copies what does not fit, and allocate outputs with `numpy.empty`
- Records and native objects keep no array alive whose address they hold. Keep a name bound to it until the last call that reads it
- Read a status code into a `Result` at the call. Release handles through a scope, or `weakref.finalize` on the object holding one
- `finalize` keeps its arguments alive, so give it a copy of the pointer. Keep the pointer it watches while native code can reach the object
- `c_char_p` results arrive as copied `bytes` and lose their address. Declare `c_void_p` for text the caller has to free
- Hold a `CFUNCTYPE` object while the library can call it, and catch everything inside. A raise is printed, and the library reads a random result
- `CDLL` releases the GIL during the call, so threads can use one handle at once. `PyDLL` holds it

## [12]-[MEASUREMENT]

| [INDEX] | [QUESTION]                      | [COMMAND]                                                                  |
| :-----: | :------------------------------ | :------------------------------------------------------------------------- |
|  [01]   | Where time goes in a script     | `python -m profiling.sampling run --flamegraph -o <file> <script>`         |
|  [02]   | What a running process does now | `python -m profiling.sampling dump <pid>`                                  |
|  [03]   | Which tasks wait, and where     | `python -m profiling.sampling attach --async-aware --async-mode all <pid>` |
|  [04]   | What startup loads              | `python -X importtime=2 -c "import <module>"`                              |
|  [05]   | What allocates                  | `take_snapshot().compare_to(<earlier>, "lineno")` from `tracemalloc`       |

CPython rewrites a line it runs often for the types it meets there. Lines that always see the same classes run faster, and `dis.dis(<function>, adaptive=True)` shows the form each took. Move work out of Python before tuning it: one NumPy, msgspec or `foreach_get` call replaces a loop of small ones. Use [benchmarks](../benchmarks/python.md) to compare revisions.

`profiling.sampling` runs on 3.15 and reads processes of its own minor alone. In Blender, use `cProfile` around the operation.
