# Python

## Descriptor-bound query compilation

An external table supplies column order. A declaration supplies domain names and decoding functions. An expression supplies predicate structure. Bind names to offsets once, then evaluate rows under that specialization. The same field has a class-level meaning for expression construction and an instance-level meaning for direct record access.

```python
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from functools import partial
from operator import le
from typing import Self, overload

type Cells = tuple[str, ...]
type Layout = Mapping[str, int]
type Kernel = Callable[[Cells], bool]

def conjunction(left: Kernel, right: Kernel, /) -> Kernel:
    return lambda cells: left(cells) and right(cells)

@dataclass(frozen=True, slots=True)
class Criterion:
    lower: Callable[[Layout], Kernel]

    def __and__(self, other: Criterion, /) -> Criterion:
        return Criterion(
            lambda layout: conjunction(self.lower(layout), other.lower(layout))
        )

@dataclass(frozen=True, slots=True)
class Row:
    cells: Cells
    layout: Layout

class Field[T]:
    def __init__(self, decode: Callable[[str], T], /) -> None:
        self.decode = decode

    def __set_name__(self, owner: type, name: str) -> None:
        self.name = name

    @overload
    def __get__(self, instance: None, owner: type, /) -> Self: ...

    @overload
    def __get__(self, instance: Row, owner: type | None = None, /) -> T: ...

    def __get__(self, instance: Row | None, owner: type | None = None, /) -> Self | T:
        return self if instance is None else self.decode(instance.cells[instance.layout[self.name]])

    def accepts(self, predicate: Callable[[T], bool], /) -> Criterion:
        def lower(layout: Layout) -> Kernel:
            offset, decode = layout[self.name], self.decode
            return lambda cells: predicate(decode(cells[offset]))

        return Criterion(lower)

class Sample(Row):
    __slots__ = ()

    exposure = Field(float)
    band = Field(str)

def has_prefix(prefix: str, value: str, /) -> bool:
    return value.startswith(prefix)

layout = frozendict((name, index) for index, name in enumerate(("band", "exposure")))
criterion = Sample.exposure.accepts(partial(le, 1.5)) & Sample.band.accepts(
    partial(has_prefix, "near")
)
emit = criterion.lower(layout)
retained = tuple(filter(emit, (("near-infrared", "2.75"), ("infrared", "3.50"))))
```

`Sample.exposure` gives a `Field[float]` and `Sample(cells, layout).exposure` gives a float. A checker can reject a text predicate on the numeric field. `__set_name__` derives the layout key from the declaration. Lowering binds offsets 1 and 0 into two composed kernels. Filtering retains only `("near-infrared", "2.75")`. Each row executes the compiled short-circuiting predicate without dispatch over field names or creation of a row wrapper. The layout is a bind-time input. Row values remain execution-time inputs. Reordering external columns changes the layout rather than the query, and a missing field raises while binding the plan. Invalid numeric cells raise when the kernel actually reaches them.

This is **specialization by closure** and a **shallow embedded DSL**. Each criterion is already an executable lowering operation. It composes without allocating an AST or traversing a node type at execution. A reified syntax tree becomes useful when operations such as normalization, query explanation, distributive rewrites, backend selection, or extraction of shared subexpressions need inspectable structure. The law for reordering predicates includes observability. Replacing `a and b` with `b and a` can change which invalid cell fails first, despite equal results on valid rows. Common subexpression reuse also changes decoding counts. State whether decoders are total over admitted inputs before optimizing by algebraic equivalence.

| Construct | Structural role |
| --- | --- |
| Descriptor binding | Control class-level declaration and instance-level evaluation with one typed member |
| Binding-time analysis | Assign layout and backend choices before the per-row call |
| Staged lowering | Turn a declaration into a specialized executable while still retaining a value-level plan |
| Deep embedding | Reify operations as nodes for transformations and multiple backends |
| Shallow embedding | Compose denotations directly and avoid traversal of an intermediate tree |
| Residual program | Evaluate only the operations that depend on the input at execution |
| Predicate pushdown | Move selection toward the source subject to equivalent null and error semantics |
| Common subexpression elimination | Share decoding or conversion under the relevant purity and lifetime contract |

