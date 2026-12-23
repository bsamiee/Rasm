# [PYTHON]

Python 3.15.3, released December 8, 2026, is the stable CPython release. Python 3.16.0a3, released December 15, is the preview used here. Syntax, typing, interpreter optimizations, and build options apply at different boundaries. [3.15.3 release](https://www.python.org/downloads/release/python-3153/) · [3.16.0a3 release](https://www.python.org/downloads/release/python-3160a3/) · [3.16 schedule](https://peps.python.org/pep-0826/)

## [01]-[PREDICATES_AND_DEMAND]

One declaration gives a decoded value on instance access and a query operand on class access. Specializing a query against the header produces both the physical columns it may read and an executable predicate.

```python
from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass
from typing import Self, overload

type Cells = tuple[str, ...]
type Layout = Mapping[str, int]
type Predicate = Callable[[Cells], bool]
type Bound = tuple[frozenset[int], Predicate]
type Clause = Callable[[Layout], Bound]

@dataclass(frozen=True, slots=True)
class Quantified:
    reduce: Callable[[Iterable[bool]], bool]
    terms: tuple[Clause, ...]

    def __call__(self, layout: Layout, /) -> Bound:
        bound = tuple(term(layout) for term in self.terms)
        tests = tuple(test for _, test in bound)
        return (
            frozenset((*fields for fields, _ in bound)),
            lambda cells: self.reduce(test(cells) for test in tests),
        )

@dataclass(frozen=True, slots=True)
class Record:
    cells: Cells
    layout: Layout

class Field[T]:
    def __init__(self, decode: Callable[[str], T], /) -> None:
        self.decode = decode

    def __set_name__(self, owner: type, name: str, /) -> None:
        self.name = name

    @overload
    def __get__(self, instance: None, owner: type, /) -> Self: ...
    @overload
    def __get__(self, instance: Record, owner: type | None = None, /) -> T: ...
    def __get__(self, instance: Record | None, owner: type | None = None, /) -> Self | T:
        match instance:
            case None:
                return self
            case Record() as record:
                return self.decode(record.cells[record.layout[self.name]])

    def where(self, accepts: Callable[[T], bool], /) -> Clause:
        def bind(layout: Layout, /) -> Bound:
            offset, decode = layout[self.name], self.decode
            return frozenset((offset,)), lambda cells: accepts(decode(cells[offset]))
        return bind

class Exposure(Record):
    __slots__ = ()
    instrument = Field(str)
    seconds = Field(float)

header = ("instrument", "seconds")
layout = frozendict((name, offset) for offset, name in enumerate(header))
selection = Quantified(all, (
    Exposure.instrument.where({"guide", "spectrograph"}.__contains__),
    Exposure.seconds.where(lambda seconds: 1.5 <= seconds < 5),
))
required, accept = selection(layout)
retained = tuple(filter(accept, (("guide", "2.75"), ("calibration", "invalid"))))
```

`Field[T].where` pairs a decoder and an acceptance function at their shared type. The returned closure is an existential package. Callers can bind a heterogeneous tuple of clauses while each leaf keeps its own `T` private. A uniform `Callable[[object], bool]` would require every acceptance function to accept arbitrary objects. The chained comparison supplies one decoded float to both bounds and short-circuits on the lower comparison. An ordinary `Exposure(cells, layout).seconds` read resolves the descriptor, reads both record attributes, consults the header mapping by field name, and indexes the row. The bound leaf uses only its captured offset, decoder, and predicate. Binding saves descriptor and header lookups and per-row `Exposure` construction.

This product interpretation combines a set union with an ordered reduction. The unpacking generator in Python 3.15 streams child sets into `frozenset`. Repeated references to a column collapse in the set while distinct predicates on it remain. Even `any` needs every child to bind. A misspelled column therefore raises during binding even after an always-true branch of `any`. At evaluation, a rejected instrument lets `all` leave `"invalid"` unread. The set `{0, 1}` bounds potential column reads. It cannot authorize eager conversion of column 1. A storage engine can omit unrelated columns, then rebind against the compacted header because the original offsets refer to the original row. Empty conjunction and disjunction demand the same empty set and return opposite truth values. Translating an opaque leaf to another backend would require a representation of its operations. [Descriptor invocation](https://docs.python.org/3.15/howto/descriptor.html#overview-of-descriptor-invocation) · [Evaluation order](https://docs.python.org/3.15/reference/expressions.html#evaluation-order) · [Comparison chaining](https://docs.python.org/3.15/reference/expressions.html#comparisons)

Header positions have meaning within one layout. A persistent field identifier belongs in the interchange schema and can survive changes to a Python attribute or archive label. Reusing one `Field` object under distinct names calls `__set_name__` for each, and both bindings then use the last assigned name. Ordinary `__get__` receives an owner and an instance without the lookup spelling, so distinguishing aliases on one owner requires separate descriptors or a different access contract. An inherited descriptor keeps its declaration name and can read offsets from independently ordered subclass records. Assigning it after class creation skips automatic `__set_name__`. [Automatic name notification](https://docs.python.org/3.15/howto/descriptor.html#automatic-name-notification)

## [02]-[EVALUATION_ORDER]

Merge layout corrections in precedence order and resolve the renamed column once. Its new offset is zero.

```python
columns = {**layer for layer in (
    {"instrument": 0, "seconds": 1},
    {"instrument": 2, "exposure_seconds": 0},
)}
corrected = frozendict(columns | {
    "seconds": columns.get("exposure_seconds") ?? columns["seconds"],
})
```

Python 3.15 dictionary comprehension unpacking inserts each mapping in iteration order. Later values win, and a replaced key retains its insertion position. The corrected map binds `seconds` to zero and `instrument` to index 2. Python 3.16a3 evaluates the legacy lookup only when the current lookup returns `None`. An `or` selection would use the old offset and could decode an unrelated cell. Repeated `??` probes its candidates at most once, from left to right. A falsy value or an object with a side-effecting `__bool__` passes through without a truth test. The operator binds less tightly than `or` and more tightly than a conditional expression. Its AST is `BoolOp(op=Coalesce(), values=[...])`. A source transform must distinguish identity from Boolean coercion and preserve single evaluation and effects. `local or inherited ?? 8` groups as `(local or inherited) ?? 8`. PEP 824 supplies neither an overload hook nor `??=`. `operator.coalesce` was deferred. PEP 823 covers the separately proposed `?.` and `?[]`. [Comprehension unpacking](https://peps.python.org/pep-0798/) · [None coalescing](https://peps.python.org/pep-0824/) · [3.16a3 grammar](https://github.com/python/cpython/blob/v3.16.0a3/Grammar/python.gram)

`[*block for block in source]` materializes every block. The unpacking generator above streams their elements. A generator expression obtains the leftmost iterator immediately and defers subsequent iterable clauses until resume. The first clause of a comprehension in a class body can read class locals, while subsequent clauses generally cannot capture them. Iteration bindings remain local to the comprehension even when CPython inlines it. A walrus expression binds in the containing scope and follows `global` and `nonlocal`. Comprehensions exclude walruses in iterable clauses, rebinding of iteration targets, and assignment to an enclosing class scope. An annotation scope can read the immediately enclosing class namespace. Unpacking keyword arguments in `fn(**defaults, **override)` rejects duplicates, while a dictionary overlay makes replacement explicit. [Expressions](https://docs.python.org/3.15/reference/expressions.html) · [Assignment expression scope](https://peps.python.org/pep-0572/#scope-of-the-target) · [Comprehension inlining](https://peps.python.org/pep-0709/) · [Annotation scopes](https://docs.python.org/3.15/reference/executionmodel.html#annotation-scopes)

Structural patterns expose their observations through protocols. `case Header(version=2, kind=Kind.INDEX) as header` tests a class, fetches its attributes, checks values, and binds the original object. An unqualified name captures. A dotted value uses equality and repeated lookups can be cached within one match. `None`, `True`, and `False` use identity. OR alternatives bind the same names, with an irrefutable alternative permitted only at the end. Bindings from failed partial matches are unspecified. Guards run after structural matching. [Pattern semantics](https://peps.python.org/pep-0634/)

Class patterns call `isinstance` and can trigger descriptors. Positional patterns interpret `__match_args__`, so changing its order changes the meaning of published patterns. Keyword patterns bind by name. Mapping patterns use two-argument `get`, allowing extra keys and leaving `defaultdict.__missing__` untouched. Sequence patterns use sequence classification, exclude `str`, `bytes`, and `bytearray`, and allocate a list for a starred capture. A residual `case other: assert_never(other)` makes extending a closed union visible to type checking. Open descriptor and protocol implementations require a different exhaustiveness argument. [Match statement](https://docs.python.org/3.15/reference/compound_stmts.html#the-match-statement) · [Unreachable types](https://typing.python.org/en/latest/guides/unreachable.html)

## [03]-[PROVIDER_BINDING]

The registry needs the class returned by `@dataclass(slots=True)` and an endpoint whose receiver and lookup service are already bound. Those identities become available at different phases.

```python
from annotationlib import Format, get_annotations
from collections.abc import Awaitable
from functools import partial
from inspect import signature
from typing import Concatenate

constructed, schemas, endpoints = [], {}, []

class Provider(Record):
    __slots__ = ()

    def __init_subclass__(cls, **kwargs):
        super().__init_subclass__(**kwargs)
        constructed.append(cls)

def publish[T](cls: type[T], /) -> type[T]:
    schemas[cls] = get_annotations(cls, format=Format.FORWARDREF)
    return cls

@publish
@dataclass(frozen=True, slots=True)
class Manifest(Provider):
    header: Header
    seconds = Field(float)

    @classmethod
    async def locate(cls, read: Callable[[type[Self]], Awaitable[Layout]], /, *, column: str) -> int:
        return (await read(cls))[column]

@dataclass(frozen=True, slots=True)
class Header:
    columns: tuple[str, ...]

header_type = schemas[Manifest]["header"].evaluate(owner=Manifest)

def register[C, **P, R](
    add: Callable[[Callable[P, R]], None],
    operation: Callable[Concatenate[C, P], R], context: C, /,
) -> Callable[P, R]:
    endpoint = partial(operation, context)
    add(endpoint)
    return endpoint

locate = register(endpoints.append, Manifest.locate, read_layout)
public_signature = signature(locate, annotation_format=Format.STRING)
```

`read_layout` is the application's async lookup keyed by provider class. `await locate(column="seconds")` awaits that lookup with the replacement `Manifest` as receiver, then reads the offset. The public signature is `(*, column: 'str') -> 'int'`. `Manifest.locate` binds `cls` first, and `partial` fills its first remaining positional-only parameter. Applying the prefix to `Manifest.locate.__func__` would fill the receiver instead. `Concatenate` describes the prefix and `ParamSpec` preserves the remaining named and keyword-only parameters. `R` preserves the operation's coroutine return type for static clients. `partial` delegates to the underlying binder and `inspect.signature` derives the effective signature. `functools.wraps` supplies `__wrapped__` for introspection. Overriding `__signature__` changes what tools see, leaving the wrapper's binder and possibly stale annotations intact. [Partial application](https://docs.python.org/3.15/library/functools.html#functools.partial) · [Signature introspection](https://docs.python.org/3.15/library/inspect.html#inspect.signature) · [Parameter specifications](https://peps.python.org/pep-0612/)

`type.__new__` calls `Field.__set_name__` before `Provider.__init_subclass__`. A slotted dataclass then builds a replacement class and invokes both hooks again for the surviving descriptor. `constructed[-2]` records the pre-decoration class. `constructed[-1]` records the replacement, which enters `schemas`. Expressions for decorators evaluate outermost first, and their results apply innermost first. A registry outside a replacing decorator receives the replacement, just as registration outside instrumentation receives the instrumented callable. A function wrapper preserves method binding through `__get__`. A callable object needs its own descriptor implementation to do the same. With custom metaclasses, `__mro_entries__` resolves non-type bases before selection, `__prepare__` supplies the namespace, and forwarding `__classcell__` preserves zero-argument `super()`. Cooperative class hooks consume their own keywords and forward the rest along the C3 MRO. CPython 3.15 retargets the shared `__class__` cell when the dataclass transform finds it in a supported method or property. A replacing decorator that leaves an old cell can break zero-argument `super()` on its replacement. [Class construction](https://docs.python.org/3.15/reference/datamodel.html#customizing-class-creation) · [Slotted dataclasses](https://docs.python.org/3.15/library/dataclasses.html#dataclasses.dataclass) · [Tagged dataclass implementation](https://github.com/python/cpython/blob/v3.15.3/Lib/dataclasses.py#L1386)

At publication, `Header` is unresolved. `Format.FORWARDREF` returns a `ForwardRef` for that field. Reading `__annotations__` can instead trigger `__annotate__` for values. Evaluating that saved object after `Header` exists yields the actual class by using the owner's scope. `Format.VALUE` requests annotation values and can raise while a peer name is unresolved. `Format.STRING` returns approximate source spelling for display. All formats can execute custom annotation machinery. A metaclass can extract the evaluator from its prepared namespace with `get_annotate_from_class_namespace`. A graph builder can use `typing.evaluate_forward_ref` recursively for nested type expressions and `get_type_hints(include_extras=True)` to include inherited annotations and preserve metadata. `call_evaluate_function` requests a format from lazy type-alias and type-parameter evaluators. The annotations future import preserves stringization. [Annotation library](https://docs.python.org/3.15/library/annotationlib.html) · [Deferred evaluation](https://peps.python.org/pep-0649/) · [Annotation evaluator protocol](https://peps.python.org/pep-0749/) · [Type hint evaluation](https://docs.python.org/3.15/library/typing.html#typing.get_type_hints)

Names in `__code__.co_freevars` correspond positionally to `__closure__` cells, and a `nonlocal` assignment changes the value visible through shared cells. `__defaults__` and `__kwdefaults__` hold definition-time values visible to the binder. A factory can capture the same value privately. `partial` binds an already observed value, while a context lookup inside an async body observes the current task's binding when the body runs. `partialmethod` performs partial application through descriptor binding. `functools.Placeholder` fills positional holes in a partial, and `Signature.bind` interprets parameter kinds without running the body. `TypeVarTuple` in `Callable[[*Ts], R]` retains heterogeneous positional arguments. It cannot retain keyword names. `ParamSpec` cannot safely add a keyword already present in a possible captured signature. A callback protocol with overloaded `__call__` can express named alternatives explicitly. [Function objects](https://docs.python.org/3.15/reference/datamodel.html#user-defined-functions) · [Partial application](https://docs.python.org/3.15/library/functools.html) · [Type packs](https://peps.python.org/pep-0646/)

## [04]-[ATTRIBUTE_CONTRACTS]

Ordinary instance access visits data descriptors, the instance dictionary, non-data descriptors and class values, then `__getattr__` on `AttributeError`. Class access starts with metaclass data descriptors and searches the class MRO before metaclass fallback. `super(Anchor, obj).name` searches after `Anchor` and binds to the original subject. `inspect.getattr_static` can observe the descriptor object without invoking it. A descriptor defining `__set__` or `__delete__` has data-descriptor priority. A property without a setter still qualifies. A `cached_property` installs a matching instance-dictionary key that takes precedence over its non-data descriptor, and concurrent first reads can compute twice. Slots-only instances need a slot or another store for caching. Implicit special-method lookup normally consults the type directly. Delegate to `super().__getattribute__` for cooperative lookup. `classmethod` receives the actual subclass, and `staticmethod` leaves the callable unchanged. [Descriptor precedence](https://docs.python.org/3.15/howto/descriptor.html#overview-of-descriptor-invocation) · [Cached properties](https://docs.python.org/3.15/library/functools.html#functools.cached_property) · [Special methods](https://docs.python.org/3.15/reference/datamodel.html#special-method-lookup)

`EnumType.__getitem__` handles `Color["BLUE"]` before `__class_getitem__` can interpret a type argument. Binary numeric methods can return `NotImplemented` to delegate an operand pair, with priority for a distinct reflected method on the right operand's proper subtype. Raising `NotImplementedError` ends dispatch. Equality can fall back to identity, and equal keys require equal, stable hashes. `__iadd__` can mutate and return a receiver before assignment to the augmented target. A list in a tuple can therefore change even when tuple-item assignment raises. `operator.index` invokes `__index__` for lossless integer interpretation. `os.fspath` invokes `__fspath__` on path objects. In 3.16a3 text and bytes constructors normalize subclass results of `__str__`, `__repr__`, and `__bytes__` to exact built-in types, so subclass metadata needs a separate channel. [Data model](https://docs.python.org/3.15/reference/datamodel.html#emulating-numeric-types) · [3.16 language changes](https://docs.python.org/3.16/whatsnew/3.16.html#other-language-changes)

`singledispatch` dispatches on the first argument's runtime type and its MRO or registered ABCs. Unrelated ABCs can produce ambiguity, and `singledispatchmethod` uses the first non-receiver argument. Inherited field overloads continue to distinguish `Manifest.seconds` as `Field[float]` from an instance read as `float`. One implementation receives both calls. `@dataclass_transform` advertises constructor and field semantics to static tools. The decorator or metaclass owns the implementation. [Single dispatch](https://docs.python.org/3.15/library/functools.html#functools.singledispatch) · [Overload specification](https://typing.python.org/en/latest/spec/overload.html) · [Dataclass transforms](https://typing.python.org/en/latest/spec/dataclasses.html)

## [05]-[TYPE_WITNESSES]

`type[T]` describes a class with instances compatible with `T`. Python 3.15's `TypeForm[T]` can represent a type expression such as a union, `tuple[int, ...]`, `Literal["raw"]`, or a lazy alias. It establishes a static correspondence in a signature such as `decoder[T](shape: TypeForm[T]) -> Decoder[T]`. A concrete decoder establishes the runtime interpretation, including the supported algebra of type forms. A runtime `TypeAliasType` from a `type` statement can defer resolution and expose `evaluate_value`. `isinstance` takes a class or a suitable runtime union of classes. A lazy alias object or subscripted generic requires its own interpretation. The type parameters belong to an annotation scope and remain visible in `__type_params__`. A default `[T = bytes]` supplies omitted type arguments. A bound can preserve more specific subtypes through a result. A constraint list `[T: (str, bytes)]` selects one alternative and can promote a subclass to it. Independent union parameters admit mixed choices. [Type forms](https://typing.python.org/en/latest/spec/type-forms.html) · [Generic typing syntax](https://peps.python.org/pep-0695/) · [Type parameter defaults](https://peps.python.org/pep-0696/) · [Runtime union types](https://docs.python.org/3.15/library/stdtypes.html#types-union)

Bidirectional witnesses read and write the same `T`, making their type parameters invariant. An archive can index by ordinal day and exchange ISO dates. `date.fromisoformat("2026-W51-6").toordinal()` produces the same index as the calendar spelling `"2026-12-19"`. `date.fromordinal(day).isoformat()` uses the calendar spelling for both. The domain round trip preserves every representable ordinal, while the wire round trip is an idempotent normalization. A read-only capability can be covariant and a write-only capability contravariant. A read-only protocol property can likewise support covariance, while a writable attribute constrains both directions. `@runtime_checkable` uses static attribute lookup and frozen member names. Membership establishes attribute presence, leaving signatures, semantics, and buffer ownership to their respective contracts. [Date representations](https://docs.python.org/3.15/library/datetime.html#date-objects) · [Variance](https://typing.python.org/en/latest/spec/generics.html#variance) · [Runtime protocols](https://typing.python.org/en/latest/spec/protocol.html)

`TypeIs[T]` narrows on either outcome and requires `T` assignable to the input type. A positivity predicate leaves integers on its false path. It can promise `TypeGuard[int]`, never `TypeIs[int]`. `TypeGuard` can also narrow an invariant container to a different parameterization. A mutable list narrowed before a callback or an `await` keeps its claim only while aliases preserve the premise. A `TypedDict` is a runtime dictionary. `Required[T]` and `NotRequired[T]` govern presence independently of the value type, `ReadOnly` governs writes through the static shape, and `**options: Unpack[Options]` checks keyword arguments. Python 3.15 permits `closed=True` or typed extension keys via `extra_items=ReadOnly[T]`. A `@disjoint_base` declaration lets a checker rule out an intersection between incompatible nominal base families. Runtime storage and subclassing follow the class's actual layout and behavior. [Narrowing](https://typing.python.org/en/latest/spec/narrowing.html) · [TypedDict](https://typing.python.org/en/latest/spec/typeddict.html) · [Disjoint bases](https://peps.python.org/pep-0800/)

A gather of requested bytes can share page fetches while preserving output order and multiplicity. The decoder fixes the tagged request schema once.

```python
from typing import Annotated

from msgspec import Meta, Struct
from msgspec.json import Decoder

class File(Struct, frozen=True, tag="file", tag_field="storage"):
    path: str

class Archived(Struct, frozen=True, tag="archive", tag_field="storage"):
    object_name: str
    generation: str

class Read(Struct, frozen=True):
    source: File | Archived
    offset: Annotated[int, Meta(ge=0)]

decoder = Decoder(tuple[Read, ...])
slots = tuple((read.source, *divmod(read.offset, page_bytes)) for read in decoder.decode(wire))
pages = {
    (source, page): read_page(source, page * page_bytes, page_bytes)
    for source, page in dict.fromkeys((source, page) for source, page, _ in slots)
}
values = bytes(pages[source, page][offset] for source, page, offset in slots)
```

`wire` is a JSON array of requests. A source object with `"storage":"archive"` supplies an object name and generation, while `"storage":"file"` requires a path. `decoder` owns the tagged interpretation and rejects a negative offset at decoding. A direct call to `Read` can construct that invalid offset. Constructor annotations alone have no runtime force. A constraint required of every construction path needs a constructor invariant or a representation incapable of expressing the bad state. `Annotated` leaves the underlying static `int` while allowing the decoder to consume its metadata. Explicit tag strings preserve interchange across source class renames. `NewType` can distinguish equal runtime representations for a checker. A frozen record additionally gives a runtime identity with equality, hashing, and decomposition, subject to the mutability and hashability of members. Dataclass equality uses the exact class, and generated ordering follows field order. A separate sort key avoids making priority part of value identity. `copy.replace` delegates updates to the record's replacement contract. [Tagged unions](https://msgspec.dev/structs#tagged-unions) · [Constraints](https://msgspec.dev/constraints) · [Dataclasses](https://docs.python.org/3.15/library/dataclasses.html) · [Record replacement](https://docs.python.org/3.15/library/copy.html#copy.replace)

For positive `page_bytes`, `divmod` produces a page number and an in-page index together. Given offsets 1, 3, 1, and 5 over one source and four-byte pages, `read_page` receives requests at byte offsets 0 and 4. `slots` retains all four projections, so the first and third output bytes repeat. `dict.fromkeys` preserves first-use order across unique addresses. The fetcher must keep each source generation stable during the plan and return every requested byte, including on a short final page. Choosing a page width trades full-page reads and retained memory for I/O reduction. Mutable paths require a snapshot or version binding to make sharing equivalent to separate reads. For consecutive-page coalescing, group by source and by `page - ordinal` after sorting and deduplicating page numbers within each source. The difference is constant precisely across a consecutive run. Fetch one extent and project the original slots relative to its start. [Dictionary order](https://docs.python.org/3.15/library/stdtypes.html#mapping-types-dict) · [Structural matching](https://peps.python.org/pep-0634/)

Partial metadata updates can use `MISSING = sentinel("MISSING")` and a value type `str | None | MISSING`. `patch.get("label", MISSING)` preserves omission, which retains the stored label. A present `None` clears it and `""` sets an empty value. The sentinel uses identity, survives copying, and needs an importable binding for pickle identity. A null-coalescing expression addresses a different policy because its trigger is an actual null. A result type `Result[T | None, ReadFailure]` keeps an absent observation in the success case while distinguishing failures to observe it. [Sentinels](https://peps.python.org/pep-0661/)

Python 3.15 can decode recursively immutable JSON containers with `json.loads(data, array_hook=tuple, object_pairs_hook=frozendict)` from the standard library. The pairs hook receives source members before equal keys collapse and has priority over `object_hook`. For canonical data, decide duplicate handling while pairs are available and canonical iteration order before encoding. `frozendict` iterates in insertion order, compares independently of it, and hashes when its contents are hashable. Right-hand mappings win in a union. A mapping proxy is a live read-only view. For persistent point updates, a HAMT can share unaffected nodes, while repeated freezing of flat mappings can revisit every entry. [JSON hooks](https://docs.python.org/3.15/library/json.html) · [Frozen mappings](https://peps.python.org/pep-0814/) · [Mapping proxies](https://docs.python.org/3.15/library/types.html#types.MappingProxyType) · [Persistent HAMT](https://github.com/MagicStack/immutables)

## [06]-[GENERATORS_AND_TRANSACTIONS]

The delegated generator returns a count. Its consumer reifies that count as the last row of the same transaction.

```python
from collections.abc import Generator, Iterator
from contextlib import closing
from sqlite3 import connect

def records(lines: Iterator[bytes], /) -> Generator[bytes, None, int]:
    count = 0
    for count, line in enumerate(iter(lines.__next__, b"END\n"), 1):
        yield line
    return count

def framed(lines: Iterator[bytes], /) -> Iterator[bytes]:
    count = yield from records(lines)
    yield f"rows={count}\n".encode()

with closing(connect(database, autocommit=False)) as db, db:
    db.executemany("INSERT INTO archive_chunks(data) VALUES (?)", zip(framed(lines)))
```

`database` contains the destination table and `lines` is an owned input cursor. The callable `iter` consumes the delimiter, leaving the following extent on the cursor. Exhaustion can also delimit the final extent. A mandatory terminator needs a source that distinguishes EOF from delimiter consumption. `yield from` forwards records and receives the count as `StopIteration.value`. A plain `for` over `records` consumes the same data and discards that value, so a single-pass consumer would have to maintain its own counter. Delegation forwards supported `send`, `throw`, and `close` operations. `Generator[Yield, Send, Return]` describes the distinct channels and `Send` is contravariant. Raising `StopIteration` in a generator body becomes `RuntimeError`, whereas returning supplies its terminal value. An early close unwinds suspended generators and skips the footer. Async generators have `asend`, `athrow` and `aclose` but no terminal return value. `aclosing` runs finalization in the consumption context. [Generator delegation](https://peps.python.org/pep-0380/) · [Generator termination](https://peps.python.org/pep-0479/) · [Async closing](https://docs.python.org/3.15/library/contextlib.html#contextlib.aclosing)

`closing` owns the database handle. `db` owns the transaction and exits first. Successful exhaustion commits both data and footer. An insertion or producer exception rolls back the transaction before close, and commit failure also triggers rollback. `zip` gives SQLite each singleton parameter tuple on demand. An upfront tuple of rows would allocate a complete staging sequence and move input exceptions outside database consumption. `ExitStack` and `AsyncExitStack` unwind dynamically acquired resources in reverse order and transfer ownership through `pop_all`. A generator context manager receives the body's exception at its `yield`, and returning normally suppresses it. A callback registered with `ExitStack.callback` receives no exception state. An exit-aware registration can suppress or replace the exception before outer exits see it. [Connection context manager](https://docs.python.org/3.15/library/sqlite3.html#how-to-use-the-connection-context-manager) · [Context stack](https://docs.python.org/3.15/library/contextlib.html#contextlib.ExitStack)

`chain.from_iterable` consumes group handles lazily, while a call using `*groups` expands the outer input up front. `groupby` exposes adjacent runs over one underlying cursor, so advancing the outer group invalidates unconsumed items in the old group. `tee` retains values until its slowest cursor advances. An `Iterable[T]` can be one-shot. A snapshot or iterator factory makes replay an explicit capability. `islice` bounds the number of pulls without bounding work within an individual projection. Buffered decompression needs both contracts. A capped Zstandard output call can retain input internally, and `needs_input=False` allows empty-input calls to drain it. `eof` marks a frame and `unused_data` can begin the next. In 3.16a3, `ZSTD_VERSION_INFO` identifies build-time libzstd independently of the loaded version exposed by `zstd_version_info`. [Iterator algebra](https://docs.python.org/3.15/library/itertools.html) · [Zstandard](https://docs.python.org/3.16/library/compression.zstd.html#compression.zstd.ZstdDecompressor)

Folds retain an accumulated result. Scans publish intermediate states. `pairwise(accumulate(deltas, initial=0))` gives both sides of each budget crossing without retaining prefix history. `next` on a filtered crossing iterator halts before the tail. Parallel tree reductions need associative combination at the level actually represented. Floating-point rounding, exception ordering, or partition-sensitive conversion can change results when grouping changes. `math.fsum` and a declared accumulation dtype make different summation choices explicit. Python 3.15's `math.fmax` and `math.fmin` pick the number when exactly one argument is NaN, and `isnormal`, `issubnormal`, and `signbit` distinguish range and signed-zero contracts. A catamorphism supplies each parent its children's results. On a DAG the memo key must include every input that can change the result. Python retains recursive frames, so deep traversals can use a worklist. `graphlib.TopologicalSorter` owns dependency readiness through `get_ready` and completion through `done`. A scheduler can process an acyclic prefix even in the presence of a cycle, and controls tie-breaking and failure policy. [Accumulation](https://docs.python.org/3.15/library/itertools.html#itertools.accumulate) · [Math operations](https://docs.python.org/3.15/library/math.html) · [Dependency traversal](https://docs.python.org/3.15/library/graphlib.html)

Transducers transform a reducing step `(State, Item) → State`. Mapping precomposes the input projection and filtering uses a predicate to decide whether the downstream step runs. A step alone cannot flush a partially filled chunk or terminate at a quota. A driver exposing completion and early termination can interpret both independently of the sink. `functools.reduce` supplies a left fold that drains to exhaustion or an exception. Repeated tuple concatenation in that fold copies growing prefixes. A locally owned list followed by one freeze keeps accumulation linear.

Expression 7 uses the delegation channel differently. Inside `@effect.result[T, E]()`, `header = yield from parse_header(data)` delegates to a `Result`. `Ok.__iter__` yields the value and returns it on resumption. `Error.__iter__` raises `EffectError`, which the builder interprets as failure. The body parser can depend on the header without repeating a case split. An ordinary exception still unwinds. `map_error` translates failures, `bind` sequences dependent work, and applicative traversal needs a separate combination rule to collect independent errors. A transaction can roll back a staged write. A compensating action after commit is a new effect. [Result builder](https://github.com/dbrattli/Expression/blob/v7.0.0/expression/effect/result.py) · [Result operations](https://github.com/dbrattli/Expression/blob/v7.0.0/expression/core/result.py)

`except*` partitions an exception group recursively across handlers and propagates the unmatched remainder. `ExceptionGroup.split` makes the matched and remaining subtrees available as values. A regular `except` can handle a group as the unit of recovery. With no target, `except OSError, TimeoutError:` and its `except*` counterpart are valid since 3.14. With `as group`, the tuple needs parentheses. `raise ... from cause` records a causal translation, while `add_note` attaches context to the original exception. CPython warns when a `return`, `break`, or `continue` exits a `finally` suite, where transferring control can discard an active exception. [Exception groups](https://peps.python.org/pep-0654/) · [Exception list syntax](https://peps.python.org/pep-0758/) · [Exception notes](https://peps.python.org/pep-0678/) · [Finally exits](https://peps.python.org/pep-0765/)

## [07]-[BOUNDED_WORK]

One credit covers acquisition of a request, its fetch, any wait for predecessors and the commit itself. Queue capacity would release the credit as soon as delivery took a task handle.

```python
from asyncio import Queue, QueueShutDown, Semaphore, Task, TaskGroup, timeout_at
from collections.abc import AsyncIterator, Coroutine
from typing import Any

async def deliver[X, Y](
    source: AsyncIterator[X], fetch: Callable[[X], Coroutine[Any, Any, Y]],
    commit: Callable[[Y], Awaitable[None]], /, *, window: int, deadline: float,
) -> None:
    credits = Semaphore(window)
    pending = Queue[Task[Y]]()
    async with timeout_at(deadline), TaskGroup() as group:
        async def reserve() -> X:
            await credits.acquire()
            return await anext(source)

        async def schedule() -> None:
            try:
                async for request in aiter(reserve, stop_exception=StopAsyncIteration):
                    pending.put_nowait(group.create_task(fetch(request)))
            finally:
                pending.shutdown()

        producer = group.create_task(schedule())
        async for task in aiter(pending.get, stop_exception=QueueShutDown):
            await commit(await task)
            del task
            pending.task_done()
            credits.release()
        await producer
```

With a positive window, the reservation before `anext` prevents an extra pull beyond the bound. An exhausted source consumes at most one final local reservation without leaving a task to commit. Graceful shutdown marks the end of production and allows `get` to drain every queued task before raising `QueueShutDown`. Python 3.16a3 supplies both callable `aiter` forms. The producer task is awaited after the queue drains, so producer cancellation propagates even when it closes the queue. Other failures propagate through the task group. The synchronous callable adapter also gains `stop_exception` and named `stop_value`, while its value-only form compares against a sentinel. An ordinary value such as `None` can pass through the exception-terminated iterator. [3.16 iterator changes](https://docs.python.org/3.16/whatsnew/3.16.html#other-language-changes) · [Tagged callable iterator](https://github.com/python/cpython/blob/v3.16.0a3/Lib/_pybuiltins.py) · [Queue shutdown](https://docs.python.org/3.15/library/asyncio-queue.html#asyncio.Queue.shutdown)

Slow completion of a leading page can leave at most `window - 1` later pages waiting. Deleting the delivered task releases the delivery loop's strong reference before admitting a replacement. The FIFO retains the remaining handles, and each completed task retains its result. The caller owns source lifetime and can wrap an async generator in `aclosing`. One non-cancellation failure in the `TaskGroup` cancels and joins siblings, then propagates grouped failures. Per-page rejections can instead be result values. `timeout_at` uses the event loop's monotonic clock and encloses shutdown. Previous durable commits survive cancellation, and the current commit's atomicity belongs to the sink. An executor's `map(buffersize=...)` bounds work awaiting yield and lacks knowledge of downstream commit. `as_completed` permits overtaking. The page plan's slots can restore order later, at the cost of retaining those results. [Task groups and timeouts](https://docs.python.org/3.15/library/asyncio-task.html#task-groups) · [Executor buffering](https://docs.python.org/3.16/library/concurrent.futures.html#concurrent.futures.Executor.map)

Asyncio ordinarily injects `CancelledError` at a checkpoint per request, while AnyIO's cancel scopes can deliver cancellation again at subsequent checkpoints. `Task.cancelling()` reports a request count. `shield` separates the cancellation of an awaiter from cancellation of the operation, and the continuing operation needs a lifetime owner. A worker thread already running a blocking function can likewise outlive its waiter. AnyIO's `abandon_on_cancel` selects how long the async side waits. `TaskGroup.start` waits for `task_status.started()` in AnyIO. A zero-capacity memory object stream rendezvous transfers a value directly to a receiver, and `CapacityLimiter` counts outstanding borrows independently of stream capacity. [Asyncio cancellation](https://docs.python.org/3.15/library/asyncio-task.html#task-cancellation) · [AnyIO cancellation](https://anyio.readthedocs.io/en/stable/cancellation.html) · [Readiness](https://anyio.readthedocs.io/en/stable/tasks.html) · [Worker threads](https://anyio.readthedocs.io/en/stable/threads.html) · [Streams](https://anyio.readthedocs.io/en/stable/streams.html)

Copying a `Context` copies bindings. Mutating a bound object can affect other tasks holding the same reference, whereas rebinding changes the current context. `with variable.set(value):` restores the previous `ContextVar` binding. `asyncio.to_thread` copies context into the worker without transferring later rebindings back. Eager task creation can execute through the first suspension before `create_task` returns and can complete without joining the ready queue. Python 3.16a3 adds `eager_tasks` to `asyncio.run` and `Runner`. An async generator that yields while holding its own task group can suspend the owner outside its cancellation scope. PEP 789 proposes a restriction on that shape. `asyncio.capture_call_graph` exposes recorded await relationships and can miss causal links through queues. [Context variables](https://docs.python.org/3.15/library/contextvars.html) · [Eager execution](https://docs.python.org/3.16/whatsnew/3.16.html#asyncio) · [Task introspection](https://docs.python.org/3.15/library/asyncio-task.html#introspection) · [PEP 789 draft](https://peps.python.org/pep-0789/)

Threads share process state. Isolated interpreters have separate module state and can share only objects permitted by their channel. `InterpreterPoolExecutor` runs work in separate interpreters on threads and serializes calls and results. `concurrent.interpreters.create_queue` supplies explicit inter-interpreter transfer. In 3.16a3, an `Interpreter` context closes it on exit. Processes have separate address spaces. `spawn` imports into a fresh interpreter, `forkserver` delegates creation, and `fork` copies process state with only the calling thread surviving. Python 3.14 removed `fork` as a platform default. An application can supply its multiprocessing context to keep process state and transport assumptions consistent. In 3.16a3 the ordered and unordered `Pool.imap` variants accept `buffersize` and differ in result order. The `Executor.map` iterator can survive a mapped call's exception and offers explicit `close`. Closing discards waiting results and cancels work that can still be cancelled. [Interpreter isolation](https://docs.python.org/3.15/library/concurrent.interpreters.html) · [Process contexts](https://docs.python.org/3.15/library/multiprocessing.html#contexts-and-start-methods) · [3.16 executors](https://docs.python.org/3.16/library/concurrent.futures.html) · [3.16 multiprocessing](https://docs.python.org/3.16/whatsnew/3.16.html#multiprocessing)

Free-threaded CPython has been an officially supported optional build since 3.14. `sys.abi_info.free_threaded` describes binary capability, `sysconfig.get_config_var("Py_GIL_DISABLED")` exposes build configuration, and `sys._is_gil_enabled()` observes process policy. An extension can request the GIL on import, subject to explicit `-X gil=0` or `PYTHON_GIL=0` configuration. PEP 703 combines owner-thread reference-count fast paths, shared atomic counts, deferred accounting, synchronized containers, and changed reclamation. A refcount alone establishes neither ownership nor ordering. A coherent cache can compute concurrent misses more than once. `setdefault(key, produce())` eagerly computes its candidate even on a hit. A single-flight cache installs a shared pending operation under the lock and completes it outside the lock. Python 3.15's `threading.serialize_iterator` allocates successive results to competing callers over one synchronized cursor. `synchronized_iterator` constructs that wrapper, while `threading.concurrent_tee` broadcasts the full stream to each branch and retains data according to lag. [Free-threaded runtime](https://docs.python.org/3.15/howto/free-threading-python.html) · [PEP 703](https://peps.python.org/pep-0703/) · [Cache concurrency](https://docs.python.org/3.15/library/functools.html#functools.lru_cache) · [Iterator synchronization](https://docs.python.org/3.15/library/threading.html#iterator-synchronization)

## [08]-[STAGED_INTERPRETATION]

`entry_points(group="telemetry.readers", name="fits")` discovers declared providers from distribution metadata, and `provider, = ...` expresses a single selection when one provider must own the format. Calling `provider.load()` then imports the chosen module and resolves the declared object. Class and endpoint publication can run at load time. A provider can make its inline types available to clients through a `py.typed` distribution marker independently of runtime discovery. A registry populated by scanning import side effects would miss a module whose lazy binding no reader touches. A 3.15 `lazy import` can therefore defer a provider's numerical dependency without making provider discovery depend on that dependency's initialization. [Distribution entry points](https://packaging.python.org/en/latest/specifications/entry-points/) · [Entry point loading](https://docs.python.org/3.15/library/importlib.metadata.html#entry-points) · [Explicit lazy imports](https://peps.python.org/pep-0810/) · [Typed distributions](https://peps.python.org/pep-0561/)

A `py.typed` package publishes an interface as well as types. The typing specification treats underscored module files, underscored names and plain imports as private, and `__all__` overrides the rules for names. At runtime `__all__` selects what a star import binds, while `from package.module import name` can still reach a name it omits. mypy in strict mode, ty and Pyright at their defaults accept that import. An installed package keeps one absolute name. A host can also load a package under a name it assigns, as Blender does with `bl_ext.<repository>.<id>`, where relative imports follow the package. A tool that relocates packages can rewrite `import` statements, while `import_module("package.module")` keeps asking for the old name. Passing the imported function to the code that calls it leaves the dependency in a statement the tool can read. [Library interface](https://typing.python.org/en/latest/spec/distributing.html#library-interface-public-and-private-symbols) · [Star imports](https://docs.python.org/3.15/reference/simple_stmts.html#the-import-statement) · [Blender extension namespaces](https://docs.blender.org/manual/en/latest/advanced/extensions/addons.html#extensions-and-namespace)

Meta-path finders supply a `ModuleSpec`. A loader can create the module with `create_module`, and the interpreter inserts it into `sys.modules` before `exec_module` executes. Imports in a cycle can observe a partial namespace. `reload` reuses that namespace and clients holding old declarations keep their identities. In 3.15, `__spec__.cached` owns bytecode-cache metadata. Explicit `lazy import` and `lazy from` forms bind a placeholder at module scope and reify it on access. First use can therefore relocate the import's exception and top-level effects. A lazy from-import still initializes the source module. Raw namespace reads can expose placeholders, while ordinary attribute access resolves them. The syntax excludes star imports, function and class scope, and contexts such as a `try` suite that depend on immediate import failure. `Import.is_lazy` and `ImportFrom.is_lazy` preserve that choice in the AST. [Import system](https://docs.python.org/3.15/reference/import.html) · [Reload](https://docs.python.org/3.15/library/importlib.html#importlib.reload) · [3.15 import AST](https://docs.python.org/3.15/library/ast.html#ast.Import) · [Lazy import semantics](https://peps.python.org/pep-0810/#semantics)

`__lazy_modules__` expresses eligible names through ordinary syntax. `-X lazy_imports=normal` honors explicit and declarative requests, `none` forces eager imports, and `all` extends deferral to eligible imports. `sys.set_lazy_imports_filter` can decide by importer, requested name, and fromlist. `-X importtime=2` also reports cache hits. A `.start` entry names a `package.module:callable` that `site` executes after processing path extensions. A matching `.start` takes over the executable portion of a same-basename `.pth` while leaving its path entries effective. Startup tracing can report executable lines in both releases. `-S` suppresses automatic `site` initialization. Distribution metadata discovery and interpreter startup execute under different owners. [Lazy import controls](https://peps.python.org/pep-0810/#global-lazy-imports-control) · [Command-line options](https://docs.python.org/3.15/using/cmdline.html) · [Startup declarations](https://peps.python.org/pep-0829/) · [Tagged site implementation](https://github.com/python/cpython/blob/v3.16.0a3/Lib/site.py)

Evaluating `t"source={source!r} elapsed={seconds:.3f}s"` observes source and duration once. A log processor can retain the exact duration from the second interpolation's `value`. A display processor uses the stored `conversion` and `format_spec`, and rounds only for presentation. Parsing a formatted string would lose the unrounded measurement and the identity of its source. `Template.strings` preserves empty literal positions and `Template.interpolations` preserves alignment, while iteration omits empty literal segments. `Interpolation.expression` records source text and can change when a variable is renamed. Stable event field identifiers belong to the event schema. Templates keep the referenced objects alive, so mutable mappings can change between capture and rendering. Capture an immutable projection when a log represents a specific observation. [Template strings](https://peps.python.org/pep-0750/) · [Template and interpolation API](https://docs.python.org/3.15/library/string.templatelib.html)

PEP 701 puts f-string replacement fields inside the grammar. Tokens distinguish `FSTRING_START`, `FSTRING_MIDDLE`, and `FSTRING_END` from tokens in interpolation expressions. Expression grammar can reuse outer quotes, use backslashes where otherwise valid, and hold comments in multiline fields. A debug `=` retains source spelling, so the evaluated value alone is insufficient for source reconstruction. Formatters preserving spelling need tokens or source spans. In 3.16a3, `re.compile(r"[\p{Lu}&&[^A-Z]]")` selects Unicode uppercase letters outside ASCII `A-Z` without enumerating Unicode ranges. Nested character sets support union `||`, intersection `&&`, and difference `--`. Property escapes select or exclude Unicode properties. Python 3.15's `unicodedata.iter_graphemes` segments grapheme clusters, while normalization governs code-point equivalence and default UTF-8 mode governs decoding. Archive key offsets must specify their unit. In 3.16a3, `csv.reader(converter=...)` and `csv.writer(formatter=...)` can supply column-specific operations where the dialect would call `float` or `str`. The sniffer now trial-parses candidates including non-ASCII delimiters and escapes. An explicit dialect removes sampling dependence. `iconv:encoding` selects the backend on platforms with iconv support. [F-string grammar](https://peps.python.org/pep-0701/) · [Regular expression sets](https://docs.python.org/3.16/library/re.html#regular-expression-syntax) · [Unicode data](https://docs.python.org/3.15/library/unicodedata.html) · [UTF-8 mode](https://peps.python.org/pep-0686/) · [CSV changes](https://docs.python.org/3.16/whatsnew/3.16.html#csv) · [Codec changes](https://docs.python.org/3.16/whatsnew/3.16.html#codecs)

## [09]-[BUFFERS]

Buffer exports grant temporary access to an array representation. `Py_buffer` names the address, length, item size, format, dimensions, shape, strides, and optional indirect addressing. Request flags state requirements for writable, contiguous, or format-aware access. The exporter preserves the agreed layout until release. Read-only access can still observe writes through another alias. `collections.abc.Buffer` states participation and the exporter can reject specific flags. Python exporters implement `__buffer__` and `__release_buffer__`. Even a small slice can pin an entire exporter, which can make an owned copy cheaper over its lifetime. [Buffer protocol](https://docs.python.org/3.15/c-api/buffer.html) · [Python buffer hooks](https://peps.python.org/pep-0688/)

```python
backing = bytearray(range(8))
with memoryview(backing).cast("B", shape=(2, 4)) as rows, rows[:, 1:3] as columns:
    packed = columns.tobytes()
```

Python 3.16a3 produces a borrowed view with shape `(2, 2)` and strides `(4, 1)`. Logical traversal reads offsets 1, 2, 5, and 6. A strided consumer can read those bytes immediately without copying either row, while a contiguous export requires packing the selected values. `tobytes` allocates that owned copy explicitly. Writable subviews permit compatible slice assignment into shared storage. Integer indexes can drop axes, and ellipsis selects the intervening dimensions. `cast(..., order="F")` can interpret a flat buffer as column-major, and the alpha can flatten F-contiguous views. Changing the interpretation of strides can change which element each logical index names. A cast reinterprets bytes without numerically converting their values. Python 3.15 adds the native formats `Zf` and `Zd` for single- and double-precision complex cells. [3.16 memoryview changes](https://docs.python.org/3.16/whatsnew/3.16.html#other-language-changes) · [3.15 native formats](https://docs.python.org/3.15/whatsnew/3.15.html#changed-built-in-types)

```python
from collections.abc import Buffer
from numpy import einsum, float64, frombuffer
from numpy.typing import NDArray

def weighted_rows(encoded: Buffer, weights: NDArray[float64], /) -> NDArray[float64]:
    rows = frombuffer(encoded, dtype="<f4").reshape((-1, weights.size))
    return einsum("ij,j->i", rows, weights, dtype=float64)
```

Weights form a nonempty one-dimensional vector. Its length determines the record width and matches the second axis of the little-endian float32 view. Buffer length must represent an integral number of those records. `frombuffer` borrows contiguous storage and reshape describes its rows. `einsum` contracts the shared axis and requests float64 accumulation without the full product intermediate of `(rows * weights).sum(axis=1)`. Broadcasting describes logical shapes and can still allocate outputs between ufuncs. Basic slicing shares storage where possible, advanced indexing copies, and reshape can copy after a layout-changing operation. For sorted `b`, `searchsorted` plus the two neighboring candidates replaces the `len(a) × len(b)` distance array from `abs(a[:, None] - b[None, :])`. Clamp both neighbor indices and state a tie rule. For actual pairwise reductions, blocking limits temporary working sets. DLPack specifies device and stream ownership, and the Arrow C Data Interface makes release ownership explicit for columnar buffers. [NumPy buffer views](https://numpy.org/doc/2.5/reference/generated/numpy.frombuffer.html) · [NumPy contraction](https://numpy.org/doc/2.5/reference/generated/numpy.einsum.html) · [Copies and views](https://numpy.org/doc/2.5/user/basics.copies.html) · [DLPack](https://dmlc.github.io/dlpack/latest/python_spec.html) · [Arrow C Data Interface](https://arrow.apache.org/docs/format/CDataInterface.html)

Staging buffers can consume an immutable prefix with `bytearray.take_bytes(n)` or drain with `take_bytes()`. Suitable allocation state permits transferring storage to the result. Active exports constrain resizing and transfer. An incremental parser can advance a cursor over views and compact after releasing them, or copy small surviving records to let the larger storage go. A traceback can retain a failed frame and a suspended generator retains frame locals. Reference reclamation, allocator reuse, and returning resident pages are separate events. `sys.getsizeof` is shallow, and `tracemalloc` compares attributed allocations, including native allocations only when traced. `gc.freeze` can reduce bookkeeping mutations that break copy-on-write after `fork`. A slotted dataclass can opt into `weakref_slot=True`, and 3.15 allows `__dict__` and `__weakref__` slots more broadly and slots on tuple subclasses. [Bytearray consumption](https://docs.python.org/3.15/library/stdtypes.html#bytearray.take_bytes) · [Allocation tracing](https://docs.python.org/3.15/library/tracemalloc.html) · [GC](https://docs.python.org/3.15/library/gc.html) · [3.15 built-in changes](https://docs.python.org/3.15/whatsnew/3.15.html#changed-built-in-types)

Frame weak references in 3.16a3 let an instrument retain metadata without extending frame lifetime. Values in the metadata mapping must also avoid retaining the frame indirectly. `weakref.WeakMethod` tracks an ephemeral bound method through its underlying components. A `weakref.finalize` callback must not retain its target through its receiver. In 3.16a3 a reducer can use `copyreg.Proxy` for a weakly referenced object to preserve the same ownership graph after deserialization. The target must also be strongly referenced elsewhere in the same pickle. [Weak references](https://docs.python.org/3.15/library/weakref.html) · [Frame changes](https://docs.python.org/3.16/whatsnew/3.16.html#other-language-changes) · [Copy registry changes](https://docs.python.org/3.16/whatsnew/3.16.html#copyreg)

## [10]-[SPECIALIZATION]

CPython's PEG recognizer uses soft keywords in their grammatical positions and `~` to commit to an alternative. Symbol-table analysis classifies locals, cells, free variables, and globals before the compiler emits and optimizes instructions and assembles exception and position metadata. An AST can parse successfully and fail compilation on a scope rule. `ast.parse(feature_version=...)` approximates an earlier grammar using the current parser. `ast.PyCF_OPTIMIZED_AST` requests the optimized tree. An `ast.NodeTransformer` preserving source attribution uses `copy_location` and supplies required positions before compilation with `fix_missing_locations`. In 3.15, a `module` argument to compiler and parser entry points can attribute warnings to that module. [Compiler internals](https://devguide.python.org/internals/compiler/) · [PEG grammar](https://peps.python.org/pep-0617/) · [AST API](https://docs.python.org/3.15/library/ast.html)

`symtable.symtable(tree, filename, "exec")` accepts an AST in 3.16a3. `INLINED_COMPREHENSION` records a lexical child for the layout overlay without requiring a separate code object. `LOAD_FAST_AND_CLEAR` can save a displaced local for restoration on both normal and exceptional exit from an inlined comprehension. A generator expression uses a resumable code object. For optimized frames in 3.13 and later, `frame.f_locals` provides a write-through proxy and `locals()` provides a new snapshot per call. `co_lines()` and `co_positions()` can report missing positions for generated instructions. [3.16 symbol table](https://docs.python.org/3.16/whatsnew/3.16.html#symtable) · [PEP 709](https://peps.python.org/pep-0709/) · [PEP 667](https://peps.python.org/pep-0667/) · [Code objects](https://docs.python.org/3.15/reference/datamodel.html#code-objects)

Run the ordinary `Exposure(cells, layout).seconds` access on a stream of same-type records, then inspect `dis.dis(Field.__get__, adaptive=True, show_caches=True)`. The `record.cells` and `record.layout` sites can select `LOAD_ATTR_SLOT`, whose cached slot index is guarded by the receiver type version. Replacing either descriptor on the class or introducing a differently laid out receiver invalidates the assumption. A frozen dataclass restricts instance writes and leaves the class's attributes independently mutable. The bound predicate eliminates both attribute sites, including their guards, and a stable exact-tuple plus integer index can cheaply specialize as `BINARY_OP_SUBSCR_TUPLE_INT`. Feeding lists instead introduces a different representation and invalidates that tuple assumption. A transformation that eliminates a lookup removes its observation even when the interpreter had already made the lookup cheap. [Adaptive interpreter](https://peps.python.org/pep-0659/) · [Tagged slot and tuple instructions](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c#L2999) · [Specialization selection](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c) · [Adaptive disassembly](https://docs.python.org/3.15/library/dis.html)

Building a clause with `Exposure.seconds.where(...)` first executes the custom `Field` descriptor. A stable subsequent method load can keep `Field.where` and its receiver separate, avoiding a transient method object. Assigning `where = Exposure.seconds.where` instead retains the receiver in a bound method with its own lifetime. A Python function specialization can transfer arguments directly to the frame, and vectorcall separates argument pointers from keyword names without requiring a tuple and dictionary for each call. Quickened instructions and their cache state describe a particular site, build, and execution history. Instrumentation itself can change the observed instructions. [Method-load bytecodes](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c#L4253) · [Vectorcall](https://peps.python.org/pep-0590/) · [Disassembly](https://docs.python.org/3.15/library/dis.html)

Tier 1 adaptive bytecode installs specialized forms with inline caches. `--with-tail-call-interp` selects a C tail-call implementation of opcode dispatch where supported. Python frame and recursion semantics remain the same. The tier 2 optimizer traces micro-operations with guards and side exits. The experimental JIT emits native copies of compiled and patched stencils from optimized traces. CPython 3.15's JIT broadens the supported operations and control flow, adds basic register allocation, and uses LLVM 21 to generate stencils when building. `--enable-experimental-jit=yes` enables it in a compatible build. `yes-off` builds the JIT and leaves activation to `PYTHON_JIT=1`. `sys._jit.is_available()`, `is_enabled()`, and `is_active()` distinguish binary capability, process setting, and the current execution state. A branch querying `is_active()` in the hot loop affects the trace being measured. Frame pointers on supported 3.15 builds and selected native JIT unwinding support improve native stack attribution. [Configure options](https://docs.python.org/3.15/using/configure.html) · [3.15 JIT changes](https://docs.python.org/3.15/whatsnew/3.15.html#upgraded-experimental-jit-compiler) · [JIT build](https://github.com/python/cpython/blob/v3.15.3/Tools/jit/README.md) · [JIT introspection](https://docs.python.org/3.15/library/sys.html#sys._jit) · [Frame pointers](https://peps.python.org/pep-0831/)

`sys.monitoring` registers tool-scoped callbacks globally or per selected code object. Monitoring `PY_START` for the field getter distinguishes descriptor entry from executing a predicate with captured offsets. `PY_RESUME`, `PY_YIELD`, and `PY_RETURN` expose generator lifetime separately from call counts. A supported local callback can return `DISABLE` to stop notifications at that location until events restart. `profiling.sampling` can record thread stacks and async await relationships while attaching to a running process or launching a workload. CPU and wall sampling expose different proportions of runnable, waiting, and native execution. `profiling.tracing` implements deterministic call tracing, including the functionality exposed by `cProfile`. Timing a decorator on an async operation must include awaiting its body, and timing a generator must span consumption. In a timing decorator's `finally`, a recorder exception can replace the failure it was meant to measure. [Monitoring API](https://docs.python.org/3.15/library/sys.monitoring.html) · [Profiling](https://docs.python.org/3.15/library/profiling.html) · [Sampling profiler](https://peps.python.org/pep-0799/)

## [11]-[NATIVE_EXTENSIONS]

Native page readers can queue a completion with an opaque `PyInterpreterView`, a callback key, and an owned native result buffer. Python callback references stay in that interpreter's module state. The native job can finish after the initiating task is cancelled or the interpreter begins shutdown. Its data can be discarded without attaching a Python thread state. A job borrowing a `Py_buffer` needs an attached owner to release the export and must keep the negotiated layout alive until that release. Even a read-only export requires synchronization around concurrent writes. [Extension isolation](https://docs.python.org/3.15/howto/isolating-extensions.html) · [Buffer release](https://docs.python.org/3.15/c-api/buffer.html) · [Interpreter views](https://peps.python.org/pep-0788/#interpreter-views)

`PyThreadState_EnsureFromView` either returns a token for the intended interpreter or returns `NULL`. Interpreter shutdown returns `NULL` without setting a Python exception, and memory exhaustion can also cause failure. On failure, discard the native result and close a one-shot view without touching Python references. On success, the token keeps the interpreter active until `PyThreadState_Release`. Resolve the callback under attachment. `PyDict_GetItemRef` acquires an owned reference when the registry key is present, which survives removal by another thread. A borrowed pointer followed by `Py_INCREF` can race with deletion. `PyList_GetItemRef` covers a corresponding list access. Traversal of a mutable dictionary with `PyDict_Next` needs a critical section under free threading. Acquire owned references before leaving `Py_BEGIN_CRITICAL_SECTION` / `Py_END_CRITICAL_SECTION` when retaining elements. `PyInterpreterGuard` deliberately extends the protected lifetime and therefore needs a definite owner with an eventual release. `Py_BEGIN_ALLOW_THREADS` detaches around native-only work, while refcount operations and callbacks need the appropriate attached state even without the GIL. [Thread entry and release](https://peps.python.org/pep-0788/#thread-states) · [Free-threaded extensions](https://docs.python.org/3.15/howto/free-threading-extensions.html) · [Thread state](https://docs.python.org/3.15/c-api/threads.html)

While attached, the reader converts variable-size native chunks to Python values and publishes one list. The 3.16a3 builder makes unpublished state the unit of ownership. `PyListBuilder_Create` reserves storage before publication, and bulk `PyListBuilder_ExtendArraySteal(builder, items, count)` consumes each owned item reference, avoiding individual locked appends and reference increments. On success the builder owns the items. On extension failure the builder retains previously committed chunks, and the failed batch's references have been consumed. It can be discarded once to free all prior chunks. Boxes created before a failure that prevents calling the steal API still belong to the caller. `PyListBuilder_AppendSteal` transfers one reference even on error, while `Append` and `ExtendArray` leave the caller's original references owned by the caller. [3.16 list builders](https://docs.python.org/3.16/c-api/list.html#list-builder-api) · [Tagged builder implementation](https://github.com/python/cpython/blob/v3.16.0a3/Objects/listobject.c)

`PyListBuilder_Finish` invalidates the builder on either outcome. Success gives the caller one owned list reference. On error the builder has already been consumed and the result is `NULL`. Passing the list to `PyObject_CallOneArg` keeps the caller's list reference, and success returns another owned reference. Release what remains under the attached state. Report callback or boxing failures there as well, then release the token once and dispose of native storage and the one-shot view. Worker-side mutation stays confined to an unpublished builder, so consumers first see the list after finalization. `PyBytesWriter_Create`, `PyBytesWriter_Finish`, and `PyBytesWriter_Discard` provide a 3.15 bytes analogue. `PyDict_AsFrozenDictAndClear` moves dictionary entries into a frozen result on success. Python 3.16a3 adds that operation and `PyUnicodeWriter` to the Limited API. [List finalization](https://docs.python.org/3.16/c-api/list.html#c.PyListBuilder_Finish) · [Call protocol](https://docs.python.org/3.16/c-api/call.html#c.PyObject_CallOneArg) · [Bytes writer](https://peps.python.org/pep-0782/) · [3.16 C API changes](https://docs.python.org/3.16/whatsnew/3.16.html#c-api-changes)

`Py_mod_exec` and `PyModule_GetState` provide module-owned configuration and callback state. A heap type created with `PyType_FromModuleAndSpec` can recover its owning module. `Py_mod_multiple_interpreters` describes interpreter compatibility and `Py_mod_gil` declares whether GIL protection is required. An isolated module instance can be shared by concurrent threads, so its compound operations still need coordination. A synchronized process-global Python object can violate isolation when used across interpreters. Native queues with per-interpreter reference ownership can keep allocation and shutdown distinct from application ordering. [Extension isolation](https://docs.python.org/3.15/howto/isolating-extensions.html) · [Multi-phase initialization](https://docs.python.org/3.15/c-api/module.html#multi-phase-initialization)

Limited API declarations describe source interfaces. Stable ABI guarantees cover binary dependencies across compatible releases and platforms. On GIL-enabled headers, `Py_LIMITED_API` selects the `abi3` target. Python 3.15's `Py_TARGET_ABI3T` selects the free-threaded Stable ABI and its opaque `PyObject`, `PyVarObject`, and module definitions. Store private instance data through negative `basicsize` and `PyObject_GetTypeData` when using opaque layouts. `PyModExport_<name>` returns unified `PySlot` metadata, with `Py_mod_abi` declaring the binary contract. Defining both targets at the same version selects their common contract. A dual-target wheel uses an `abi3.abi3t` ABI tag and a minimum CPython tag. The API target still determines symbol availability, including list builders added to the Stable ABI in 3.16. `PyUnstable_*` functions expose a weaker compatibility promise than ordinary public C API functions. [Stable ABI](https://docs.python.org/3.15/c-api/stable.html) · [abi3t specification](https://peps.python.org/pep-0803/#choosing-the-target-abi) · [Opaque types guide](https://docs.python.org/3.15/howto/abi3t-migration.html) · [Extension exports](https://peps.python.org/pep-0793/) · [Unified slots](https://peps.python.org/pep-0820/) · [Wheel compatibility tags](https://packaging.python.org/en/latest/specifications/platform-compatibility-tags/)

In 3.16a3, type caches are per type and `PyType_ClearCache` is a no-op. Type identifiers supported by `Py_GetConstant` and `Py_GetConstantBorrowed` supply public Python type references without exposing static layouts to Stable ABI clients. The alpha's `ctypes.util.struct` and `wrap_dll_function` derive native declarations from annotations and signatures, while the declared native ABI supplies alignment, calling conventions, and reference ownership. The libffi version information requires libffi 3.5 or newer. [3.16 C API](https://docs.python.org/3.16/whatsnew/3.16.html#c-api-changes) · [3.16 ctypes](https://docs.python.org/3.16/whatsnew/3.16.html#ctypes)