The descriptor protocol defines the dual lookup. It supplies the same structural affordance used by SQLAlchemy instrumented attributes and hybrids, where built class expressions and instance values are different interpretations. [Python descriptor protocol](https://docs.python.org/3.15/howto/descriptor.html) · [SQLAlchemy hybrid descriptors](https://docs.sqlalchemy.org/en/21/orm/extensions/hybrid.html)

## Callable and type-form polymorphism

```python
from collections.abc import Callable
from typing import TypeForm

def observed[**P, R](
    invoke: Callable[P, R], /, *, report: Callable[[float], None]
) -> Callable[P, R]:
    ...

def decode[T](shape: TypeForm[T], raw: bytes, /) -> T:
    ...
```

`...` is a placeholder body in these signatures. Type parameters between square brackets on a definition are native Python syntax from 3.12. `P` represents a parameter specification and `R` represents a return type. `TypeForm` arrives in the 3.15 standard library. `decode(list[int], b"[1,2]")` spells a runtime type form and yields a statically inferred `list[int]` in a checker supporting it. The implementation still needs a codec that supports the forms it accepts. The annotations establish the published relationship. A decoder supplies the actual behavior. [PEP 695](https://peps.python.org/pep-0695/) · [Typing specification for type forms](https://typing.python.org/en/latest/spec/type-forms.html)

| Spelling | Name | Read it as |
| --- | --- | --- |
| `def pick[T](items: Iterable[T]) -> T:` | Generic function | A caller supplies one element type preserved in the answer |
| `[T: SupportsIndex]` | Upper bound | Every admitted type supports integer indexing conversion |
| `[T: (str, bytes)]` | Value constraints | The function uses one member of a specific family |
| `[T = str]` | Type parameter default | An omitted type argument defaults to string |
| `[**P, R]` | Parameter specification | Preserve all the wrapped callable's parameters |
| `[*Ts]` | Variadic type parameters | Preserve a sequence of positional types |
| `obj, /, *, limit` | Parameter kinds | The subject is positional and limit must be named |
| `T \| None` | Union | The result is a T or the absence value |
| `type Job = Local \| Remote` | Type alias statement | Give a domain name to a union of cases |
| `Annotated[int, constraint]` | Metadata | A named consumer can interpret a constraint on integers |
| `x := parser(text)` | Assignment expression | Bind a value while evaluating the containing expression |

A bound keeps a more precise subtype where inference permits. In `def clone[T: Copyable](value: T) -> T`, the caller can get its particular input type back if the implementation can honor that promise. A constrained variable chooses one declared constraint, so a subclass of `str` can be promoted to `str`. `def join[T: (str, bytes)](left: T, right: T) -> T` expresses a same-family operation that rejects mixing text and bytes statically. A parameter annotated `str | bytes` by itself expresses independent membership and allows mixed pairs. [Typing specification for generics](https://typing.python.org/en/latest/spec/generics.html) · [PEP 696 type defaults](https://peps.python.org/pep-0696/)

### Higher-order signature preservation

`Callable[[int], bytes]` is enough for a positional encoding step. A callable protocol can specify names, overloads, variadic parameters, properties, and keyword-only requirements. Capture a whole signature with `ParamSpec`. Use `Concatenate` when the runtime wrapper prepends a positional dependency. A `TypeVarTuple` preserves positional types in an argument tuple, such as a set of axes that survives a transformation. These mechanisms describe different relationships.

```python
from collections.abc import Callable
from typing import Protocol

class Encoder(Protocol):
    def __call__(self, value: int, /, *, signed: bool) -> bytes: ...

def invoke[*Ts, R](
    operation: Callable[[*Ts], R], operands: tuple[*Ts], /
) -> R:
    return operation(*operands)
```

A `tuple[int, str]` sent to `invoke` demands a callable accepting those two positional types in order. A fixed `tuple[int, ...]` promises any number of integers. A function that only reads a sequence normally accepts a covariant read interface such as `Sequence[T]`. A mutable `list[T]` is invariant because a consumer reading and writing animals could insert a dog into a collection of cats. A `Protocol` property can expose a covariant value where a writable attribute forces invariance. [Callable protocols](https://typing.python.org/en/latest/spec/callables.html#callback-protocols) · [Variadic generics](https://peps.python.org/pep-0646/) · [Variance](https://typing.python.org/en/latest/spec/generics.html#variance)

A dependency-injecting decorator can take `Callable[Concatenate[Context, P], R]` and publish `Callable[P, R]`. That erases one initial positional dependency from the public signature while preserving positional-only and keyword-only details in `P`. An injected keyword with a fixed name can collide with a named member already present in `P`, and the typing specification deliberately lacks a general keyword-concatenation operator. `functools.Placeholder` fills fixed positional holes at runtime and has a distinct call contract. For a public decorator, reconcile the inferred static signature and the introspected runtime signature because `wraps` otherwise exposes the original callable through `__wrapped__`. [PEP 612](https://peps.python.org/pep-0612/) · [Partial application](https://docs.python.org/3.15/library/functools.html#functools.Placeholder)

## Protocol dispatch and subscription

Implicit special-method lookup starts at the type and ordinarily bypasses instance attribute lookup. Setting an instance attribute named `__len__` changes an explicit attribute read and leaves `len(instance)` governed by its type. Subscription has a similar type-level dispatch boundary, and class subscription can dispatch through the metaclass. [Special-method lookup](https://docs.python.org/3.15/reference/datamodel.html#special-method-lookup)

### An indexer that preserves a view

The example represents regularly spaced frame numbers. Delegate subscripting to `range`, which already handles negative indices, strides, and normalization for slicing.

```python
from collections.abc import Iterator, Sequence
from dataclasses import dataclass
from operator import index
from typing import SupportsIndex, overload

@dataclass(frozen=True, slots=True)
class Frames(Sequence[int]):
    numbers: range

    def __len__(self) -> int:
        return len(self.numbers)

    def __iter__(self) -> Iterator[int]:
        return iter(self.numbers)

    @overload
    def __getitem__(self, key: SupportsIndex, /) -> int: ...

    @overload
    def __getitem__(self, key: slice, /) -> Frames: ...

    def __getitem__(self, key: SupportsIndex | slice, /) -> int | Frames:
        return Frames(self.numbers[key]) if isinstance(key, slice) else self.numbers[index(key)]
```

`Frames(range(10, 20, 2))[-1]` produces `18`. Taking `[1:4:2]` produces a `Frames` over `range(12, 18, 4)`, which yields `12, 16`. The representation stores arithmetic parameters with fixed cardinality and avoids constructing a list of frame numbers. `SupportsIndex` accepts values with the lossless integer conversion protocol. `int(key)` would admit inputs such as a floating value and assign a different meaning to indexing. A valid sequence subscription that lies outside the region raises `IndexError`. A mapping uses `KeyError` to report an absent key. [Range objects](https://docs.python.org/3.15/library/stdtypes.html#ranges) · [Emulating containers](https://docs.python.org/3.15/reference/datamodel.html#emulating-container-types)

Subscription on a class can involve `__class_getitem__` and generic alias creation, while subscription on an instance usually means obtaining a member. A metaclass defining `__getitem__` takes precedence over `__class_getitem__`. `Color["BLUE"]` is member lookup on an enum class. `list[int]` is a runtime generic alias carrying type information. Its presence alone places no constraints on the values accepted by a list instance. [Class subscription](https://docs.python.org/3.15/reference/datamodel.html#class-getitem-versus-getitem)

### Keep the algebra visible

| Operation | Protocol | Contract |
| --- | --- | --- |
| `a + b`, `b + a` | `__add__`, `__radd__` | Unsupported operand types return `NotImplemented` |
| `a += b` | `__iadd__` | State whether it mutates an alias or rebinds |
| `a == b`, `hash(a)` | `__eq__`, `__hash__` | Equal objects must hash equally |
| `bool(a)` | `__bool__`, then `__len__` | Truth denotes a named property of the domain |
| `item in a` | `__contains__` and iteration fallbacks | State equality, lookup cost, and consumption |
| `os.fspath(a)` | `__fspath__` | Supply the platform path encoding boundary |
| `memoryview(a)` | Buffer protocol | State format, shape, writable access, and lifetime |

`NotImplemented` is a singleton used by binary operators to let the interpreter try the other operand's implementation or a fallback. `NotImplementedError` raises immediately. Rich comparison has its own reflection rules, and a right operand whose type is a proper subclass can receive priority. `is` tests identity and matters for singleton sentinels, while `==` can run user code. A dictionary key needs a stable hash while stored. A frozen outer record containing a mutable value still exposes the contained value, and equality or hashing of arrays brings array-specific semantics. [Numeric emulation](https://docs.python.org/3.15/reference/datamodel.html#emulating-numeric-types) · [Hash semantics](https://docs.python.org/3.15/reference/datamodel.html#object.__hash__)

## Descriptors and signature transforms

A **descriptor** is an object installed on a class whose type implements `__get__`, `__set__`, or `__delete__`. A property is a descriptor. A function stored on a class is a non-data descriptor and binds an instance on access. A method obtained from `meter.read` retains its receiver. `staticmethod` returns the underlying object without binding a receiver. `classmethod` binds the actual class through which access occurs. [Descriptor guide](https://docs.python.org/3.15/howto/descriptor.html)

A non-data descriptor supplies `__get__` alone. A data descriptor supplies `__set__` or `__delete__` and gains precedence over instance dictionary entries. A slot is mediated by a member descriptor, with storage in the instance layout instead of its dictionary. The same access syntax can therefore mean a bound method, a cached key, or a fixed-offset field without changing client code.

### Lookup precedence

For ordinary `obj.name` lookup, a data descriptor in the class hierarchy wins over an instance dictionary entry. An instance dictionary entry wins over a non-data descriptor or an ordinary class attribute. When lookup raises `AttributeError`, normal attribute syntax can proceed to `__getattr__`. A data descriptor defines assignment or deletion behavior, even when the implementation simply raises. `property` is a data descriptor. `cached_property` uses non-data descriptor behavior to cache into the instance dictionary. It needs that dictionary, and concurrent first accesses can compute its value more than once. A slots-only record can represent a cache in an explicit slot or keep memoization outside the record. [Descriptor lookup](https://docs.python.org/3.15/howto/descriptor.html#overview-of-descriptor-invocation) · [Cached property](https://docs.python.org/3.15/library/functools.html#functools.cached_property)

`__getattribute__` runs on every ordinary attribute access. Code inside it normally delegates through `super().__getattribute__` or `object.__getattribute__`. Reading `self.name` inside the override can recurse. For tools that inspect declarations without running normal lookup machinery, `inspect.getattr_static` can return the descriptor object itself. Descriptors on classes can have richer behavior than ordinary fields. SQLAlchemy's instrumented attributes can build expressions on class access and interact with instance state on object access. [Python data model for attribute access](https://docs.python.org/3.15/reference/datamodel.html#customizing-attribute-access) · [Static attribute inspection](https://docs.python.org/3.15/library/inspect.html#inspect.getattr_static) · [SQLAlchemy instrumented attributes](https://docs.sqlalchemy.org/en/21/orm/internals.html#sqlalchemy.orm.InstrumentedAttribute)

### Preserve a callable when decorating it

```python
from collections.abc import Callable
from functools import wraps
from time import perf_counter

def timed[**P, T](
    operation: Callable[P, T], /, *, record: Callable[[float], None]
) -> Callable[P, T]:
    @wraps(operation)
    def run(*args: P.args, **kwargs: P.kwargs) -> T:
        start = perf_counter()
        try:
            return operation(*args, **kwargs)
        finally:
            record(perf_counter() - start)

    return run
```

Wrapping a function that accepts `path, /, *, strict` keeps the same call contract for a typed caller. `wraps` supplies metadata and `__wrapped__` for runtime tools. It leaves the wrapper implementation as `*args, **kwargs`. Some tools follow `__wrapped__`, while others need a documented signature or their own integration. The measurement includes a failed call. The recording callback is specified as non-raising because a callback that throws in the `finally` suite could obscure the original failure. To measure an async call, put the `await` inside an async wrapper. Timing a plain callable that creates a coroutine measures its allocation rather than its scheduled operation. [Function wrappers](https://docs.python.org/3.15/library/functools.html#functools.wraps) · [ParamSpec](https://peps.python.org/pep-0612/) · [Coroutines and tasks](https://docs.python.org/3.15/library/asyncio-task.html)

For `@outer(settings)` above `@inner`, Python evaluates decorator expressions top to bottom when executing the definition. It applies the resulting callables inside out, equivalent to binding the final name to `outer(settings)(inner(original))`. This controls whether a registry sees the original callable or the wrapped one. A decorator applied to a generator function runs when the function is defined, and a wrapper called around generator creation still needs to own iteration if its effect should cover consumption. [Function definitions](https://docs.python.org/3.15/reference/compound_stmts.html#function-definitions)

## Class construction and open dispatch

Class declarations execute against a namespace produced by the metaclass, then pass through name binding, subclass hooks, and decorators. Moving a transform across those stages changes the information available to it and the object its consumers observe.

| Mechanism | Event | Use |
| --- | --- | --- |
| `Annotated` metadata | Consumer reads a type | Codec constraints, descriptions, adapters |
| Class decorator | A class statement has built a class | Derive methods or register one explicit declaration |
| `__set_name__` | Class creation names a member | Bind per-field descriptor metadata |
| `__init_subclass__` | A subclass is created | Enforce a family convention or register descendants |
| `__prepare__` | Before class-body execution | Supply a class namespace with special behavior |
| Metaclass `__new__` | After the class body, before class creation finishes | Transform members and control the class object |
| `@dataclass_transform` | Static analysis | Describe generated record behavior to a checker |
| Build-time generation | Packaging or development | Produce inspectable source or stub declarations |

When constructing a class, Python resolves bases and chooses a metaclass compatible with all bases. It prepares the namespace, executes the body, and calls the metaclass to make the class. Normal `type.__new__` invokes `__set_name__` and the appropriate inherited `__init_subclass__`. Class decorators apply afterward. A subclass hook can consume its own class keyword and forward remaining keywords with `super().__init_subclass__(**kwargs)` so multiple cooperating base classes compose. A metaclass implementing `__new__` must preserve the compiler's `__classcell__` when forwarding a namespace to `type.__new__` because zero-argument `super()` needs that cell. Metaclass conflicts signal a disagreement over who controls type creation. [Creating classes](https://docs.python.org/3.15/reference/datamodel.html#customizing-class-creation) · [PEP 487](https://peps.python.org/pep-0487/)

A subclass can consume a class keyword and contribute its implementation to a process-local registry. With `class WebP(Encoder, media_type="image/webp")`, the class object and its declared key are available to `Encoder.__init_subclass__` before decorators apply. Duplicate handling, import discovery, and reload policy belong to the registry. Distribution entry points support discovery independently of which provider modules have executed. An explicit registry value permits different application instances to bind different providers. [PEP 487](https://peps.python.org/pep-0487/) · [Entry points](https://packaging.python.org/en/latest/specifications/entry-points/)

`@dataclass` performs runtime transformation and exposes generated methods. `@dataclass_transform` advertises to typing tools that a decorator, base, or metaclass presents a dataclass-like contract. It leaves actual initialization, field defaults, and runtime validation to the transform implementation. For a published SDK, make runtime inspection, checker-visible signatures, generated documentation, and constructor behavior agree. Code generation can be the smallest solution when a host owns thousands of declarations or a native extension needs a usable stub. [Dataclasses](https://docs.python.org/3.15/library/dataclasses.html) · [Dataclass transforms](https://typing.python.org/en/latest/spec/dataclasses.html)

### Generated signatures and runtime schemas

A library can derive a constructor, keyword contract, and decoder from one annotated declaration. A `@dataclass_transform` on a decorator gives the checker the generated dataclass signature. A runtime builder still must produce it. Using `dataclasses.dataclass(slots=True)` creates a replacement class, because Python cannot bolt instance slots onto an already built class. Register and return that replacement. A registry that captures the original type through an earlier `__init_subclass__` can retain an entirely different class identity. A zero-argument `super()` method closing over an original class and reused by a replacement has the same identity concern. [PEP 681 transform semantics](https://typing.python.org/en/latest/spec/dataclasses.html) · [Slotted dataclasses](https://docs.python.org/3.15/library/dataclasses.html#dataclasses.dataclass)

### Case elimination and open registration

A closed domain union favors adding **operations**. Define another function matching the same cases. Adding a new case sends you back to every exhaustive consumer. An open protocol favors adding **implementations**. A new transport can satisfy an existing consumer without changing the consumer. `functools.singledispatch` provides open runtime dispatch on the type of the first argument, and its registry can support separately declared implementations. If the decision concerns both values, a record's type and a feature flag, express that through a match or a table whose keys state the full decision. `@overload` contributes static signatures and the final concrete function supplies runtime behavior. [Single dispatch](https://docs.python.org/3.15/library/functools.html#functools.singledispatch) · [Typing overload specification](https://typing.python.org/en/latest/spec/overload.html)

## Structural contracts and narrowing

`@runtime_checkable` uses static attribute lookup to perform a coarse membership check on a structural protocol. It freezes the set of member names at protocol creation and leaves signatures and behavior to static analysis and the implementation. The runtime and static domains can therefore differ, including for a proxy that synthesizes members with `__getattr__`. [Protocol specification](https://typing.python.org/en/latest/spec/protocol.html) · [Runtime-checkable protocols](https://docs.python.org/3.15/library/typing.html#typing.runtime_checkable)

A `read_at(offset, size) -> bytes` protocol leaves short-read semantics, offset bounds, and effect ownership to the contract. Returning immutable bytes transfers a retainable result. A context manager offering a borrowed memoryview creates a release interval, and a checker cannot prove the underlying storage remains stable during that interval. The implementation owns release and copying. [Context managers](https://docs.python.org/3.15/library/contextlib.html) · [Buffer protocol](https://docs.python.org/3.15/c-api/buffer.html)

### Narrow inputs and preserve relationships

| Tool | Promise | Example use |
| --- | --- | --- |
| `object` | A value whose operations need proving | Input before runtime narrowing |
| `TypeIs[T]` | A sound partition by a subtype | A predicate dividing both matching and remaining cases |
| `TypeGuard[T]` | A guarantee on the true branch | Narrow an invariant `list[object]` after examining its items |
| `Literal` and overloads | Selected arguments determine result type | Named modes with meaningfully different types |
| `Self` | Return or accept the receiver's concrete type | Constructors and fluent methods preserving subclasses |
| `TypedDict` | Named key shape | Decode dictionaries or publish keyword bundles |
| `Unpack[Options]` | Expose TypedDict keys as keyword parameters | Forward a shared named settings contract |
| `Never` | No possible value | Witness an exhaustive branch |
| `TypeForm[T]` | Type description assignable to T | Runtime schema decoders with typed results |

`TypeIs[T]` narrows both branches and requires a valid subtype of the input. Using it for “an integer greater than zero” is unsound when `T` is `int`, because a false result still leaves integers. `TypeGuard[int]` can express a one-sided conclusion. The checker trusts the predicate's annotation. If a mutable list can change through another alias, checking its elements now gives no guarantee about its contents after an intervening call or await. Snapshot or design around a stable input when the rest of the operation relies on the proof. [Type narrowing specification](https://typing.python.org/en/latest/spec/narrowing.html) · [PEP 742](https://peps.python.org/pep-0742/)

```python
from typing import NotRequired, ReadOnly, TypedDict, Unpack

class ReadOptions(TypedDict, closed=True):
    timeout: float
    verify_size: NotRequired[bool]

class Measurements(TypedDict, extra_items=ReadOnly[float]):
    duration: float

def summarize(**options: Unpack[ReadOptions]) -> tuple[float, bool]:
    return options["timeout"], options.get("verify_size", True)
```

A missing `verify_size` key differs from a present key with value `None`. `ReadOnly` specifies a static restriction on writing a key through a TypedDict view. `closed=True` defines a type without additional keys. An `extra_items` type makes remaining keys predictable when the domain deliberately admits extension. An ordinary Python call can still pass more keywords to the example and runtime behavior follows its body. Put runtime decoding at the entry point when input arrives from outside the typed program. [TypedDict specification](https://typing.python.org/en/latest/spec/typeddict.html) · [Typed keyword arguments](https://typing.python.org/en/latest/spec/callables.html#unpack-for-keyword-arguments)

### Annotation evaluation lifecycle

In 3.14 and later, ordinary annotations are deferred. `annotationlib.get_annotations` can request values, unresolved forward references, or strings. `typing.get_type_hints(..., include_extras=True)` asks for a typing-oriented interpretation while preserving metadata such as `Annotated`. The older future import uses stringized annotations. A class being built can be annotated with its own name before that name is bound at module level. An eager schema collector invoked while the class is being decorated can encounter the unresolved name even on a runtime with deferred annotations. A framework can collect declarations as forward references, then resolve once the graph of classes has been built.

```python
from annotationlib import Format, get_annotations

def follow(node: Node) -> Node:
    return node.next

pending = get_annotations(follow, format=Format.FORWARDREF)

class Node:
    def __init__(self, next: Node, /) -> None:
        self.next = next

resolved = get_annotations(follow, format=Format.VALUE)
```

`pending` contains forward references and `resolved` contains runtime class objects. Accessing annotations of arbitrary objects can execute code. Documentation generators, schema processors, and IDE integrations have different needs, so select a format and trust model for the operation they perform. A type alias created with `type` is also a runtime object with a lazily evaluated value. Passing an alias such as `type Token = int | str` as the second argument to `isinstance` fails. A supported runtime union written directly as `int | str` works for that check, while subscripted generics have their own runtime limitations. [Annotation introspection](https://docs.python.org/3.15/library/annotationlib.html) · [Type aliases](https://docs.python.org/3.15/reference/simple_stmts.html#the-type-statement) · [Runtime union checks](https://docs.python.org/3.15/library/stdtypes.html#types-union)

## Domain sums and wire derivation

A case family separates its representation, wire discrimination, and operation algebra. A tagged decoding boundary can resolve those distinctions from one declaration and leave the planner pure. Publish stable wire tags when a type's source name can change independently of the interchange model.

```python
from dataclasses import dataclass
from typing import Annotated, assert_never, final

import msgspec

type Frame = Annotated[int, msgspec.Meta(ge=0)]

@final
class Local(msgspec.Struct, frozen=True, kw_only=True, tag="local", tag_field="kind"):
    frame: Frame

@final
class Remote(msgspec.Struct, frozen=True, kw_only=True, tag="remote", tag_field="kind"):
    frame: Frame
    queue: str

type Request = Local | Remote

@dataclass(frozen=True, slots=True)
class Render:
    frame: int

@dataclass(frozen=True, slots=True)
class Enqueue:
    queue: str
    frame: int

type Operation = Render | Enqueue

def plan(request: Request, /) -> Operation:
    match request:
        case Local(frame=frame):
            return Render(frame)
        case Remote(frame=frame, queue=queue):
            return Enqueue(queue, frame)
        case _ as remaining:
            assert_never(remaining)

decoder = msgspec.json.Decoder(Request)
operation = plan(decoder.decode(b'{"kind":"remote","frame":0,"queue":"preview"}'))
```

The decoder chooses `Remote` and reads the nonnegative frame number `0` and queue `preview`. The planner produces `Enqueue("preview", 0)`. An unknown tag fails in the decoder and a new union case asks the checker to revisit the planner. `assert_never` also raises if reached at runtime. It can be omitted when the configured checker already requires exhaustive matches. `final` asks a checker to reject inheritance and does not seal the runtime class. Explicit tag literals keep a public wire value stable across source renames. A private format free to evolve can derive the tag from the declaration. [msgspec tagged unions](https://msgspec.dev/structs#tagged-unions) · [msgspec constraints](https://msgspec.dev/constraints) · [Exhaustiveness reasoning](https://typing.python.org/en/latest/guides/unreachable.html)

`msgspec.Struct` constructors trust the values supplied to them. Decode or convert at the boundary to enforce declared field constraints. Cross-field invariants, for example a range whose starting frame must precede its end, can belong to a domain constructor or a record's post-initialization hook when every construction path must enforce them. Modeling a fallible constructor through a named outcome gives callers a structured rejection case. Use `copy.replace` or the record package's replacement operation for field changes. An enclosing record can be frozen while its children remain mutable. [Structs](https://msgspec.dev/structs) · [Copy and replacement](https://docs.python.org/3.15/library/copy.html)

### Distinguish omission, empty, and refusal

```python
OMITTED = sentinel("OMITTED")

def apply_label(
    previous: str | None, submitted: str | None | OMITTED, /
) -> str | None:
    return previous if submitted is OMITTED else submitted
```

On Python 3.15, `sentinel()` creates a distinct value with a meaningful representation. PEP 661 uses the sentinel symbol itself as a singleton type. Bind it once at a module name. Passing `OMITTED` keeps the prior label, `None` clears it, and `""` sets an empty label. Each intent is observable. Omission in serialized input still needs a representation or codec support, for example a missing key distinguished from JSON `null`. If a caller always receives the pair together, publish one record instead of two optional fields. [Sentinel specification](https://peps.python.org/pep-0661/)

Pattern matching keeps the case and its extraction together. A bare name in a pattern captures, so matching a named constant uses a dotted value such as `Status.COMPLETE`, or a guard involving identity. A class pattern matches through `isinstance` semantics and reads attributes, which can trigger descriptors. Positional fields rely on `__match_args__`. Keyword patterns decouple extraction from declaration order. Sequence patterns permit starred extraction, with the rest becoming a list, and exclude string-like objects such as `str` and `bytes`. Mapping patterns can match selected keys in a larger mapping. A guard executes only after structural matching and does not make a case exhaustive in general. [Structural pattern matching reference](https://docs.python.org/3.15/reference/compound_stmts.html#the-match-statement)

### Model identity and order as choices

A file path and a render ID can both be strings but serve different purposes. `NewType` gives a static nominal distinction at no extra wrapper allocation. Use a frozen `FrameKey` record when equality, decomposition, serialization, or construction rules belong to that value at runtime. Make ordering explicit. A workflow may sort by scheduled time and then by submission sequence, while two jobs remain distinct even if those values agree. Dataclass ordering derives lexicographic field order and can accidentally publish an incidental declaration order as a domain rule. For sorting under a caller-selected policy, a `key` function represents the projection.

Python 3.15's `frozendict` is a shallow immutable mapping, while `MappingProxyType` is a read-only live view of another mapping. Snapshot sharing and persistent updates have distinct allocation and identity contracts. [PEP 814](https://peps.python.org/pep-0814/) · [Mapping proxy](https://docs.python.org/3.15/library/types.html#types.MappingProxyType) · [Python immutables implementation](https://github.com/MagicStack/immutables)

## Folds, scans, and dependency relations

A structural traversal chooses which information remains observable. A fold eliminates structure into an algebra, a scan retains successive states, and a short-circuiting consumer stops advancing the source. Replacing an explicit accumulator with callback syntax preserves the original work and cost unless the new operation makes a different traversal possible.

### Adjacent state changes

```python
from collections.abc import Iterable, Iterator
from itertools import accumulate, pairwise

def threshold_crossings(
    readings: Iterable[int], threshold: int, /
) -> Iterator[int]:
    totals = accumulate(readings, initial=0)
    return (
        position
        for position, (before, after) in enumerate(pairwise(totals), start=1)
        if before < threshold <= after
    )
```

For `[3, 5, -2, 4]` and threshold `7`, `accumulate` emits `0, 3, 8, 6, 10`. `pairwise` supplies adjacent states and the predicate emits positions `2` and `4`. A caller using `next(threshold_crossings(readings, 7), None)` consumes just enough source to produce `2`. A caller asking for `tuple(...)` consumes the whole source and stores the matches. A reduction to the final total would discard the crossings. A list of all prefix totals would make an unnecessary intermediate when only adjacent states matter. [Iterator algebra](https://docs.python.org/3.15/library/itertools.html)

Numerical choice changes semantic guarantees. `sum` is a standard reduction and can use algorithmic improvements for built-in number types. `math.fsum` tracks partial sums to improve floating-point accuracy. Sequential left folds, tree reductions, and reordered parallel reductions can yield different results with floating-point addition. An associative combination is what enables regrouping mathematically. Specify stability, rounding, reduction order, and accumulator dtype when the result feeds a scientific or financial model. [Built-in sum](https://docs.python.org/3.15/library/functions.html#sum) · [Accurate float summation](https://docs.python.org/3.15/library/math.html#math.fsum)

### Dependency graphs and readiness

If jobs declare prerequisites, a sequence of special-case “render first” branches encodes a hidden directed graph. Pass the predecessor relation to `graphlib.TopologicalSorter`. A serial plan can read its static order. A parallel scheduler can publish a ready group, wait for actual completion, and call `done` only for predecessors that succeeded under the domain's rule. Independent nodes can have multiple valid orders. A caller requiring replayable output has to choose a stable tie-break explicitly. A cycle is a different outcome from an empty graph. [TopologicalSorter](https://docs.python.org/3.15/library/graphlib.html)

```python
from graphlib import TopologicalSorter

dependencies = {
    "compose": {"preview", "caption"},
    "preview": {"read"},
    "caption": {"read"},
    "read": set(),
}

sorter = TopologicalSorter(dependencies)
sorter.prepare()
first_ready = sorter.get_ready()
sorter.done(*first_ready)
next_ready = tuple(sorted(sorter.get_ready()))
```

`read` is the first ready node. When it finishes, `next_ready` contains `caption` and `preview`. `compose` can run only after both are done. The ready relation is an algorithm over the input. The scheduler separately owns worker limits, deadlines, cancellation, and output ordering. For recursive trees, ask for a **catamorphism**, commonly exposed as a tree fold. Each parent receives its own value and the already computed child answers. For a DAG, specify whether identity shares a child's computation and what memory budget applies to memoization. CPython has a recursion limit and Python functions receive no tail-call elimination. Use a worklist for unbounded depth. [Python recursion limits](https://docs.python.org/3.15/library/sys.html#sys.getrecursionlimit)

## Generator pipelines and transducers

An **iterable** can produce an iterator. An **iterator** advances on `next` and is exhausted after its source ends. A generator call produces an iterator backed by a suspended function. A generator expression evaluates its leftmost iterable expression and creates that iterator immediately. Later stages remain suspended. A parameter typed `Iterable[T]` can receive an iterator, so callers cannot assume replay. A `Collection[T]` supplies sizing and containment along with iteration. If replay is part of a contract, describe a snapshot or take an iterator factory. [Generator expressions](https://docs.python.org/3.15/reference/expressions.html#generator-expressions) · [Collections ABCs](https://docs.python.org/3.15/library/collections.abc.html)

```python
from collections.abc import Iterable, Iterator
from itertools import chain, islice

def labels(rows: Iterable[str], /) -> Iterator[str]:
    return (
        label
        for row in rows
        for part in row.split(",")
        if (label := part.strip())
    )

rows = [" shadow, midtone", "", "highlight, paper"]
first_three = tuple(islice(labels(rows), 3))

chunks = (row.split(",") for row in rows)
flattened = chain.from_iterable(chunks)
```

The first terminal read yields `shadow`, `midtone`, and `highlight`. It advances the source through the row containing `highlight`, and that row's `split` already made both chunks. Pull laziness at one boundary says nothing about work within a row. `chain.from_iterable` pulls each group as needed. In contrast, `chain(*chunks)` expands the argument list first and can perform the outer traversal before iteration starts. Repeated tuple concatenation in a fold copies an increasing prefix and can go quadratic. A single comprehension followed by freezing, or a locally owned list builder, preserves linear accumulation. [Iterator algebra](https://docs.python.org/3.15/library/itertools.html#itertools.chain)

```python
groups = (("a", "b"), (), ("c",))
eager = [*group for group in groups]
lazy = (*group for group in groups)
defaults = ({"count": 3}, {"enabled": True}, {"count": 0})
merged = {**layer for layer in defaults}
```

Python 3.15 comprehension unpacking makes flat map explicit. The list gives `["a", "b", "c"]`, and the generator yields the same sequence. The mapping result gives count `0` because later keys win. In a 3.13 host, express the list with `[item for group in groups for item in group]`, or use `chain.from_iterable`. A starred expression as a call argument obeys different rules from a starred comprehension element. [PEP 798](https://peps.python.org/pep-0798/)

### Generator suspension and delegation

```python
from collections.abc import Generator, Iterable

def chunks(rows: Iterable[bytes], /) -> Generator[bytes, None, int]:
    count = 0
    for row in rows:
        count += len(row)
        yield row
    return count

def report_rows(rows: Iterable[bytes], /) -> Generator[bytes, None, int]:
    count = yield from chunks(rows)
    return count
```

For `[b"abc", b"de"]`, `report_rows` yields two buffers and its completion carries integer `5`. A normal `for` observes only the buffers. `yield from` delegates yielded values, sending and throwing when supported, and can read the subgenerator's returned value. The type parameters of `Generator[Yield, Send, Return]) name those three channels. The send type is contravariant. `yield from` belongs to synchronous generators. Async generators yield values via `async for` and use `aclose` for explicit early finalization. [Yield expressions](https://docs.python.org/3.15/reference/expressions.html#yield-expressions) · [PEP 380 delegation](https://peps.python.org/pep-0380/) · [Async generator finalization](https://docs.python.org/3.15/library/contextlib.html#contextlib.aclosing)

For a generator with an open resource in its frame, early termination matters. If a caller reads one line and forgets the generator, cleanup timing can depend on references and interpreter behavior. Put ownership outside the iterator by accepting an already open source inside a context, or give the caller a context manager that guarantees close on exit. `itertools.tee` buffers items until lagging consumers catch up. `groupby` supplies adjacent runs whose groups share one input cursor. `sorted` needs its input before it can produce the first value. Pipeline cost includes every buffer and consumer, including the terminal operation. [Context managers](https://docs.python.org/3.15/library/contextlib.html) · [Iterator buffering](https://docs.python.org/3.15/library/itertools.html#itertools.tee)

### Transducers move transformations into the sink

A pull pipeline composes operations that take and return iterables. A **transducer** composes operations that transform a reducing step. A reducing step takes an accumulated state and an item, then returns the next state. A mapping transducer applies its projection before forwarding one item to the downstream reducer. A filtering transducer forwards zero or one item. The same composition can drive a numeric reduction or a collection builder using a different reducing step.

```python
from collections.abc import Callable
from functools import reduce

type Step[S, A] = Callable[[S, A], S]

def mapping[S, A, B](project: Callable[[A], B], sink: Step[S, B], /) -> Step[S, A]:
    return lambda state, item: sink(state, project(item))

def selecting[S, A](keep: Callable[[A], bool], sink: Step[S, A], /) -> Step[S, A]:
    return lambda state, item: sink(state, item) if keep(item) else state

def add(state: int, item: int, /) -> int:
    return state + item

def square(item: int, /) -> int:
    return item * item

def positive(item: int, /) -> bool:
    return item > 0

total = reduce(selecting(positive, mapping(square, add)), (-2, 0, 3, 4), 0)
```

The reducing step ignores `-2, 0`, squares `3, 4`, and reaches `25`. Filtering outside mapping applies the predicate before projection. Reverse the order and `-2` produces a positive square. The implementation is a minimal step transformation. A full transducer protocol can carry completion and early termination, needed for a partially filled partition and for take-first stopping. `functools.reduce` calls across the whole input and does not provide a reduced-state signal to short-circuit. Python callback overhead can dominate a fused data flow, and a generator expression with `sum` often states a single sink more directly. Use a transducer when transformations genuinely need to be independent of source and sink, with a stated completion protocol. [Clojure transducer reference](https://clojure.org/reference/transducers) · [Python reduce](https://docs.python.org/3.15/library/functools.html#functools.reduce)

## Result algebra and effect interpretation

A pipeline over `Result[T, E]` distinguishes a pure projection `T → U`, a dependent fallible operation `T → Result[U, F]`, and an error translation `E → F`. Independent validation has different algebra. It may need an error combination operation and a stable order even when individual values fail. Python exceptions unwind intervening frames, including context managers, while a result stays an ordinary value until code interprets it.

```python
from collections.abc import Mapping
from dataclasses import dataclass
from functools import partial

from expression import Error, Ok, Result, effect

@dataclass(frozen=True, slots=True)
class Unavailable:
    queue: str

@dataclass(frozen=True, slots=True)
class QuotaExceeded:
    available: int
    required: int

type Rejection = Unavailable | QuotaExceeded

def allowance(limits: Mapping[str, int], queue: str, /) -> Result[int, Unavailable]:
    match limits.get(queue):
        case None:
            return Error(Unavailable(queue))
        case available:
            return Ok(available)

def remaining(required: int, available: int, /) -> Result[int, QuotaExceeded]:
    return (
        Ok(available - required)
        if required <= available
        else Error(QuotaExceeded(available, required))
    )

def reserve(
    limits: Mapping[str, int], queue: str, frames: int, /
) -> Result[int, Rejection]:
    return allowance(limits, queue).bind(partial(remaining, frames))

@effect.result[int, Rejection]()
def reserve_twice(
    limits: Mapping[str, int], queue: str, first: int, second: int, /
):
    available = yield from allowance(limits, queue)
    after_first = yield from remaining(first, available)
    return (yield from remaining(second, after_first))
```

With a `preview` allowance of 10, the request for 7 followed by 5 returns `Error(QuotaExceeded(3, 5))`. A missing queue returns `Unavailable` without computing either debit. A successful evaluation returns a new allowance. The effect builder interprets the generator's send, yield, completion, and error channel, and is part of Expression 7.0.0. The effect interpreter is selected by the library decorator. To commit the debit under concurrence, pass the pure decision into a store's transaction, atomic compare-and-swap, or serialized actor. A prior read and a subsequent write outside that boundary can grant the same capacity twice. [Expression 7.0.0 result builder](https://github.com/dbrattli/Expression/blob/v7.0.0/expression/effect/result.py) · [Expression result cases](https://github.com/dbrattli/Expression/blob/v7.0.0/expression/core/result.py)

| Mechanism | Law or boundary |
| --- | --- |
| `map` | Preserve the case and apply a total projection to success |
| `bind` | Apply a dependent fallible continuation and flatten its result |
| `map_error` | Translate one error vocabulary into another |
| `sequence` | Rearrange a collection of outcomes into an outcome of collected values |
| `traverse` | Combine mapping and sequencing while specifying evaluation order |
| Applicative accumulation | Evaluate independent fields and combine their failures |
| `Result[Option[T], E]` | Preserve absence as a successful observation |
| `ExceptionGroup.split` | Partition failures while preserving nested group structure |
| `except*` | Handle matching leaves and propagate an unhandled remainder |
| `raise ... from ...` | Translate an exception while preserving explicit cause |
| `BaseException.add_note` | Associate diagnostic text with failure without wrapping its type |
| Idempotency key | Identify repeat submissions at the operation's owning boundary |
| Compensation | Apply a domain reversal for an already committed external effect |

A read can return `Ok(None)` when the resource is absent, `Ok(value)` when it was found, and `Error(Unreadable(...))` when the observation failed. Converting all three to `None` erases the reason a caller needs to decide whether to retry. An aggregate parser can collect multiple independent field errors, but a frame list may depend on the project being decoded first. Model that dependency with bind and accumulate within the stages that actually commute. Translate only exceptions whose meaning belongs to the boundary. Broad `except Exception` can flatten implementation failures into misleading domain outcomes. [PEP 654](https://peps.python.org/pep-0654/) · [PEP 678](https://peps.python.org/pep-0678/)

### Resource acquisition and unwinding

`contextlib.ExitStack` owns a dynamic set of release operations and unwinds in reverse order. `AsyncExitStack` can combine sync and async acquisitions. Transfer ownership with `pop_all` only after each required acquisition succeeds. A generator context manager's single `yield` separates acquisition from cleanup. An exception from its body is thrown back at the yield point, and catching it without re-raising can suppress it. Async resource cleanup can require bounded shielding if it awaits in a scope where cancellation is active. [Context management utilities](https://docs.python.org/3.15/library/contextlib.html) · [AnyIO cancellation and shielding](https://anyio.readthedocs.io/en/stable/cancellation.html)

## Structured concurrency and backpressure

Structured concurrency gives child tasks a lexical owner. A child failure in an `asyncio.TaskGroup` cancels siblings and joins them before propagating an exception group. A normal exit joins children too. Expected per-item rejections belong in values if one rejection should leave sibling work running. Await order, completion order, submission order, and retirement order are independent API choices. Gathering all tasks inside a group can still hold unbounded work if all input is scheduled up front. [Task groups](https://docs.python.org/3.15/library/asyncio-task.html#task-groups)

A fixed-size worker pool has one producer and a fixed number of workers. A bounded stream regulates how far input consumption gets ahead. Each worker owns its receive handle. The result dictionary retains completed values by index and is sorted only after the group joins.

```python
from collections.abc import Awaitable, Callable, Iterable
from anyio import create_memory_object_stream, create_task_group, fail_after

async def ordered_map[A, B](
    source: Iterable[A],
    project: Callable[[A], Awaitable[B]],
    /,
    *,
    workers: int,
    buffer: int,
    seconds: float,
) -> tuple[B, ...]:
    sender, receiver = create_memory_object_stream[tuple[int, A]](buffer)
    results: dict[int, B] = {}

    async def produce() -> None:
        async with sender:
            for entry in enumerate(source):
                await sender.send(entry)

    async def consume() -> None:
        async with receiver.clone() as inbox:
            async for index, value in inbox:
                results[index] = await project(value)

    with fail_after(seconds):
        async with receiver, create_task_group() as group:
            for _ in range(workers):
                group.start_soon(consume)
            group.start_soon(produce)

    return tuple(results[index] for index in range(len(results)))
```

This contract takes a positive worker count and an in-memory finite source that can advance cheaply. For source `(A, B, C)` with two workers and one buffered slot, the producer can fill two active operations and one queued job. It may also hold one item at a pending send. Fast `B` can finish first, while output remains in input order. If input raises or a worker fails, the group owns cancellation. Values already written by an external side effect can survive that cancellation, so a caller needing atomicity still supplies a transaction or an idempotent operation. If ordered streaming replaces tuple output, bound the **reorder window** separately. A slow first item can keep every subsequent result buffered even with a bounded job queue. [AnyIO streams](https://anyio.readthedocs.io/en/stable/streams.html) · [AnyIO tasks](https://anyio.readthedocs.io/en/stable/tasks.html)

| Mechanism | Ownership or scheduling constraint |
| --- | --- |
| Coroutine object | Suspended execution produced by calling an async function |
| Task | Scheduler-owned execution of a coroutine with cancellation state |
| Future | Promise completed by a producer that can differ from the waiting task |
| Cancellation checkpoint | A potential suspension or delivery point, subject to runtime policy |
| AnyIO cancel scope | Cancellation applies throughout a lexical scope |
| `asyncio.timeout_at` | Deadline on the event loop's monotonic clock |
| `TaskGroup.start` | AnyIO readiness handshake with `task_status.started()` |
| `create_memory_object_stream(0)` | Rendezvous with a receiver and no buffered capacity |
| `CapacityLimiter` | Bound simultaneous borrowers, independent of queued task count |
| `ContextVar` | Task context binding with explicit propagation semantics |
| `Task.cancelling()` | Number of pending cancellation requests in asyncio |
| `shield` | Separate a protected operation from cancellation of its waiter |
| `asyncio.eager_task_factory` | Execute a coroutine synchronously until its first blocking point |
| `asyncio.capture_call_graph` | Inspect async await relationships exposed by the runtime |
| `asyncio.Runner(eager_tasks=...)` | Alpha 3.16 execution setting that changes startup ordering |

Asyncio cancellation usually injects `CancelledError` once per request when the task can receive it. AnyIO's level cancellation can raise at each checkpoint while the scope remains cancelled. A broad retry loop that catches cancellation can spin or prevent task-group teardown. Cancellation of an awaiting task and interruption of the blocking operation behind it are separate events. A worker thread that started a blocking native function can continue beyond cancellation of the awaiter. AnyIO's `to_thread.run_sync` makes that choice explicit through `abandon_on_cancel`. A child process can support stronger termination boundaries, with explicit process cleanup and result semantics. [AnyIO cancellation semantics](https://anyio.readthedocs.io/en/stable/cancellation.html) · [AnyIO worker threads](https://anyio.readthedocs.io/en/stable/threads.html) · [Asyncio eager scheduling](https://docs.python.org/3.15/library/asyncio-task.html#eager-task-factory)

Task-local context propagates a binding, while an object inside that binding may still be shared. For request instrumentation, store immutable request identity and use token-based restoration, including the 3.14 context-manager form `with variable.set(value):`. A mutable dictionary stored as a `ContextVar` value needs its own ownership rule. `asyncio.to_thread` propagates the current context into the worker. It does not make changes to worker bindings visible back to the parent. [Context variables](https://docs.python.org/3.15/library/contextvars.html) · [Asyncio thread offloading](https://docs.python.org/3.15/library/asyncio-task.html#asyncio.to_thread)

## Threading and isolation

A CPython virtual machine, interpreter state, OS thread, and process are separate units. Use the one that owns the difference you need. An event loop overlaps waiting. Native vectorized work can release the GIL and already run in parallel on an ordinary build. A free-threaded build can run Python work in shared-address-space threads without a process-wide interpreter lock. Subinterpreters isolate their Python runtime state within one process. Processes isolate address spaces and typically require serialization or explicit shared memory. [Free threading](https://docs.python.org/3.15/howto/free-threading-python.html) · [Multiple interpreters](https://docs.python.org/3.15/library/concurrent.interpreters.html) · [Executors](https://docs.python.org/3.15/library/concurrent.futures.html)

| Execution model | Communication | Cost or invariant |
| --- | --- | --- |
| Async task group | Shared event-loop objects | Cooperative checkpoints and one join scope |
| `ThreadPoolExecutor` | Shared references | Protect shared invariants, and account for GIL state |
| `InterpreterPoolExecutor` | Serialized calls and results | Isolated imports and interpreter-compatible extensions |
| `ProcessPoolExecutor` | Pickle or explicit shared memory | Address space boundary, start method, importable callables |
| `concurrent.interpreters.create_queue` | Runtime-supported shareable objects | Separate capacity and sharing semantics |
| `multiprocessing.shared_memory` | Explicit shared bytes | One owner for release and unlink, explicit layout |
| `Executor.map(buffersize=...)` | Bounded outstanding ordered results | Slow early results impose head-of-line blocking |
| `as_completed` | Completion-ordered futures | Submission still needs an independent bound |

Free threading was experimental in 3.13 and became officially supported as an optional build in 3.14 under PEP 779. CPython 3.15 exposes the capability as `sys.abi_info.free_threaded`. On a running CPython, `sysconfig.get_config_var("Py_GIL_DISABLED")` identifies the build capability and `sys._is_gil_enabled()` reports the current GIL state. A free-threaded build may run with the GIL enabled, including after importing a C extension that does not declare free-threading support. CPython provides `-X gil=0` and `PYTHON_GIL=0` for a build that supports free threading. Setting them does not make an arbitrary native module's global state safe for parallel access. [PEP 779](https://peps.python.org/pep-0779/) · [Runtime and build detection](https://docs.python.org/3.15/howto/free-threading-python.html#identifying-free-threaded-python)

The interpreter uses internal synchronization on containers to maintain implementation invariants. The application owns compound operations. `cache.setdefault(key, build(key))` evaluates `build(key)` before the method call, even when an existing value wins. `if key not in cache: cache[key] = ...` is a check-then-act sequence in both build modes. If exactly one expensive computation should occur per key, publish a promise per key under a short lock and let the producer compute outside it, with completion and failure delivered to every waiter. Cache methods can be thread-safe while individual function calls still execute more than once. [Free-threaded thread safety](https://docs.python.org/3.15/howto/free-threading-python.html#thread-safety) · [Caching and concurrent misses](https://docs.python.org/3.15/library/functools.html#functools.lru_cache)

PEP 703 combines biased reference counting with other changes, including deferred reference accounting and concurrent-safe object access. In biased counting, an owning thread can update thread-local counts while shared references use atomic paths. Some objects are immortalized, and free-threaded container or allocation strategies change memory use. A refcount observed during debugging has implementation meaning. It conveys neither exclusive ownership nor a usable inter-thread synchronization condition. Separate **thread-safe**, **free-threading compatible**, **subinterpreter compatible**, and **reentrant** as four contracts. A C extension can publish per-interpreter module state and still race inside one interpreter. It can protect its own state from threads and still keep process-global data that defeats subinterpreter isolation. [PEP 703](https://peps.python.org/pep-0703/) · [Extension module isolation](https://docs.python.org/3.15/howto/isolating-extensions.html)

Platforms matter. `fork` duplicates a process with only its calling thread continuing in the child, while inherited locks may reflect state from vanished threads. `spawn` starts a fresh interpreter and imports code. `forkserver` delegates process creation to a server. In Python 3.14, `fork` ceased to be the default start method on any platform. Ask the application to supply a multiprocessing context when it owns the choice. For short jobs, the serialized call and immutable data copies can cost more than useful computation. Batch by data locality and arithmetic intensity. [Multiprocessing start methods](https://docs.python.org/3.15/library/multiprocessing.html#contexts-and-start-methods)

## Compiler and execution machinery

CPython's PEG grammar produces an AST. Symbol-table construction classifies lexical bindings, then the compiler lowers to instructions, builds and optimizes a control-flow graph, and assembles code objects with position and exception metadata. Those code objects execute in frames. Runtime compilation and specialization use the observed operand types and execution paths, independently of static type hints. A checker can prove the return type while the interpreter still observes dynamic operands at runtime. [CPython compiler internals](https://devguide.python.org/internals/compiler/) · [CPython 3.16a3 compiler source](https://github.com/python/cpython/blob/v3.16.0a3/Python/compile.c)

| Construct | Mechanism |
| --- | --- |
| PEG cut `~` | Commit to a grammar alternative after enough input identifies it |
| Soft keyword | Parser recognizes the token in a selected grammatical position |
| `ast.parse(feature_version=...)` | Best-effort older grammar parsing with the current parser |
| `ast.PyCF_OPTIMIZED_AST` | Obtain AST subject to the requested compiler optimization level |
| `ast.NodeTransformer` | Replace visited nodes and preserve required source positions |
| `ast.copy_location` | Preserve attribution when rewriting an expression |
| `ast.fix_missing_locations` | Fill missing locations before compiling constructed nodes |
| `symtable.symtable` | Inspect lexical classifications independent of runtime bindings |
| Cell variable | Local binding captured by a nested scope |
| Free variable | Binding resolved through an enclosing lexical scope |
| Annotation scope | Scope rules governing type parameters and deferred type expressions |
| `co_positions()` | Source spans associated with bytecode instructions |
| `co_lines()` | Bytecode ranges associated with source lines |
| `frame.f_locals` | 3.13+ optimized-scope proxy with write-through semantics |
| `locals()` in optimized scopes | Snapshot of bindings on each call in 3.13+ |
| Adaptive specialization | Cache a guarded fast path after runtime observation |
| Quickening | Replace generic instructions with faster runtime forms |
| Deoptimization | Fall back when a speculative condition ceases to hold |
| Inline cache | Instruction-associated storage for counters and lookup information |
| Superinstruction | Combined instruction reducing dispatch overhead |
| Micro-op trace | Lowered sequence used by tier-two execution and the JIT |
| Copy-and-patch | Compose native code from stencils with patched operands and targets |
| Tail-call interpreter | Dispatch handlers through C tail calls |
| `vectorcall` | Pass arguments in a vector with separate keyword names |
| `sys.monitoring.set_local_events` | Enable execution events for selected code objects |

The distinction between a **lexical scope** and a separately executed code object matters. In CPython 3.12+, list, set and dict comprehensions inline into their surrounding code. The compiler saves, shadows, and restores the iteration variable, including across exceptions. A generator expression still needs resumable execution. In 3.16, the symbol table explicitly reports `INLINED_COMPREHENSION` as a lexical scope without a new compilation unit. Static tools can use that structure instead of inferring scope from the presence of a nested code object. [PEP 709](https://peps.python.org/pep-0709/) · [3.16 symbol-table changes](https://docs.python.org/3.16/whatsnew/3.16.html#symtable)

```python
from dis import get_instructions

def samples(counts: tuple[int, ...], /) -> list[int]:
    return [sample + 1 for sample in counts]

def specialized() -> tuple[str, ...]:
    for _ in range(40):
        samples((1, 2, 3))
    return tuple(instruction.opname for instruction in get_instructions(samples, adaptive=True))
```

Representative 3.15 forms include `LOAD_FAST_AND_CLEAR` around the comprehension scope, `FOR_ITER_TUPLE` for the tuple, specialized integer addition through `BINARY_OP_ADD_INT`, and an exception-table handler that restores the old binding. Exact adaptive opcodes vary by build and execution history. Changing the workload to heterogeneous operands can reduce specialization opportunities. A tracer requiring opcode sequences to match a fixed listing is coupled to CPython internals and may also perturb the execution it measures. [Disassembly API](https://docs.python.org/3.15/library/dis.html) · [3.15.3 instruction definitions](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c) · [PEP 659](https://peps.python.org/pep-0659/)

`vectorcall` reduces calling overhead by passing an array of object pointers and keyword names, avoiding mandatory creation of a positional tuple and keyword dictionary. Descriptor fast paths can pass an explicit receiver without allocating a bound method for the immediate call. Capturing the method as a value still has its own binding and lifetime contract. `LOAD_ATTR` specialization can depend on type or dictionary version tags, so replacing class attributes or shared module bindings can invalidate cached assumptions. [Call protocol](https://docs.python.org/3.15/c-api/call.html) · [PEP 590](https://peps.python.org/pep-0590/)

### Dispatch, specialization, and native code

The tier-one specializing interpreter, the optional tail-call-dispatch build, and the experimental JIT solve different problems. The tail-call build changes C interpreter dispatch and leaves Python recursion semantics intact. Configure it with `--with-tail-call-interp` where the compiler and target support it. In 3.15 the experimental JIT adds actual execution tracing, broader trace coverage, basic register allocation, and LLVM 21 stencil generation at build time. A compatible CPython source build can select `--enable-experimental-jit=yes` or `--enable-experimental-jit=yes-off`. The latter enables the JIT only with runtime opt-in. `sys._jit.is_available()`, `.is_enabled()`, and `.is_active()` distinguish the build, process policy, and current frame execution. Reading `.is_active()` on a hot path can change the program the optimizer sees. [3.15 JIT changes](https://docs.python.org/3.15/whatsnew/3.15.html#upgraded-experimental-jit-compiler) · [JIT build documentation](https://github.com/python/cpython/blob/v3.15.3/Tools/jit/README.md) · [JIT runtime API](https://docs.python.org/3.15/library/sys.html#sys._jit)

3.15's `profiling.sampling` captures stack samples. `profiling.tracing` records calls deterministically. `sys.monitoring` can instrument a code object around selected events, such as `PY_START`, `PY_RESUME`, `PY_YIELD`, `PY_RETURN`, and two branch directions. Distinguish time awaiting a dependency, runnable time, native work outside Python frames, and Python execution. A wall-clock profile and a CPU profile can both correctly rank different functions first. [Profiling in 3.15](https://docs.python.org/3.15/library/profiling.html) · [Monitoring events](https://docs.python.org/3.15/library/sys.monitoring.html)

## Representation and buffer cost

Reference counting and cyclic collection answer different questions. A suspended generator frame can keep a large source alive without a cycle. An exception's traceback can retain the frame, locals, and buffers. A cache can keep an entire argument graph through its key. A memoryview can keep an exporter alive while describing a tiny offset region. Releasing a Python reference, freeing an allocation, and returning resident pages to the OS are three separate events.

| Mechanism | Consequence |
| --- | --- |
| `__slots__` | Layout-backed fields, inherited dictionary or weakref support can still be present |
| `weakref_slot=True` | Allow weak references on a slots dataclass without a dictionary |
| `weakref.WeakMethod` | Track a bound method's owner independently of a temporary method object |
| `weakref.finalize` | Follow object lifetime without holding a bound callback that retains the object |
| Cyclic GC tracking | Discover unreachable object cycles beyond refcount decrements |
| `gc.freeze` | Move tracked objects to a permanent generation, relevant to fork copy-on-write behavior |
| `tracemalloc` | Attribute traced allocations to Python frames, with snapshot comparisons |
| `sys.getsizeof` | Shallow per-object size, not transitive graph size or native footprint |
| Buffer exporter | Owns bytes plus metadata and permits compatible consumer views |
| `Py_buffer` | Base pointer with length, format, item size, shape, strides and indirection |
| PEP 688 | Python-level `__buffer__` and `__release_buffer__` hooks |
| Strided view | Offset and stride describe logical order without copying data |
| Contiguity | Native consumer's expected memory order and stride constraints |
| `bytearray.take_bytes` | 3.15 consumption operation producing immutable bytes |
| `numpy.frombuffer` | Zero-copy numeric interpretation when the exporter permits it |
| NumPy advanced indexing | Produces a copy of selected elements |
| NumPy basic slicing | Returns an array view |
| DLPack | Device-aware tensor interchange with its own ownership conventions |
| Arrow C Data Interface | Exchange columnar buffers and metadata using release callbacks |

`sys.getsizeof(small_view)` measures the view object. A twenty-byte slice of a multi-gigabyte allocation could keep all backing storage alive. A read-only view prohibits writes through that view, while another alias can still write. A writable NumPy view can target noncontiguous or overlapping regions depending on its strides. Specify lifetime and mutation at the owning API. For unbounded input, a copy of the small retained result can cost less memory than preserving a large backing allocation across calls. [Python memory views](https://docs.python.org/3.15/library/stdtypes.html#memory-views) · [Python buffer protocol](https://docs.python.org/3.15/c-api/buffer.html) · [NumPy copies and views](https://numpy.org/doc/2.5/user/basics.copies.html) · [Arrow C Data Interface](https://arrow.apache.org/docs/format/CDataInterface.html)

### Consume a writable buffer

```python
from codecs import decode

payload = bytearray(b"caption\nrest")
boundary = payload.index(b"\n") + 1
first = payload.take_bytes(boundary)
text = decode(first, "utf-8")
remainder = payload.take_bytes()
```

The first consume returns `b"caption\n"` and retains `b"rest"` in the mutable buffer. The second empties it. The API provides consumption semantics and can eliminate a copy when its implementation can take ownership of compatible storage. An outstanding exported buffer constrains resizing, and consuming an arbitrary prefix can still copy or move data. In a high-throughput delimiter parser, maintain a start cursor, consume complete regions, and compact after an explicit threshold when the downstream lifetime permits. Repeated front removal on a rolling buffer and one new view per record have different copy and allocation profiles. [3.15 bytearray changes](https://docs.python.org/3.15/whatsnew/3.15.html#changed-built-in-types)

### Shape, stride, and working set
NumPy broadcasting describes compatible logical shapes and can avoid copying repeated inputs, but chained ufuncs can still allocate full intermediate outputs. A dtype conversion can copy even when a reshape is a view. A transposition usually changes strides, while later reshape operations may need contiguous storage. A calculation of every pairwise difference using `a[:, None] - b[None, :]` constructs a matrix of size `len(a) × len(b)`. For a nearest-neighbor query over sorted one-dimensional samples, a binary search per query can preserve the relevant comparison without constructing the matrix. For a true pairwise reduction, block over rows and write partial summaries into an output buffer. [NumPy broadcasting](https://numpy.org/doc/2.5/user/basics.broadcasting.html) · [NumPy ufunc output](https://numpy.org/doc/2.5/reference/ufuncs.html)

```python
from collections.abc import Buffer

import numpy as np

def weighted_rows(
    encoded: Buffer, weights: np.ndarray, /, *, width: int
) -> np.ndarray:
    rows = np.frombuffer(encoded, dtype="<f4").reshape((-1, width))
    return np.einsum("ij,j->i", rows, weights, dtype=np.float64)
```

The caller supplies Float32 little-endian bytes with an element count divisible by width and a vector of that width. `frombuffer` borrows the source and `reshape` can describe the resulting contiguous view. The contraction produces one Float64 result per row, with Float64 calculation requested. A plain `(rows * weights).sum(axis=1)` can allocate the product of the same shape as `rows`. The contraction's arithmetic order and use of a backend are part of the library behavior. Specify tolerances or a reduction scheme for reproducibility. If `encoded` owns a mutable buffer shared with a producer, the operation needs immutable ownership, an explicit synchronization boundary, or a snapshot before contraction. [NumPy frombuffer](https://numpy.org/doc/2.5/reference/generated/numpy.frombuffer.html) · [NumPy einsum](https://numpy.org/doc/2.5/reference/generated/numpy.einsum.html)

## Native extension contracts

Extension authors manage ownership along four dimensions. A **strong reference** keeps a Python object alive. An **attached thread state** associates an OS thread with the relevant interpreter. A **buffer export** owns access to a memory layout for a release interval. A **module instance** owns state that can differ across interpreters or independent imports. ABI compatibility says which compiled artifact loads. Each of the other dimensions has its own lifetime and concurrency rules.

| Interface | Boundary |
| --- | --- |
| `Py_NewRef` | Create an owned reference to an object already held safely |
| `PyList_GetItemRef` | Get a strong reference without a borrowed-reference race |
| `PyDict_GetItemRef` | Distinguish found, absent, and failure while returning owned access |
| `PyDict_Next` | Free-threaded iteration requires appropriate external synchronization |
| `Py_BEGIN_CRITICAL_SECTION` | Protect grouped C access to an object under free threading |
| `Py_BEGIN_ALLOW_THREADS` | Detach thread state around native work |
| `Py_buffer` and `PyBuffer_Release` | Pin an exported layout and relinquish it exactly once |
| `PyBytesWriter_Create` | Start constructing immutable bytes without exposing an incomplete object |
| `PyBytesWriter_Finish` | Transfer a finished byte sequence to Python |
| `PyBytesWriter_Discard` | Release writer ownership after failure |
| `Py_mod_exec` | Execute initialization for an already created module instance |
| `PyModule_GetState` | Reach module-owned storage rather than a process-global |
| `PyType_FromModuleAndSpec` | Define a heap type associated with its owning module |
| `Py_mod_multiple_interpreters` | Declare supported interpreter isolation modes |
| `Py_mod_gil` | Declare whether an extension requires GIL protection |
| `PyModExport_<name>` | 3.15 export hook returning unified `PySlot` declarations |
| `Py_mod_abi` | Advertise ABI information to the module loader |
| `PyInterpreterView` | Reference interpreter identity without extending its lifetime |
| `PyInterpreterGuard` | Guard interpreter lifetime across native work |
| `PyThreadState_EnsureFromView` | Attach to a still-live interpreter and report failure to enter |
| `PyThreadState_Release` | Balance successful thread-state entry and restore previous state |
| `PyUnstable_*` | Publicly named interface with weaker version-stability guarantees |
| `Py_LIMITED_API` | Select a minimum `abi3` API |
| `Py_TARGET_ABI3T` | Select a minimum free-threaded stable ABI |
| `abi3t` | 3.15 stable ABI for compatible free-threaded extension builds |

Consider a background native decoder with a Python completion callback. Store decoder configuration in per-module state. Hold an owned callback reference. While running pure native code, detach Python thread state if the execution path permits it. To deliver the callback, attach to the intended interpreter, using the new lifecycle API where available, and handle orderly shutdown when re-entry fails. If mutable Python input is borrowed through a buffer, the exporter keeps the layout valid until release. It may still permit concurrent mutation. If the algorithm reads those bytes concurrently, own an immutable snapshot or synchronize with writers. An extension that stores borrowed item references from a shared list outside a lock can race even if it releases its own callback correctly. [Free-threaded extension guide](https://docs.python.org/3.15/howto/free-threading-extensions.html) · [Interpreter finalization API](https://peps.python.org/pep-0788/) · [PyBytesWriter](https://peps.python.org/pep-0782/)

Stable ABI targets span compatible CPython minors and retain platform constraints. A build can target both `abi3` and `abi3t` by using the required Limited APIs. The latter imposes stricter access rules, including opaque structures in places previously open to field access. A wheel tag declares compatibility and has to match the binary actually built. Linking a platform library adds another independent dependency. The extension module API's oldest supported Python, free-threaded support, interpreter-state discipline, and deployment platform all belong in the release contract. [Stable ABI documentation](https://docs.python.org/3.15/c-api/stable.html) · [PEP 803](https://peps.python.org/pep-0803/) · [PEP 820](https://peps.python.org/pep-0820/) · [Wheel platform tags](https://packaging.python.org/en/latest/specifications/platform-compatibility-tags/)

## Deferred imports and structured literals

`lazy import package` and `lazy from package import member` can place loading on the first use of the local binding in 3.15. This moves module initialization, missing-dependency failure, and side effects together. An early `from` import in ordinary code reads a target from its source module immediately. A lazy binding read from outside the importing module can trigger resolution too. Registering plugins by import side effect makes the application's available providers depend on the set of realized imports. Discovery through distribution metadata has an independent lifecycle, with loading only when the entry point resolves.

| Mechanism | Lifetime and resolution |
| --- | --- |
| `ModuleSpec` | Finder's name, loader, origin, and package state contract |
| Meta-path finder | Resolves a module spec before path-based loading |
| `Loader.create_module` | Optional override for allocating a module object |
| `Loader.exec_module` | Executes module initialization after insertion into the cache |
| `sys.modules` | Module object cache and partially initialized imports during cycles |
| `lazy import` | Explicit deferred loading from module-level code |
| `Import.is_lazy` and `ImportFrom.is_lazy` | AST flag for preserving deferred import syntax in transformations |
| `__lazy_modules__` | Declarative legacy-compatible list of imports eligible for deferral |
| `-X lazy_imports=none` | Force eager loading when isolating ordering failures |
| `-X lazy_imports=all` | Broaden eligibility process-wide for diagnostics or controlled use |
| `sys.set_lazy_imports_filter` | Decide deferral per importer, requested name, and fromlist |
| `-X importtime=2` | Include import timings and cache-hit provenance |
| `importlib.metadata.entry_points` | Discover providers from distribution metadata |
| `.start` | 3.15 site startup callable declarations |
| `py.typed` | PEP 561 marker for a distribution publishing typed package code |

Modes `normal`, `none`, and `all` select deferral policy. An explicit lazy import is a module-level construct, and contexts that must catch its initial failure require ordinary eager import. Star imports are ineligible. Interacting with raw namespace dictionaries and import introspection can expose lazy objects, so tools that depend on exact module lookup require version-aware handling. A 3.13 parser cannot read the new syntax even inside an unreachable branch. A compatible design can defer through an import inside a function or choose a module boundary whose source matches the host. [PEP 810](https://peps.python.org/pep-0810/) · [Import system](https://docs.python.org/3.15/reference/import.html) · [Command-line switches](https://docs.python.org/3.15/using/cmdline.html)

A `.start` file holds startup callable references of the form `package.module:callable`. The interpreter processes path extensions before invoking entries. A matching `.start` disables executable lines in its same-base-name `.pth` while path entries continue working. The startup mechanism differs from application discovery via entry points, which occurs when the application asks. Executable `.pth` lines enter the 3.15 verbose-warning path, and 3.16 broadens the warning during the removal schedule. [PEP 829](https://peps.python.org/pep-0829/) · [3.16 pending removals](https://docs.python.org/3.16/whatsnew/3.16.html#pending-removal-in-python-3-18)

### Retain interpolation provenance

A 3.14+ template string evaluates interpolation expressions at creation, captures their values, expression labels, conversion specifiers and format specs, and returns an immutable `Interpolation` sequence with surrounding literal segments inside a `Template`. Rendering can be deferred. Contained Python objects remain ordinary references. Iterating a template omits empty literal segments, whereas `template.strings` includes those positions and always has one more element than `.interpolations`. A renderer that requires exact positional relationships can zip `strings[:-1]` with interpolations and append the final literal.

```python
from dataclasses import dataclass
from string.templatelib import Template

@dataclass(frozen=True, slots=True)
class Event:
    literal_segments: tuple[str, ...]
    fields: tuple[tuple[str, object], ...]

def capture(template: Template, /) -> Event:
    fields = tuple(
        (part.expression, part.value)
        for part in template.interpolations
    )
    return Event(template.strings, fields)

frame, elapsed = 12, 0.034
observed = capture(t"frame {frame} took {elapsed:.3f}s")
```

The event stores `("frame ", " took ", "s")` and retains the integer and the original float. A renderer wanting `0.034` as text can use the interpolation's format metadata directly from the `Template`. This event shape intentionally retains fields as typed values, and does not retain formatting requests. If the caller mutates a captured object afterward, a later renderer can observe the mutation. If program semantics require an immutable historical event, capture stable domain fields during construction. `Interpolation.expression` is source text, which can contain expressions whose spelling is independent of stable event field IDs. [PEP 750](https://peps.python.org/pep-0750/) · [Template runtime objects](https://docs.python.org/3.15/library/string.templatelib.html)

## Stable 3.15 representation and execution

| Feature | Consequence |
| --- | --- |
| `json.loads(array_hook=tuple, object_pairs_hook=frozendict)` | Construct immutable JSON containers recursively during decode |
| `frozendict` | Preserve insertion order for iteration and order independence for equality and hash |
| `frozendict \| dict` | Right operand wins when both operands are a `dict` or `frozendict` |
| `sentinel("NAME")` | Name singleton absence semantics without conflating falsy values |
| `TypeForm[T]` | Type the result dependency for a decoder receiving a runtime type expression |
| `@disjoint_base` | Inform static tools that distinct native object layouts have no common subclass |
| `TypedDict(..., extra_items=...)` | Type the open part of a fixed per-key schema |
| `except OSError, TimeoutError:` | 3.14+ unparenthesized multiple types when there is no `as` target |
| `except* (DecodeError, ValueError) as group:` | Match group leaves and bind the matched subgroup |
| `[*part for part in source]` | Eager flattening with 3.15 comprehension unpacking |
| `(*part for part in source)` | Lazy flattening with the same grammar extension |
| `{**layer for layer in source}` | Merge mappings in iteration order with last-key precedence |
| `threading.serialize_iterator` | Share one cursor and deliver each item to one caller |
| `@threading.synchronized_iterator` | Wrap each new iterator in serialized access |
| `threading.concurrent_tee` | Broadcast the full sequence through independent concurrent iterators, retaining lag |
| `bytearray.take_bytes(n)` | Consume a front segment into an immutable byte result |
| `functools.Placeholder` | 3.14+ positional holes in partial application after a fixed middle argument |
| `functools.partialmethod` | Bind a method policy while preserving descriptor binding |
| `sys.abi_info` | Inspect free-threading, pointer width, debug build, and byte order separately |
| `-X importtime=2` | Separate realizations and cache hits when measuring import startup |
| `math.fmax` and `math.fmin` | Coalesce one missing NaN operand, with dual-NaN and signed-zero details |
| `math.isnormal` and `math.issubnormal` | Distinguish finite normal and subnormal numbers for numerical control |
| `math.signbit` | Access the floating-point sign, including negative zero |
| `unicodedata.iter_graphemes` | Iterate grapheme clusters rather than individual code points |
| `compression.zstd.ZstdDecompressor` | Incremental optional 3.14+ backend with explicit frame and buffering state |
| `profiling.sampling` | Sample task and thread activity with a distinct cost from call tracing |

`frozendict` permits mutable values but hashes only when every key and value supports hashing. With the standard 3.15 JSON hooks, container immutability composes recursively. `object_pairs_hook` receives the original ordered pairs before a dict has collapsed duplicate keys. A canonicalization contract has to choose how to handle duplicate keys before freezing, as preserving insertion order does not make mapping equality order-sensitive. With a large number of point updates, a persistent HAMT shares internal nodes across versions, while building successive flat immutable mappings requires a different allocation budget. [Python 3.15 features](https://docs.python.org/3.15/whatsnew/3.15.html) · [JSON hooks](https://docs.python.org/3.15/library/json.html) · [PEP 814](https://peps.python.org/pep-0814/) · [Python immutables HAMT](https://github.com/MagicStack/immutables)

`@disjoint_base` communicates a restriction on the intersection of two nominal class families. Consider native classes `A` and `B` that both establish independent C object layouts. Ordinary Python multiple inheritance can combine some classes whose capabilities otherwise look unrelated. When the native layouts make that combination impossible, disjoint bases give a checker an explicit reason an overload intersection or a narrowing branch is empty. The decorator does not impose a layout or seal a runtime hierarchy. [PEP 800](https://peps.python.org/pep-0800/)

Serialized iteration and broadcasting solve different collection ownership problems. A serialized cursor can feed parallel workers without a queue if a safe next call suffices. Advancing one shared cursor serializes execution inside its next call. `concurrent_tee` gives every branch every item, and memory grows with the slowest branch's backlog. A fixed worker group can use one bounded queue when exactly one worker should own each input, while independent branches requiring replay need an explicit retention or dropping policy. [3.15 iterator synchronization](https://docs.python.org/3.15/library/threading.html#iterator-synchronization)

## Python 3.16 alpha semantics

CPython **3.15.3** is the stable feature-series release as of **December 19, 2026**. **3.16.0a3**, published December 15, is the newest development release on that date. 3.16 final is scheduled for October 5, 2027. Alpha implementation, final PEP status, language release, checker support, and wheel availability are distinct. [Python releases](https://www.python.org/downloads/) · [3.16.0a3 release](https://www.python.org/downloads/release/python-3160a3/) · [PEP 826 schedule](https://peps.python.org/pep-0826/)

### Null coalescing is a control-flow operation

```python
def effective(window, override, inherited, /):
    return override.get(window) ?? inherited.get(window) ?? 8
```

The 3.16a3 parser emits `BoolOp(op=Coalesce(), values=[...])`. The left operand evaluates once. A value of `0` short-circuits the entire expression and survives. Only `None` advances to the next operand. The precedence is below `or` and above the conditional expression, so `local or default ?? 8` means `(local or default) ?? 8`. Unlike a function taking two values, the operator defers evaluation of its right operand. PEP 824 specifies identity semantics and rejects user-overload hooks. `??=` and `operator.coalesce` are outside the shipped feature. `?.` and `?[]` belong to the separate draft PEP 823. PEP 505 is deferred. [PEP 824](https://peps.python.org/pep-0824/) · [PEP 823](https://peps.python.org/pep-0823/) · [PEP 505](https://peps.python.org/pep-0505/)

```python
import ast

tree = ast.parse("local ?? parent ?? default", mode="eval")
```

A transformation that lowers this operator to nested conditional expressions must preserve both short-circuiting and single evaluation. For instance, expanding `get() ?? default()` into `get() if get() is not None else default()` runs the left call twice in the present case. A portable lowering can bind the left value once and branch on identity before evaluating the rest. A code formatter or visitor that lumps every `BoolOp` into truth-test logic changes behavior for falsy values and custom `__bool__`. [3.16 expression changes](https://docs.python.org/3.16/whatsnew/3.16.html#pep-824-none-coalescing-operator) · [3.16a3 grammar](https://github.com/python/cpython/blob/v3.16.0a3/Grammar/python.gram)

### Alpha 3 language and runtime changes

| Feature | Implemented state | Consequence |
| --- | --- | --- |
| `memoryview[:, 1:3]` | 3.16a3 multidimensional subview | Arbitrary compatible selections can preserve shared storage |
| `memoryview.cast(..., order="F")` | 3.16a3 column-major view construction | Distinguish logical axes from physical storage |
| `memoryview` subview assignment | 3.16a3 writable views | Shape and element layout compatibility matter |
| `re` nested sets | 3.16 alpha standard library | Difference `--`, intersection `&&`, and union `\|\|` are real grammar |
| `\p{Lu}` and `\P{...}` | 3.16 alpha standard library | Unicode property predicates over characters |
| `weakref.ref(frame)` | 3.16a3 | Debugger metadata can avoid retaining an otherwise dead frame |
| `copyreg.Proxy` | 3.16 alpha | Reduce objects with weak references while preserving strong ownership elsewhere |
| `iter(read, stop_value=..., stop_exception=...)` | 3.16 alpha | Stop a pull source by value, raised exception, or both |
| `aiter(receive, stop_value=..., stop_exception=...)` | 3.16 alpha | Await a callable with the same termination policy |
| `anext(it, default)` internals | 3.16 alpha coroutine implementation | Await relationships appear in async introspection |
| `symtable.symtable(AST, ...)` | 3.16 alpha | Derive scopes directly from a transformed AST |
| `SymbolTableType.INLINED_COMPREHENSION` | 3.16 alpha | Report lexical scopes without invented nested functions |
| `PyListBuilder_AppendSteal` | 3.16 alpha Limited API | Construct unpublished lists with explicit reference transfer |
| `PyDict_AsFrozenDictAndClear` | 3.16 alpha Limited API | Freeze a mutable dictionary builder into a new value and consume its contents |
| `PyUnicodeWriter` | 3.16 alpha Limited API expansion | Build strings without mutating published Unicode objects |
| `PyType_ClearCache` | 3.16 alpha no-op | Type attribute caches are now per-type |
| Pool `imap(..., buffersize=...)` | 3.16 alpha | Backpressure based on submitted work awaiting yield |
| `asyncio.Runner(eager_tasks=...)` | 3.16 alpha | Eager execution becomes an explicit runner configuration |
| `uuid.uuid4` and `uuid.uuid7` | 3.16 C implementations | Generation path changes while UUID values retain standard semantics |
| `repr()` and `str()` result coercion | 3.16 alpha | Final result is exact `str` even from a subclass return |
| CPython Apple platform builds | Alpha build support | tvOS, watchOS, visionOS outside formal platform tiers at alpha 3 |

A subview of a `2 × 4` byte row-major view selected with `[:, 1:3]` represents shape `(2, 2)` with row stride 4. Logical order visits bytes at offsets 1, 2, 5, and 6. A C consumer demanding contiguous storage can refuse the export or request a copy. The multidimensional feature expands representable views while retaining the distinction between a view and its consumer's format contract. In 3.15 the corresponding multi-axis slice route raises `NotImplementedError`. A portable design can expose views through NumPy where its dependency and version fit. [3.16 memoryview changes](https://docs.python.org/3.16/whatsnew/3.16.html#other-language-changes)

`re.compile(r"[\p{Lu}&&[^A-Z]]")` describes uppercase letters outside the ASCII uppercase range in 3.16. This is a character class predicate and leaves grapheme segmentation and normalization to their own operations. `unicodedata.iter_graphemes` in 3.15 iterates Unicode grapheme clusters. In text pipelines, key by code points, normalized forms, or graphemes according to the operation. A combining mark followed by an uppercase character, and a normalized sequence that renders the same glyphs, can produce different class matches when interpreted code point by code point. Python 3.15 also changes the default encoding policy toward UTF-8 via PEP 686 while retaining explicit encodings for data formats with a different contract. [3.16 regular expressions](https://docs.python.org/3.16/whatsnew/3.16.html#re) · [3.15 Unicode data](https://docs.python.org/3.15/library/unicodedata.html) · [PEP 686](https://peps.python.org/pep-0686/)

### Callable iteration

```python
from collections.abc import AsyncIterator, Awaitable, Callable

def received[T](
    receive: Callable[[], Awaitable[T]], closed: type[Exception], /
) -> AsyncIterator[T]:
    return aiter(receive, stop_exception=closed)
```

The 3.16 callable form of `aiter` moves a one-message receive operation plus its end condition into an async iterator. The synchronous peer adds keyword `stop_value` and `stop_exception` to callable iteration. Define the terminator narrowly. Coercing a broad transport failure into exhaustion claims that the stream finished normally. Deadline cancellation remains exceptional under a specific close exception. In 3.15, the async form takes an asynchronous iterable, and converting a callable requires an explicit async generator or library adapter. [3.16 iterator changes](https://docs.python.org/3.16/whatsnew/3.16.html#other-language-changes)

### Unpublished native builders

`PyListBuilder` allows an extension to acquire, extend, finish, or discard unpublished list storage. This gives a free-threaded build the opportunity to avoid locking on every append to a list with no other observers. The non-stealing and stealing APIs differ in ownership of each object pointer. Once a result is published, use the ordinary synchronization and reference rules. `PyDict_AsFrozenDictAndClear` offers the same architectural shape for a mutable accumulation phase followed by an immutable value, and `PyUnicodeWriter` extends that discipline to text under the Limited API. Alpha symbol availability still depends on release and target ABI, and the generated distribution tag must describe the actual minimum build. [3.16 C API changes](https://docs.python.org/3.16/whatsnew/3.16.html#c-api-changes) · [List builder ownership](https://docs.python.org/3.16/c-api/list.html) · [Frozen dictionary C API](https://docs.python.org/3.16/c-api/dict.html)
