# Python

Python 3.15.3 is the current stable CPython release as of December 19, 2026. Python 3.16.0a3, released December 15, is the current preview. The 3.16 final release is scheduled for October 5, 2027. Language guarantees, CPython implementation details, static typing rules, and platform or build options have separate contracts. Alpha examples target the released `v3.16.0a3` source. [Python 3.15.3](https://www.python.org/downloads/release/python-3153/) · [Python 3.16.0a3](https://www.python.org/downloads/release/python-3160a3/) · [PEP 826 release schedule](https://peps.python.org/pep-0826/)

## Staged evaluation over a changing layout

A telemetry archive stores rows in header-defined column order. One field declaration supplies a stable name and the conversion from a cell to a domain value. In a class-level expression, the field supplies a typed operand. In an instance read, it yields the decoded cell. Bind predicates to a particular header once. The resulting callable contains offsets and conversions and can run directly on the archive's tuples.

```python
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from functools import partial
from operator import le
from typing import Protocol, Self, overload

type Cells = tuple[str, ...]
type Layout = Mapping[str, int]
type Predicate = Callable[[Cells], bool]


class Operand(Protocol):
    def bind(self, layout: Layout, /) -> Predicate: ...


@dataclass(frozen=True, slots=True)
class Test[T]:
    name: str
    decode: Callable[[str], T]
    accepts: Callable[[T], bool]

    def bind(self, layout: Layout, /) -> Predicate:
        offset, decode, accepts = layout[self.name], self.decode, self.accepts
        return lambda cells: accepts(decode(cells[offset]))


@dataclass(frozen=True, slots=True)
class All:
    terms: tuple[Clause, ...]


@dataclass(frozen=True, slots=True)
class Either:
    terms: tuple[Clause, ...]


type Clause = Operand | All | Either


def lower(clause: Clause, layout: Layout, /) -> Predicate:
    match clause:
        case All(terms=terms):
            tests = tuple(lower(term, layout) for term in terms)
            return lambda cells: all(test(cells) for test in tests)
        case Either(terms=terms):
            tests = tuple(lower(term, layout) for term in terms)
            return lambda cells: any(test(cells) for test in tests)
        case _:
            return clause.bind(layout)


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
        return self if instance is None else self.decode(instance.cells[instance.layout[self.name]])

    def where(self, accepts: Callable[[T], bool], /) -> Test[T]:
        return Test(self.name, self.decode, accepts)


class Exposure(Record):
    __slots__ = ()

    instrument = Field(str)
    seconds = Field(float)


header = ("instrument", "seconds")
layout = frozendict((name, offset) for offset, name in enumerate(header))
selection = All((
    Exposure.instrument.where({"guide", "spectrograph"}.__contains__),
    Exposure.seconds.where(partial(le, 1.5)),
))
accept = lower(selection, layout)
retained = tuple(filter(accept, (("guide", "2.75"), ("calibration", "invalid"))))
```

`Exposure.seconds` has type `Field[float]` and can construct a typed test. `Exposure(cells, layout).seconds` decodes to a float. `Test[T]` owns the correspondence between a decoder's result and its predicate's input. `Operand` supplies the existential boundary. Once the pair has been constructed, a heterogeneous tuple can lower each operand without knowing its private `T`. Annotating the tuple with `Test[object]` would make a different promise, permitting a consumer to supply an arbitrary object to every predicate.

`All` and `Either` reify Boolean structure and permit independent transformations. `Test` leaves individual projections as callables. A backend can explain conjunction, disjunction, and field names, while translating arbitrary callables to another query language requires additional syntax cases. An alternative shallow embedding can store only `Layout → Predicate` values and compose by closure composition. It removes the tree traversal during binding and also removes the structure available to an optimizer. Add nodes where a consumer needs to inspect, transform, serialize, or interpret an operation twice.

Binding traverses every branch, so an unknown column fails even under a disjunction whose first branch always succeeds. Evaluation visits only branches selected by `all` or `any`, so the malformed calibration exposure is untouched. Header admission owns duplicate-column policy because constructing the mapping collapses equal keys. Reordering eager decoder calls, pushing a predicate into another backend, or eliminating repeated decoding requires equivalence over exceptional and effectful cases as well as successful values. For a hot path, a dedicated binary conjunction of two predicates can avoid allocating the generator used by `all`. The cheaper executable and the inspectable plan can share the same source model. [Descriptor invocation](https://docs.python.org/3.15/howto/descriptor.html#overview-of-descriptor-invocation) · [SQLAlchemy hybrid attributes](https://docs.sqlalchemy.org/en/21/orm/extensions/hybrid.html) · [Python expression evaluation](https://docs.python.org/3.15/reference/expressions.html#evaluation-order)

## Evaluation, grammar, and scope

| Form | Semantic boundary |
| --- | --- |
| `lower < sample() <= upper` | Evaluate the middle operand once and short-circuit before the second comparison |
| `local or default ?? fallback` | In 3.16a3, evaluate `(local or default) ?? fallback` and preserve falsy non-`None` results |
| `fn(*parts, **options)` | Expand arguments before calling and reject duplicate keyword names |
| `{**defaults, **override}` | Construct a mapping in source order with overwrite semantics |
| `[*block for block in source]` | In 3.15, extend the result once per block |
| `(*block for block in source)` | In 3.15, delegate element production to each block as the generator resumes |
| `{**layer for layer in source}` | In 3.15, merge each mapping in iteration order |
| `(reading := parse(text))` | Bind a name in the applicable enclosing scope and return the assigned value |
| `source[row, :, ...]` | Pass a tuple containing an index, a `slice`, and `Ellipsis` to subscription |
| `a @ b` | Invoke matrix multiplication dispatch while leaving shapes and storage to the operand types |

A generator expression obtains its leftmost iterator immediately. Everything downstream, including evaluation of further iterable clauses, takes place on demand. A list comprehension completes before its result becomes available. The iteration target has a comprehension scope even when CPython inlines its body. Assignment expressions target the containing scope in comprehensions and respect `global` or `nonlocal`. An assignment expression cannot rebind an iteration target, appear in a comprehension iterable, or bind into an enclosing class namespace through a comprehension. A comprehension's leftmost iterable can read the class namespace at definition time while its body cannot ordinarily use that namespace as a closure. Annotation scopes have a separate rule permitting access to the directly enclosing class namespace. [Expressions](https://docs.python.org/3.15/reference/expressions.html) · [PEP 572 assignment expression scoping](https://peps.python.org/pep-0572/#scope-of-the-target) · [PEP 709 comprehension inlining](https://peps.python.org/pep-0709/) · [PEP 798 comprehension unpacking](https://peps.python.org/pep-0798/) · [Annotation scopes](https://docs.python.org/3.15/reference/executionmodel.html#annotation-scopes)

In 3.16a3, `primary() ?? inherited() ?? fallback()` evaluates each candidate at most once, advancing only on `None` identity. `0`, an empty container, and an object with a side-effecting `__bool__` all pass through unchanged. `??` has lower precedence than `or` and higher precedence than conditional expressions. The AST uses `BoolOp(op=Coalesce(), values=[...])`. An optimizer using a truth test for every `BoolOp` breaks identity semantics, and a conditional expression duplicating `primary()` breaks evaluation count. A lowering needs a temporary with the source expression's scope and the same order of effects. The accepted feature has no overload hook or `??=` form. `?.` and `?[]` are separate draft work in PEP 823. `operator.coalesce` is deferred. [PEP 824](https://peps.python.org/pep-0824/) · [PEP 823](https://peps.python.org/pep-0823/) · [Tagged PEG grammar](https://github.com/python/cpython/blob/v3.16.0a3/Grammar/python.gram)

PEP 701 integrates replacement fields into the grammar. The tokenizer distinguishes `FSTRING_START`, `FSTRING_MIDDLE`, and `FSTRING_END` from tokens inside interpolations. Expressions can reuse the outer quote, contain comments in multiline fields, and include backslashes where permitted by their own grammar. The debug `=` form preserves source spelling that a transform based only on evaluated values cannot recover. A parser can expose interpolation fields structurally, while a formatter preserving exact source needs tokens or source spans. [PEP 701](https://peps.python.org/pep-0701/)

### Pattern protocols and exhaustiveness

`case Header(version=2, kind=Kind.INDEX) as header` combines a nominal class test, attribute extraction, two value constraints, and a binding of the original subject. Bare names capture. Dotted value names are looked up and compared, and the interpreter can cache a repeated value lookup within one match. Singleton literal patterns for `None`, `True`, and `False` use identity. OR alternatives must bind the same names. Only the final OR alternative can be irrefutable. Capture bindings from failed partial matches are unspecified, and guard evaluation follows structural matching.

Class patterns use `isinstance` and attribute access. A positional pattern interprets `__match_args__`, making field order part of the matching interface. Keyword patterns survive field reordering and can invoke descriptors. A mapping pattern calls the subject's two-argument `get` and accepts additional keys unless a guard says otherwise. Consequently, matching an absent key on a `defaultdict` does not synthesize a value with `__missing__`. Sequence patterns have a dedicated classification and exclude `str`, `bytes`, and `bytearray`. A starred capture constructs a list. An arbitrary object implementing `__iter__` does not thereby qualify as a sequence pattern. The compiler and type checker establish different facts. The compiler permits a nonexhaustive `match`, while a checker can narrow a known union to `Never` at a residual arm. [PEP 634](https://peps.python.org/pep-0634/) · [Match statement](https://docs.python.org/3.15/reference/compound_stmts.html#the-match-statement) · [Typing unreachable code](https://typing.python.org/en/latest/guides/unreachable.html)

## Function objects, calls, and decorators

Executing `def` binds a function object. Its code object, global namespace, captured cells, defaults, and annotation evaluator are distinct. `__code__.co_freevars` corresponds by position to `__closure__`. Several functions can share a cell and observe a later `nonlocal` rebinding. A default expression evaluates when the definition executes and `__defaults__` or `__kwdefaults__` retains the resulting object. A default argument used for capture thus changes the callable's actual signature, whereas a factory can bind the same value in a private closure. A closure can keep a large object alive, and a suspended frame can hold locals independently of the closure. [Function objects](https://docs.python.org/3.15/reference/datamodel.html#user-defined-functions) · [Function definitions](https://docs.python.org/3.15/reference/compound_stmts.html#function-definitions)

Decorator expressions evaluate from outermost to innermost when the definition executes. Application proceeds from innermost to outermost. `@publish` above `@instrument` gives the registry the instrumented callable. Stacking a generic wrapper outside `classmethod` or `property` can give it a descriptor object in place of a function. Put the wrapper inside the binding descriptor when it expects a normal callable. A callable instance used as a class attribute generally needs its own `__get__` to bind a receiver. A function wrapper retains the ordinary function descriptor automatically. [Function definition decorators](https://docs.python.org/3.15/reference/compound_stmts.html#function-definitions) · [Functions and methods as descriptors](https://docs.python.org/3.15/howto/descriptor.html#functions-and-methods)

| Mechanism | Relationship retained |
| --- | --- |
| `Callable[[*Ts], R]` with `[*Ts]` | Heterogeneous positional argument sequence |
| `Callable[P, R]` with `[**P, R]` | Full parameter specification, including named and keyword-only parameters |
| `Callable[Concatenate[Ctx, P], R]` | Positional prefix plus an unchanged parameter specification |
| `Protocol.__call__` | Named, overloaded, or variadic call contract plus possible other members |
| `partial(invoke, _, fixed, _)` | Positional holes when `_` is `functools.Placeholder` |
| `partialmethod` | Partial application performed with descriptor binding |
| `Signature.bind` | Reflective argument binding by parameter kind |
| `functools.wraps` | Metadata and an introspection path through `__wrapped__` |

`ParamSpec` cannot concatenate an arbitrary keyword. A wrapped callable could already own the injected name. `TypeVarTuple` preserves a positional type sequence and has no corresponding keyword contract. A positional-only prefix also frees that spelling for an application's `**kwargs`. CPython's `inspect.signature` normally follows `__wrapped__`, and `__signature__` is a CPython introspection convention. Neither attribute changes call dispatch. [PEP 612](https://peps.python.org/pep-0612/) · [PEP 646](https://peps.python.org/pep-0646/) · [Callable specification](https://typing.python.org/en/latest/spec/callables.html) · [Inspection API](https://docs.python.org/3.15/library/inspect.html#inspect.signature) · [Partial application](https://docs.python.org/3.15/library/functools.html#functools.partial)

```python
from annotationlib import Format
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from functools import wraps
from inspect import signature
from typing import Concatenate

@dataclass(frozen=True, slots=True)
class RequestContext:
    archive: str
    revision: int

def in_context[**P, R](
    get_context: Callable[[], RequestContext],
    operation: Callable[Concatenate[RequestContext, P], Awaitable[R]],
    /,
) -> Callable[P, Awaitable[R]]:
    @wraps(operation)
    async def run(*args: P.args, **kwargs: P.kwargs) -> R:
        return await operation(get_context(), *args, **kwargs)

    original = signature(operation, annotation_format=Format.STRING)
    setattr(run, "__signature__", original.replace(
        parameters=tuple(original.parameters.values())[1:],
    ))
    return run

async def offsets(
    context: RequestContext, instrument: str, /, *, first: int
) -> tuple[str, int, str, int]:
    return context.archive, context.revision, instrument, first

locate = in_context(lambda: RequestContext("nightly", 41), offsets)
```

The adapter assumes an introspectable callable with a declared first positional parameter. A callable protocol can admit opaque or variadic implementations whose reflection does not supply that parameter, so an adapter admitting them needs a declared public signature instead. The type transform removes the prefix for static clients. The reflective transform removes it for clients consuming `inspect.signature` but leaves `__wrapped__` available. Schema systems reading annotations directly need their own explicit public annotation contract because `wraps` copies annotation machinery too. The lookup runs when the async body starts. Capturing it during coroutine creation would observe a different task-local context. A timing decorator on an async operation must time the `await` and a generator decorator must own the relevant consumption interval. For measurement in `finally`, an exception from the recorder can replace an exception from the measured operation. [Wrapper metadata](https://docs.python.org/3.15/library/functools.html#functools.update_wrapper) · [Coroutine semantics](https://docs.python.org/3.15/reference/datamodel.html#coroutine-objects)

## Descriptors, type construction, and dispatch

| Access | Selection |
| --- | --- |
| `obj.name` | Data descriptor, instance dictionary, non-data descriptor or class value, then `__getattr__` on `AttributeError` |
| `Owner.name` | Metaclass data descriptor, value in owner MRO, then metaclass fallback |
| `super(Anchor, obj).name` | MRO after `Anchor`, followed by descriptor binding to the original subject |
| `inspect.getattr_static(obj, "name")` | Passive inspection that can return the descriptor object |
| `len(obj)` | Implicit special-method dispatch on the type, bypassing the instance dictionary |
| `Container[T]` | Metaclass `__getitem__` takes priority over `__class_getitem__` |
| `operator.index(obj)` | Exact integer conversion protocol for indexing |
| `os.fspath(obj)` | Domain boundary for platform path representation |

A data descriptor defines `__set__` or `__delete__`, even when assignment only raises. A `property` therefore masks an instance dictionary key. `cached_property` is non-data and its cache is the ordinary instance dictionary entry that then overrides it. Concurrent first reads can compute more than once. A slot is a member descriptor pointing into instance storage. A slots-only object cannot host `cached_property` without acquiring a dictionary, but an explicit cache slot or external memo table can state its own retention and locking. `__getattribute__` implements ordinary lookup and must delegate deliberately. Reading an attribute on `self` from inside it can recurse. `classmethod` passes the actual class even when inherited and `staticmethod` returns the underlying object without a receiver. [Descriptor protocol and lookup](https://docs.python.org/3.15/howto/descriptor.html#overview-of-descriptor-invocation) · [Cached property](https://docs.python.org/3.15/library/functools.html#functools.cached_property) · [Special-method lookup](https://docs.python.org/3.15/reference/datamodel.html#special-method-lookup)

Class construction resolves non-type bases with `__mro_entries__`, determines a compatible metaclass, calls `__prepare__` for a namespace, executes the body, and calls the metaclass with that namespace. When it delegates to `type.__new__`, descriptor `__set_name__` callbacks precede the inherited `__init_subclass__` hook. Class decorators run afterward and can substitute another class. Metaclasses forwarding a namespace must propagate `__classcell__` to preserve methods using zero-argument `super()`. A hook installed by assigning a descriptor after class creation must invoke `__set_name__` itself when appropriate. Descriptors shared across declarations need binding metadata keyed by owner and name, or a separate descriptor instance per binding.

An inherited hook can consume its own class keyword and pass the remainder through `super().__init_subclass__(**kwargs)`. The chain follows C3 linearization, including diamond inheritance. A metaclass is appropriate when selection must happen before class-body execution or when a transform controls the namespace itself. A class decorator is sufficient when it consumes an already constructed object. `@dataclass(slots=True)` returns a replacement class. A pre-decoration registry can retain the original class, and a reused method with a captured original `__class__` can fail with zero-argument `super()` on the replacement. `@dataclass_transform` describes the constructor and field behavior to a checker, while the implementation still owns the class and its runtime signature. [Class creation](https://docs.python.org/3.15/reference/datamodel.html#customizing-class-creation) · [PEP 487](https://peps.python.org/pep-0487/) · [Dataclass parameters](https://docs.python.org/3.15/library/dataclasses.html#dataclasses.dataclass) · [Dataclass transform specification](https://typing.python.org/en/latest/spec/dataclasses.html)

### Operator and registration contracts

Binary numeric methods return `NotImplemented` for operands outside their domain. A right operand of a proper subtype can receive priority through a distinct reflected implementation. `NotImplementedError` raises immediately. Equality has its own reflection rules and can fall back to identity. Equal objects must hash equally, and a key's hash must remain stable while stored. `__iadd__` can mutate a receiver or return a replacement, and `+=` stores the result into its target. A tuple can therefore contain a list mutated by augmented assignment even though the final tuple-item assignment raises. Membership can delegate to `__contains__` or consume an iterator. For a domain collection, specify which operation uses hashing, equality, iteration, or arithmetic structure. An index abstraction over `range` can delegate slicing and indexing to parametric storage rather than allocate its elements. Class subscription can express entirely different relations, as in `Color["BLUE"]` through `EnumType` and `list[int]` through a generic alias. [Numeric emulation](https://docs.python.org/3.15/reference/datamodel.html#emulating-numeric-types) · [Containers and special methods](https://docs.python.org/3.15/reference/datamodel.html#emulating-container-types) · [Class subscription](https://docs.python.org/3.15/reference/datamodel.html#class-getitem-versus-getitem)

In 3.16a3 `str`, `repr`, and `ascii` produce exact `str` objects even when their hooks return a subclass, and `bytes` similarly normalizes the `__bytes__` result. A subclass holding formatting or provenance metadata cannot rely on that metadata surviving the operation. [3.16 language changes](https://docs.python.org/3.16/whatsnew/3.16.html#other-language-changes)

A closed case family makes new operations independent functions over the same union. Adding a case affects every exhaustive consumer. An open protocol keeps consumers fixed and accepts new implementations. `singledispatch` extends an operation through first-argument runtime types and their MRO or registered ABCs, with potential ambiguity among unrelated matching ABCs. `singledispatchmethod` selects on the first non-receiver argument. `@overload` supplies checker-visible alternatives and one implementation still receives each call. For dispatch on multiple values, model the actual joint key or destructure a case carrying the whole decision. For separately distributed providers, discover entry points and choose a registry lifecycle independently of module import order. [Single-dispatch operations](https://docs.python.org/3.15/library/functools.html#functools.singledispatch) · [Overload specification](https://typing.python.org/en/latest/spec/overload.html) · [Distribution entry points](https://packaging.python.org/en/latest/specifications/entry-points/)

## Type witnesses and annotation evaluation

A runtime type witness gives the caller control over a result's static type. `type[T]` denotes a class object with instance type compatible with `T`. `TypeForm[T]` in 3.15 admits type expressions such as `tuple[int, ...]`, `Literal["raw"]`, a union, or a lazy type alias. A decoder offering `decode[T](shape: TypeForm[T], payload: bytes, /) -> T` commits to the correspondence between description and result. The static form provides no decoder for the expression. For a deliberately smaller accepted domain, publish a witness that supplies the elimination operation itself.

```python
from collections.abc import Callable
from dataclasses import dataclass

@dataclass(frozen=True, slots=True)
class Codec[T]:
    parse: Callable[[bytes], T]
    emit: Callable[[T], bytes]

    def through[U](
        self, forward: Callable[[T], U], backward: Callable[[U], T], /
    ) -> Codec[U]:
        return Codec(
            lambda data: forward(self.parse(data)),
            lambda value: self.emit(backward(value)),
        )

def decode[T](codec: Codec[T], payload: bytes, /) -> T:
    return codec.parse(payload)
```

A `Codec[T]` is invariant because it consumes and produces `T`. Read-only and write-only capabilities can have different variance. `through` needs both directions, and the round-trip law depends on their relationship over the representable domain. A normalization that loses information changes the law from identity to idempotent canonicalization. Function bounds preserve a subtype where inference and implementation allow it. Constraints such as `[T: (str, bytes)]` choose one declared alternative and can promote subclasses to it, so two `T` operands agree on one text or binary family. Two independent `str | bytes` parameters admit mixed operands. A default `[T = bytes]` supplies an omitted type argument and a type alias `type Sample[T] = tuple[int, T]` builds a lazy `TypeAliasType`. Python's type parameter list belongs to an annotation scope, and `__type_params__` exposes declared parameters to runtime tools. [PEP 695](https://peps.python.org/pep-0695/) · [PEP 696](https://peps.python.org/pep-0696/) · [Type forms](https://typing.python.org/en/latest/spec/type-forms.html) · [Variance](https://typing.python.org/en/latest/spec/generics.html#variance)

| Contract | Consequence |
| --- | --- |
| `TypeIs[T]` | Sound predicate narrows both branches and requires `T` assignable to the input type |
| `TypeGuard[T]` | True-only claim can narrow an invariant container to a different parameterization |
| `TypedDict(total=False)` and `Required[T]` | Presence is a property of a key, independent of its value type |
| `closed=True` or `extra_items=ReadOnly[T]` | 3.15 schema states whether unknown keys are forbidden or have a typed read-only extension |
| `**kwargs: Unpack[Settings]` | Named keys become part of the static call contract |
| `Self` | Result or parameter retains the caller's receiver type under substitution |
| `Annotated[T, policy]` | Consumers opt in to interpreting metadata while the underlying type stays `T` |
| `@disjoint_base` | 3.15 expresses incompatibility of distinct nominal base families for intersection reasoning |
| `@runtime_checkable` | Attribute-presence membership with frozen member names and static attribute lookup |

A predicate for positive integers cannot soundly return `TypeIs[int]`. A false result still admits integers. `TypeGuard[int]` expresses the true-only fact. Narrowing a mutable list across a callback or `await` requires ownership or a snapshot, since code holding another alias can invalidate the premise. `ReadOnly` constrains writers through a particular static shape, and a `TypedDict` is still a dictionary at runtime. A protocol's read-only property can support covariance where a writable attribute requires invariance. Runtime protocol membership checks neither the parameter signature nor the semantics of a borrow. `@disjoint_base` supplies a checker with a reason two incompatible native layout families have no common subclass. The decorator does not impose storage or seal a hierarchy. [Narrowing](https://typing.python.org/en/latest/spec/narrowing.html) · [TypedDict](https://typing.python.org/en/latest/spec/typeddict.html) · [PEP 800](https://peps.python.org/pep-0800/) · [Protocols](https://typing.python.org/en/latest/spec/protocol.html)

Python 3.14 introduced deferred annotation evaluation. The compiler can preserve evaluation in `__annotate__`, and the ordinary `__annotations__` access requests values. For a decorator executing before a class's module name is bound, its self-reference can therefore remain unresolved. A collector can keep a forward-reference representation and resolve a complete schema graph in a later phase. `annotationlib.get_annotations(..., format=Format.FORWARDREF)` requests real values where available and references where evaluation cannot yet resolve a name. `Format.VALUE` requires values, and `Format.STRING` provides an approximate string representation. These are evaluation protocols and can execute accessors or custom code. `typing.get_type_hints(..., include_extras=True)` does additional typing interpretation, including inheriting class annotations across the MRO and preserving metadata. The `annotations` future import retains stringized behavior. `typing.evaluate_forward_ref` recursively resolves nested references, while `annotationlib.call_evaluate_function` can request a format from lazy type-alias and type-parameter evaluators. A metaclass examining its prepared namespace can use `annotationlib.get_annotate_from_class_namespace` before the class exists. [PEP 649](https://peps.python.org/pep-0649/) · [PEP 749](https://peps.python.org/pep-0749/) · [Annotation library](https://docs.python.org/3.15/library/annotationlib.html) · [Type hints](https://docs.python.org/3.15/library/typing.html#typing.get_type_hints)

`type Packet = Header | Fragment` supplies a runtime alias object. It can defer resolving `Header` and `Fragment`, but it cannot stand directly as the second argument to `isinstance`. The resolved runtime union of concrete classes can be used there, and a subscripted generic such as `list[int]` cannot check members at runtime. Distinguish source annotations, runtime descriptions, and domain witnesses. That distinction also decides whether framework metadata should inspect a declaration or actually run a constructor. [Type alias statement](https://docs.python.org/3.15/reference/simple_stmts.html#the-type-statement) · [Runtime union types](https://docs.python.org/3.15/library/stdtypes.html#types-union)

## Domain representations, decoding, and elimination

A tagged sum makes cases carry their own fields and gives consumers one place to construct or eliminate each case. An input dictionary with optional `location`, `archive`, and `digest` fields leaves the legal combinations in procedural checks. Two record cases capture the combinations directly. Explicit wire tags preserve interchange independently of source class renames.

```python
from dataclasses import dataclass
from typing import Annotated, assert_never, final

import msgspec

type Offset = Annotated[int, msgspec.Meta(ge=0)]

@final
class Local(msgspec.Struct, frozen=True, kw_only=True, tag="local", tag_field="storage"):
    path: str
    offset: Offset

@final
class Archived(msgspec.Struct, frozen=True, kw_only=True, tag="archive", tag_field="storage"):
    collection: str
    object_name: str
    offset: Offset

type Location = Local | Archived

@dataclass(frozen=True, slots=True)
class OpenMapping:
    path: str
    offset: int

@dataclass(frozen=True, slots=True)
class FetchRange:
    collection: str
    object_name: str
    offset: int

type Read = OpenMapping | FetchRange

def plan(location: Location, /) -> Read:
    match location:
        case Local(path=path, offset=offset):
            return OpenMapping(path, offset)
        case Archived(collection=collection, object_name=name, offset=offset):
            return FetchRange(collection, name, offset)
        case _ as residual:
            assert_never(residual)

read = plan(msgspec.json.decode(
    b'{"storage":"archive","collection":"nightly","object_name":"M51","offset":0}',
    type=Location,
))
```

The codec selects the record type and enforces its field constraints during decoding. A direct `Struct` constructor trusts arguments, so a cross-field invariant required on every construction path belongs in a domain factory, a post-initialization operation, or a representation where it cannot be violated. `final` belongs to static checking and `assert_never` also raises if the residual is reached. The planner can run with no open resources. Its returned sum can drive an asynchronous fetcher, a synchronous reader, or an explanation without putting I/O policy in a constructor. [msgspec tagged unions](https://msgspec.dev/structs#tagged-unions) · [msgspec constraints](https://msgspec.dev/constraints) · [Unreachable code](https://typing.python.org/en/latest/guides/unreachable.html)

`NewType` can distinguish two interchangeable runtime representations statically. A frozen record can establish runtime equality, custom construction, and decomposition. Dataclass equality includes the exact class. Generated ordering follows participating field order and can accidentally conflate a value's sort projection with its identity. Use a separate key function when priority varies by consumer. `copy.replace` models record update and invokes the owner's replacement contract. Freezing the enclosing reference leaves its members subject to their own mutability. [Dataclasses](https://docs.python.org/3.15/library/dataclasses.html) · [Nominal distinctions with NewType](https://typing.python.org/en/latest/spec/aliases.html#newtype) · [Copy and replacement](https://docs.python.org/3.15/library/copy.html)

In 3.15, `MISSING = sentinel("MISSING")` creates an identity marker that can appear in a type expression such as `str | None | MISSING`. Copying preserves identity, and pickle round-trips require an importable module and name. `MISSING` can preserve an existing value, `None` can clear it, and `""` can set an empty string. A missing wire key must carry omission through decoding. An observation `Result[T | None, ReadFailure]` keeps absence a successful case while distinguishing an inability to observe it. [PEP 661](https://peps.python.org/pep-0661/)

`json.loads(data, array_hook=tuple, object_pairs_hook=frozendict)` recursively constructs immutable containers on 3.15. The pairs hook receives duplicate keys before mapping insertion collapses them and takes precedence over `object_hook`. A canonical representation needs an explicit duplicate policy and serialization order. `frozendict` iterates in insertion order, compares independently of order, and hashes only when its members support hashing. The union with `dict` or `frozendict` gives right-hand values precedence. `MappingProxyType` provides a live read-only view of another mapping. A persistent HAMT is an independent representation for versioned point updates that share nodes, while repeatedly freezing a flat builder can repeatedly touch its contents. [JSON decoding hooks](https://docs.python.org/3.15/library/json.html) · [PEP 814](https://peps.python.org/pep-0814/) · [Mapping proxy](https://docs.python.org/3.15/library/types.html#types.MappingProxyType) · [Immutables HAMT implementation](https://github.com/MagicStack/immutables)

## Pull, folds, and effect interpretation

An iterator algebra preserves a continuation over a source. `chain.from_iterable` pulls groups as needed, while `chain(*parts)` expands the outer input before the call. `islice` can stop asking for results without limiting the work required inside one projection. `groupby` exposes adjacent runs over one shared cursor and advancing the outer iterator invalidates earlier runs. `tee` retains a prefix until its slowest branch consumes it. An annotation of `Iterable[T]` permits a one-shot iterator, and replay is a separate contract expressible as an owned snapshot or an iterator factory. [Iterator algebra](https://docs.python.org/3.15/library/itertools.html)

A scan preserves successive states whereas a fold preserves only its final algebra result. The crossing of a rolling budget is a property of adjacent prefix states. `pairwise(accumulate(deltas, initial=0))` makes both states available to the consumer without storing the full prefix history. `next` can find the first crossing without consuming the tail. A grouped reduction can combine summaries in a tree when the operation is associative at the relevant level. Floating-point addition, rounding boundaries, and per-element exceptions can each invalidate that regrouping. `math.fsum` improves float summation accuracy, and the accumulation dtype and order remain part of a scientific contract. The 3.15 helpers `math.fmax` and `math.fmin` select the numeric operand when only one is NaN. Pair them with `isnormal`, `issubnormal`, or `signbit` when finite range, missingness, and signed zero belong to separate cases. [Iterator accumulation](https://docs.python.org/3.15/library/itertools.html#itertools.accumulate) · [Math functions](https://docs.python.org/3.15/library/math.html)

A tree fold supplies each parent with its node and its children's evaluated results. For a DAG, a memoization key chooses whether repeated references share evaluation. Depth and cycle handling remain explicit. Python does not eliminate tail calls, and an unbounded traversal can replace recursive frames with a representation-owned worklist. For dependency execution, `graphlib.TopologicalSorter` takes a predecessor relation. `prepare` establishes the graph, `get_ready` yields currently available nodes, and `done` marks actual completion and can enable dependents. Independent nodes can have several valid orders. Reproducible execution needs an explicit tie-break, and a scheduler owns failure policy independently of the graph traversal. A cycle can coexist with a processable prefix. [TopologicalSorter](https://docs.python.org/3.15/library/graphlib.html) · [Recursion limits](https://docs.python.org/3.15/library/sys.html#sys.getrecursionlimit)

A transducer transforms a reducing step of type `(State, Item) → State`. Mapping precomposes an input projection. Filtering decides whether to invoke the downstream step. One composition can drive a numeric reduction, an indexed collection, or a bounded sink. A step-only protocol cannot finish a partially filled chunk or halt the source at a quota. A complete reducing protocol supplies completion and a distinct termination state, and the driver interprets both. `functools.reduce` supplies an accumulator and a left-fold driver but always drains its iterable until it ends or an exception propagates. Repeated tuple concatenation inside a reduction can copy growing prefixes. A locally owned list builder followed by freezing avoids exposing mutation while preserving linear accumulation. [Reduction semantics](https://docs.python.org/3.15/library/functools.html#functools.reduce)

### Generator control channels

`Generator[Yield, Send, Return]` describes three channels. `yield from source` forwards yielded values, and delegates supported `send`, `throw`, and `close` operations. Its expression result is the delegated iterator's `StopIteration.value`, typically the subgenerator's `return` value. `for` observes the yields and discards the terminal result. `Send` is contravariant. `return checksum` can therefore return a stream summary without inventing a distinguished last item in the stream. Explicitly raising `StopIteration` inside generator code instead triggers PEP 479 translation to `RuntimeError`. Async generators use `async for` or `asend`, and `aclose` provides explicit early finalization. `contextlib.aclosing` keeps that finalization in the same async context as iteration. [PEP 380 delegation](https://peps.python.org/pep-0380/) · [PEP 479 generator termination](https://peps.python.org/pep-0479/) · [Yield grammar](https://docs.python.org/3.15/reference/expressions.html#yield-expressions) · [Async closing](https://docs.python.org/3.15/library/contextlib.html#contextlib.aclosing)

In 3.16a3, a one-record callback and an end policy can describe a pull source directly. `iter(read, stop_value=b"", stop_exception=ArchiveClosed)` stops on the comparison sentinel or the specified exception. `aiter(receive, stop_exception=StreamClosed)` awaits an asynchronous source per step. Use a close condition narrower than general transport failure so truncation remains observable. The awaitable from `anext(iterator, default)` and the async callable adapter's `__anext__` are plain coroutine objects in the alpha, making awaited relationships visible to asyncio call-graph tools. The older sync callable-and-value form already supports `iter(read, b"")`. [3.16 iterator changes](https://docs.python.org/3.16/whatsnew/3.16.html#other-language-changes)

For incremental Zstandard, output and input demand are separate. A capped decompression call can leave internally buffered input, so when `needs_input` is false the driver can request more output with empty input. `eof` marks the current frame and `unused_data` can hold bytes destined for the next frame. A bounded pipeline must limit decompressed output as well as input chunks. `bytearray.take_bytes` offers consumption at the byte-ownership boundary. In the 3.16 alpha `ZSTD_VERSION_INFO` describes the library used at build time, independently of the loaded library version exposed by `zstd_version_info`. [Incremental Zstandard API](https://docs.python.org/3.15/library/compression.zstd.html#compression.zstd.ZstdDecompressor)

### Result composition and resource ownership

`map` transforms a success value. `bind` consumes the success of one fallible operation to choose another. `map_error` translates a failure vocabulary. `sequence` rearranges a collection of results into a result of collected values, and `traverse` incorporates a projection and an evaluation policy. An accumulation of independent faults needs an error combination operation. A dependent computation that requires a successfully parsed header before it can interpret a body uses the first success as an input. A generator-based result builder can use `yield from` to expose this dependency in direct-style syntax. Expression's `@effect.result[T, E]()` controls how result cases interact with the generator's completion and error channels. Ordinary exceptions retain their unwinding behavior unless the interpreter explicitly translates them. [Expression result builder](https://github.com/dbrattli/Expression/blob/v7.0.0/expression/effect/result.py) · [Expression result operations](https://github.com/dbrattli/Expression/blob/v7.0.0/expression/core/result.py)

A pure reservation decision can return a revised allowance or a rejection with required and available capacity. Concurrent application of that decision needs a transaction, compare-and-swap, or serialized owner, because two callers can otherwise evaluate against the same prior allowance. External effects can outlive task cancellation. An idempotency key gives the owning operation a way to identify the same request, while compensation describes a domain action for an effect already committed. Both attach to the interpreter of the operation and its store.

`ExitStack` and `AsyncExitStack` own dynamic cleanup stacks in reverse acquisition order. `pop_all` transfers ownership after acquisition completes. A generator context manager receives a body exception at its yield point and suppresses it if it returns normally rather than reraising. A callback passed to `ExitStack.callback` receives no exception information and cannot suppress it. A registered exit function receives the current exception state and can replace or suppress what later exits see. [Contextlib](https://docs.python.org/3.15/library/contextlib.html)

`except*` partitions an exception group recursively. Several handlers can each consume a different set of leaves, and an unmatched remainder propagates. `ExceptionGroup.split` exposes matched and remaining structures as values. Choose a regular `except` when the unit of recovery is the whole group. CPython 3.14 and later warn about a `return`, `break`, or `continue` that exits a `finally` suite because transfer of control can discard an active exception. [PEP 765](https://peps.python.org/pep-0765/) Python 3.14 permits `except OSError, TimeoutError:` and the analogous `except*` form without parentheses when there is no `as` clause. With a target, write `except* (DecodeError, ValueError) as group:`. `raise ... from cause` retains causal structure when translating an exception at a boundary, while `add_note` preserves the exception's type and attaches diagnostic context. [PEP 654](https://peps.python.org/pep-0654/) · [PEP 758 exception list syntax](https://peps.python.org/pep-0758/) · [PEP 678 exception notes](https://peps.python.org/pep-0678/)

## Structured work, bounded retirement, and isolation

`asyncio.TaskGroup` owns tasks launched inside one lexical extent. A non-cancellation failure cancels siblings and joins them before propagating failures, usually as an exception group. If a per-item rejection should preserve sibling work, make it a result value. The group bounds lifetime. A launch policy separately bounds active work, an input buffer bounds prefetched work, and a retirement policy controls how many completed results can wait behind one slow item.

```python
from asyncio import Task, TaskGroup, timeout_at
from collections import deque
from collections.abc import Awaitable, Callable, Iterable
from itertools import islice

async def deliver_ordered[A, B](
    source: Iterable[A],
    transform: Callable[[A], Awaitable[B]],
    deliver: Callable[[B], Awaitable[None]],
    /,
    *,
    window: int,
    deadline: float,
) -> None:
    cursor = iter(source)
    pending: deque[Task[B]] = deque()

    async def run(item: A, /) -> B:
        return await transform(item)

    async with timeout_at(deadline), TaskGroup() as group:
        pending.extend(group.create_task(run(item)) for item in islice(cursor, window))
        while pending:
            await deliver(await pending.popleft())
            pending.extend(group.create_task(run(item)) for item in islice(cursor, 1))
```

With a positive window and a cheaply advancing source, the next task is admitted only after an ordered delivery returns. A slow first task leaves at most `window - 1` later results waiting. The result store is the deque of tasks, so completed values can be released as they retire. The caller owns source lifetime and controls whether delivery applies durable effects. A blocked delivery consumes capacity and the shared deadline uses the loop's monotonic clock. The scheduler's cancellation can leave earlier deliveries committed. If head-of-line blocking is unacceptable, publish completion order with explicit input indices or strengthen the protocol at the downstream owner. [Task groups and deadlines](https://docs.python.org/3.15/library/asyncio-task.html) · [Executor map buffering](https://docs.python.org/3.15/library/concurrent.futures.html#concurrent.futures.Executor.map)

A coroutine object represents suspended execution, a task schedules it and holds cancellation state, and a future can have a producer other than its waiter. A cancellation request is delivered at an execution checkpoint. Asyncio typically injects one `CancelledError` per request, while an AnyIO cancel scope can deliver repeatedly at checkpoints while cancelled. `Task.cancelling()` reports pending request count. `shield` separates cancellation of a waiter from cancellation of the operation it awaits, so resource cleanup still needs an owner. AnyIO `TaskGroup.start` coordinates readiness through `task_status.started()`. A zero-capacity memory object stream rendezvous pairs producer and consumer, and a `CapacityLimiter` bounds simultaneous borrowers independently of queued tasks. A blocking function already running in a worker thread can outlive the async waiter. AnyIO `to_thread.run_sync(..., abandon_on_cancel=...)` selects that waiting policy. [Asyncio cancellation and shielding](https://docs.python.org/3.15/library/asyncio-task.html#task-cancellation) · [AnyIO cancellation](https://anyio.readthedocs.io/en/stable/cancellation.html) · [Task startup](https://anyio.readthedocs.io/en/stable/tasks.html) · [Streams](https://anyio.readthedocs.io/en/stable/streams.html) · [Worker threads](https://anyio.readthedocs.io/en/stable/threads.html)

`ContextVar` propagation copies bindings, and a mutable value can remain shared through them. `with variable.set(value):` restores the previous binding using the token context manager introduced in 3.14. `asyncio.to_thread` copies the current context into the worker. Later changes to the worker's binding do not flow back. Eager task factories and `create_task(..., eager_start=...)` can execute a coroutine through its first blocking point during creation, changing callback order and whether it ever enters the ready queue. In 3.16a3, `asyncio.run(..., eager_tasks=...)` and `Runner(eager_tasks=...)` configure eager execution at the runner. Code using `capture_call_graph` must distinguish a task's recorded await relationship from an exhaustive causal trace. Yielding from an async generator while it owns a live task group or cancel scope can suspend the owner across consumer code. PEP 789's proposed yield restriction remains a draft. [Context variables](https://docs.python.org/3.15/library/contextvars.html) · [Task scheduling and introspection](https://docs.python.org/3.15/library/asyncio-task.html#introspection) · [3.16 runner setting](https://docs.python.org/3.16/whatsnew/3.16.html#asyncio) · [PEP 789 draft](https://peps.python.org/pep-0789/)

| Execution boundary | Object and scheduling implications |
| --- | --- |
| Async task | Cooperative execution in one loop with shared objects and explicit cancellation |
| OS thread | Shared process state and potentially shared Python references |
| Isolated interpreter | Separate Python runtime state, explicit cross-interpreter object sharing and execution |
| Process | Separate address space, importable work and serialization or shared memory |
| Native kernel | Can execute outside the GIL, with its own aliasing and parallelism contract |

`InterpreterPoolExecutor` runs jobs in separate interpreters on threads and serializes their callable, arguments, and result. `concurrent.interpreters.create_queue` provides specific cross-interpreter sharing and queue semantics. In 3.16a3, the `Interpreter` context manager calls `close` on exit. Process start methods preserve different resources. `spawn` imports into a fresh interpreter, `forkserver` delegates creation, and `fork` duplicates state while only the calling thread survives. From 3.14 no platform uses `fork` by default. A library can accept the application's multiprocessing context. `Executor.map(buffersize=...)` bounds submitted results awaiting yield in input order. The 3.16a3 `multiprocessing.Pool.imap` and `imap_unordered` add `buffersize` for the same outstanding-work dimension with distinct retirement order. In the alpha the `Executor.map` iterator can remain usable after a mapped call raises and can be explicitly closed. [Multiple interpreters](https://docs.python.org/3.15/library/concurrent.interpreters.html) · [Executors](https://docs.python.org/3.15/library/concurrent.futures.html) · [Process start methods](https://docs.python.org/3.15/library/multiprocessing.html#contexts-and-start-methods) · [3.16 futures changes](https://docs.python.org/3.16/whatsnew/3.16.html#concurrent-futures) · [3.16 multiprocessing changes](https://docs.python.org/3.16/whatsnew/3.16.html#multiprocessing)

Free-threaded CPython became an officially supported optional build in 3.14. In 3.15 the official macOS installer includes it by default. `sys.abi_info.free_threaded` identifies the running binary's ABI capability. `sysconfig.get_config_var("Py_GIL_DISABLED")` inspects build configuration and `sys._is_gil_enabled()` reports current process policy. A free-threaded interpreter can activate a GIL when importing an extension without the supporting declaration, or honor `-X gil=0` or `PYTHON_GIL=0` when explicitly configured. PEP 703's implementation includes biased reference counts for object ownership fast paths and shared atomic updates, deferred reference accounting for selected objects, internal container synchronization, and changes to memory reclamation. Refcount values convey neither exclusive ownership nor synchronization. Container coherence also leaves compound invariants to application code. `cache.setdefault(key, produce())` evaluates `produce()` even when a value already exists, and a coherent `cache` or `lru_cache` can still compute concurrent misses twice. A promise installed under a lock and resolved outside it can provide single-flight semantics per key. [Free-threading runtime](https://docs.python.org/3.15/howto/free-threading-python.html) · [PEP 703](https://peps.python.org/pep-0703/) · [PEP 779](https://peps.python.org/pep-0779/) · [Cache concurrency](https://docs.python.org/3.15/library/functools.html#functools.lru_cache)

The 3.15 `threading.serialize_iterator` gives several threads access to one cursor. Each next result belongs to one caller and code inside `next` executes serially. `synchronized_iterator` applies that wrapping at construction. `concurrent_tee` gives every branch its own full stream and retains history according to lag. A work queue, a broadcast with replay, and an independent snapshot have distinct cardinality, retention, and ownership rules. [3.15 iterator synchronization](https://docs.python.org/3.15/library/threading.html#iterator-synchronization)

## Import realization, startup, and structured text

A meta-path finder selects a `ModuleSpec`, the loader can allocate a module through `create_module`, and the interpreter publishes the module in `sys.modules` before `exec_module` initializes it. A cycle can observe partial initialization. Module identity and the time at which its public bindings appear are separate. `reload` reuses a module namespace, and objects already imported elsewhere can continue to refer to an earlier declaration. `__spec__.cached` owns cache metadata in 3.15, which stops setting the legacy module `__cached__` attribute. [Import system](https://docs.python.org/3.15/reference/import.html) · [Reload semantics](https://docs.python.org/3.15/library/importlib.html#importlib.reload) · [3.15 built-in changes](https://docs.python.org/3.15/whatsnew/3.15.html#changed-built-in-types)

In 3.15, `lazy import package` and `lazy from package import member` can bind placeholders in module-scope code. Reading the binding triggers import and resolves it. A lazy `from` import still initializes the source module. The import's failure and top-level effects move to first use, potentially in code outside the importing module. Deferral is unsuitable as the only registration mechanism for plugins discovered by scanning a process-local registry. Discover declared distribution entry points through `importlib.metadata.entry_points` and resolve selected providers explicitly. Explicit lazy imports are restricted to module scope and excluded in scopes where import failure handling must be immediate, including `try` blocks. Star imports are ineligible. Raw namespace dictionaries can expose the placeholders while normal module attribute lookup reifies them. The AST flag `Import.is_lazy` or `ImportFrom.is_lazy` belongs in a source transformation's preservation contract. [PEP 810](https://peps.python.org/pep-0810/) · [3.15 AST imports](https://docs.python.org/3.15/library/ast.html#ast.Import) · [Distribution metadata](https://docs.python.org/3.15/library/importlib.metadata.html#entry-points)

| Control | Boundary |
| --- | --- |
| `__lazy_modules__` | Declares deferrable imports without introducing syntax older parsers reject |
| `-X lazy_imports=normal` | Honors explicit lazy requests and declarative module settings |
| `-X lazy_imports=none` | Forces eager import resolution |
| `-X lazy_imports=all` | Broadens deferral to eligible imports |
| `sys.set_lazy_imports_filter` | Decides per importer, requested name, and fromlist |
| `-X importtime=2` | Reports cache hits in addition to import timings |
| `.start` | Names interpreter-startup callables consumed by `site` |
| `py.typed` | Declares typed package contents to clients of the distribution |

A `.start` line describes a `package.module:callable` invocation. `site` processes path extensions before startup callables. A same-basename `.start` takes over the executable portion of a `.pth` file while path entries still work. Both 3.15.3 and 3.16a3 report executable lines through verbose startup tracing. PEP 829 schedules them to be ignored in 3.18 and 3.19, with warnings scheduled from 3.20. Distribution entry points have a different trigger, at application discovery or loading. `-S` suppresses automatic `site` initialization. [Startup configuration](https://peps.python.org/pep-0829/) · [Tagged startup implementation](https://github.com/python/cpython/blob/v3.16.0a3/Lib/site.py) · [Command-line controls](https://docs.python.org/3.15/using/cmdline.html) · [PEP 561](https://peps.python.org/pep-0561/)

A 3.14+ t-string evaluates interpolated expressions while creating a `Template` and records literal segments, original values, expression text, format specifications, and conversions. Formatting becomes the processor's operation. A diagnostics system can store exact durations as numbers and apply display precision at presentation. A processor that needs empty-segment positions uses `template.strings` and `template.interpolations` in parallel. Iteration omits empty literal segments. `Interpolation.expression` records source text and changes with a source rename, so a stable telemetry ID needs separate representation. Interpolated objects retain ordinary reference identity. Capturing an evolving mapping as an interpolation can therefore make later rendering observe later state. Unlike conversion in `f"…{value!r:>8}"`, the processor must choose to apply the recorded conversion and format. [PEP 750](https://peps.python.org/pep-0750/) · [Template processor API](https://docs.python.org/3.15/library/string.templatelib.html)

In 3.16a3, `re.compile(r"[\p{Lu}&&[^A-Z]]")` matches Unicode uppercase letters outside ASCII `A-Z`. Character sets can nest and use difference `--`, intersection `&&`, and union `||`. The property escapes `\p{...}` and `\P{...}` classify characters. `unicodedata.iter_graphemes` in 3.15 enumerates user-perceived grapheme clusters under Unicode segmentation. Unicode normalization decides code-point equivalence separately, and default UTF-8 mode in 3.15 governs decoding defaults rather than normalization. Specify whether a key indexes bytes, code points, normalized characters, or graphemes. [3.16 regular expression syntax](https://docs.python.org/3.16/library/re.html#regular-expression-syntax) · [Unicode data](https://docs.python.org/3.15/library/unicodedata.html) · [PEP 686](https://peps.python.org/pep-0686/)

In 3.16a3, `csv.reader(converter=...)` and `csv.writer(formatter=...)` permit column-dependent conversion and formatting where the dialect would invoke `float` or `str`. The dialect sniffer now trial-parses candidates, including escape characters and non-ASCII delimiters. Results can change for the same sample, so a declared interchange dialect keeps parsing independent of sampling. On platforms with `iconv` support, `iconv:encoding` selects that backend explicitly. [3.16 CSV changes](https://docs.python.org/3.16/whatsnew/3.16.html#csv) · [3.16 codec changes](https://docs.python.org/3.16/whatsnew/3.16.html#codecs)

## Buffers, object layouts, and working sets

A buffer export grants timed access to a representation. `Py_buffer` describes an address, length, item size, format, dimensions, shape, strides, and optional indirect addressing. A consumer can request narrower conditions such as writable, C-contiguous, or format-aware access. The exporter owns the storage and keeps the requested layout accessible through release. A read-only view limits writes through that view while other aliases can still mutate the exporter. `collections.abc.Buffer` states participation but says nothing about accepted flags. PEP 688 adds Python-level `__buffer__` and `__release_buffer__`. `memoryview` keeps the exporter reachable, so retaining a tiny subview can hold an entire allocation. A small owned copy can have lower long-term memory cost. [Buffer API](https://docs.python.org/3.15/c-api/buffer.html) · [PEP 688](https://peps.python.org/pep-0688/) · [Memoryview](https://docs.python.org/3.15/library/stdtypes.html#memory-views)

```python
backing = bytearray(range(8))
with memoryview(backing).cast("B", shape=(2, 4)) as row_major:
    with row_major[:, 1:3] as columns:
        observed = columns.tobytes()
```

The example needs 3.16a3 multidimensional slicing. `columns` describes shape `(2, 2)` and strides `(4, 1)`. Its traversal reads offsets 1, 2, 5, and 6, so it cannot satisfy a contiguous export of the selected region. `tobytes` explicitly copies its logical contents. Assigning to a writable subview updates shared storage under compatible structure rules. An ellipsis and integer indexes can select and drop axes. `memoryview.cast(..., order="F")` can reinterpret a flat buffer as column-major without copying, and 3.16a3 can flatten an F-contiguous view. Reinterpreting a buffer's layout preserves neither a logical transpose convention nor arbitrary dtype conversion. CPython 3.15 adds `Zf` and `Zd` for native float and double complex formats, independent of the later slicing changes. [3.16 language changes](https://docs.python.org/3.16/whatsnew/3.16.html#other-language-changes) · [3.16 memoryview API](https://docs.python.org/3.16/library/stdtypes.html#memory-views) · [3.15 built-in changes](https://docs.python.org/3.15/whatsnew/3.15.html#changed-built-in-types)

A writable staging buffer may need to hand off an immutable prefix. `bytearray.take_bytes(n)` consumes the first `n` bytes and leaves the remainder. With `n` omitted it drains the buffer, and the implementation can transfer suitable storage to a `bytes` result. Requested region, allocation state, and active exports can limit that option. For a delimiter parser over shared storage, advance a cursor over read-only spans, decide retention at each result, and compact when pinned views permit. Repeatedly deleting a prefix and retaining subviews have distinct memory costs. [Bytearray consumption](https://docs.python.org/3.15/library/stdtypes.html#bytearray.take_bytes)

```python
from collections.abc import Buffer

import numpy as np
from numpy.typing import NDArray

def weighted_rows(
    encoded: Buffer, weights: NDArray[np.float64], /, *, width: int
) -> NDArray[np.float64]:
    rows = np.frombuffer(encoded, dtype="<f4").reshape((-1, width))
    return np.einsum("ij,j->i", rows, weights, dtype=np.float64)
```

The reader commits to little-endian float32 storage with a length divisible by a positive width, and to a weight vector of that width. `frombuffer` interprets the exporter without copying and `reshape` can describe the resulting contiguous view. The contraction requests a float64 accumulator and does not need the full product intermediate of `(rows * weights).sum(axis=1)`. Broadcasting defines logical shapes and does not remove intermediate outputs from chained ufuncs. Basic slicing can share data, advanced indexing copies, and reshape may copy after a layout-changing transform. An algorithm for nearest neighbors over sorted one-dimensional data can use search instead of forming every pairwise difference. For a genuine pairwise reduction, block to bound the temporary working set. DLPack defines device and stream ownership for tensor interchange, while Arrow's C Data Interface supplies columnar buffers and explicit release callbacks. [NumPy frombuffer](https://numpy.org/doc/2.5/reference/generated/numpy.frombuffer.html) · [NumPy views and copies](https://numpy.org/doc/2.5/user/basics.copies.html) · [NumPy einsum](https://numpy.org/doc/2.5/reference/generated/numpy.einsum.html) · [DLPack Python protocol](https://dmlc.github.io/dlpack/latest/python_spec.html) · [Arrow C Data Interface](https://arrow.apache.org/docs/format/CDataInterface.html)

Reference counting, cyclic collection, allocator reuse, and release of resident pages answer different questions. A suspended generator retains frame locals without a cycle. A traceback can retain the failed frame and its inputs. `sys.getsizeof` reports shallow size, while `tracemalloc` attributes traced Python allocations and can compare snapshots. Native memory is only visible when included in the tracing domain. `gc.freeze` moves tracked objects to a permanent generation and can reduce bookkeeping mutations that defeat copy-on-write after `fork`. A slots dataclass can include `weakref_slot=True` when instances need weak references. 3.15 allows `__dict__` and `__weakref__` slots more broadly and allows slots on `tuple` subclasses. 3.16a3 permits weak references to frame objects. A debugger can associate metadata without retaining the frame, but such metadata must also avoid closing over it. `weakref.WeakMethod` handles ephemeral bound method objects, and a callback supplied to `weakref.finalize` must avoid retaining the target through its receiver. 3.16a3's `copyreg.Proxy` lets a reducer describe a weakly referenced target that is held strongly elsewhere in the same pickle, preserving the ownership graph. [GC](https://docs.python.org/3.15/library/gc.html) · [Allocation tracing](https://docs.python.org/3.15/library/tracemalloc.html) · [Weak references](https://docs.python.org/3.15/library/weakref.html) · [3.16 copyreg](https://docs.python.org/3.16/whatsnew/3.16.html#copyreg)

## CPython compilation, specialization, and observability

CPython's PEG parser builds an AST. A soft keyword is recognized in its grammar position, and a PEG cut `~` commits to an alternative. Symbol-table analysis assigns locals, cells, free names, and globals before the compiler builds instructions, optimizes control flow, and assembles code with exception and position metadata. `ast.parse(feature_version=...)` uses the current parser's best-effort older grammar and does not reproduce an earlier VM. An AST can parse successfully and still fail compilation for a scope rule. `ast.PyCF_OPTIMIZED_AST` requests an optimized tree. A `NodeTransformer` must preserve source attribution with `copy_location` and provide required positions before compilation with `fix_missing_locations`. Passing `module` to 3.15 parser and compiler entry points associates warnings with module identity. [CPython compiler internals](https://devguide.python.org/internals/compiler/) · [PEP 617](https://peps.python.org/pep-0617/) · [AST API](https://docs.python.org/3.15/library/ast.html) · [3.15 compilation changes](https://docs.python.org/3.15/whatsnew/3.15.html#changed-built-in-types)

PEP 709 inlines list, set, and dictionary comprehensions. A comprehension still has lexical iteration bindings, and CPython saves and restores displaced outer locals, including on exceptional exit. A generator expression still needs a resumable code object. In 3.16a3, `symtable.symtable(tree, filename, "exec")` accepts an AST and reports `SymbolTableType.INLINED_COMPREHENSION` as a lexical child without implying another compiled function. For an optimized frame in 3.13 and later, `frame.f_locals` supplies a write-through proxy and `locals()` supplies a new snapshot on each call. Tools can inspect `co_lines()` or `co_positions()` and should account for instructions with unavailable source positions. [PEP 709](https://peps.python.org/pep-0709/) · [PEP 667](https://peps.python.org/pep-0667/) · [Code objects](https://docs.python.org/3.15/reference/datamodel.html#code-objects) · [3.16 symbol table](https://docs.python.org/3.16/whatsnew/3.16.html#symtable)

In a warmed function evaluating `[sample + 1 for sample in counts]`, `dis.get_instructions(fn, adaptive=True)` exposes runtime instruction choices. Depending on the build and history, representative forms include `LOAD_FAST_AND_CLEAR` for a displaced comprehension variable, `FOR_ITER_TUPLE` for tuple traversal, and `BINARY_OP_ADD_INT` for exact integer addition. Quickening selects instruction forms with inline caches and type or dictionary guards. Replacing a class member or changing operand types can invalidate an assumption. An immediate method call may omit allocating a bound-method object, whereas storing `fn = obj.method` retains a bound receiver. `vectorcall` can pass argument pointers and keyword names separately and omit transient tuple and dictionary construction. A disassembly describes the chosen implementation, including code that tracing could perturb, rather than a source-level ABI. [PEP 659](https://peps.python.org/pep-0659/) · [Disassembly](https://docs.python.org/3.15/library/dis.html) · [Tagged instruction source](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c) · [PEP 590 vectorcall](https://peps.python.org/pep-0590/)

| Execution mechanism | Selection and effect |
| --- | --- |
| Tier-one adaptive interpreter | Guards specialized bytecodes using runtime observation |
| Tail-call interpreter | Uses C tail calls for opcode dispatch, preserving Python frame semantics |
| Tier-two optimizer | Traces micro-operations and records guards and side exits |
| Experimental JIT | Copies compiled native stencils and patches operands and branch targets |
| `sys.monitoring` | Enables tool-scoped callbacks globally or per code object |
| `profiling.sampling` | Samples thread stacks and can capture async call relationships |
| `profiling.tracing` | Deterministically traces calls and changes execution cost accordingly |

`--with-tail-call-interp` selects a supported C dispatch implementation. Official Windows 64-bit binaries use it in 3.15. It leaves Python recursion depth and call semantics unchanged. The 3.15 experimental JIT traces actual execution paths, supports broader operations and control flow, and performs basic register allocation before native generation. LLVM 21 is used to generate stencils when building the JIT. `--enable-experimental-jit=yes` or `yes-off` configures a compatible source build, and the latter needs runtime opt-in through `PYTHON_JIT=1`. `sys._jit.is_available()`, `is_enabled()`, and `is_active()` distinguish binary capability, process configuration, and execution state. An `is_active()` branch within a hot loop becomes part of what the optimizer observes. CPython 3.15 enables frame pointers on supported configurations under PEP 831 and the JIT adds selected native unwinding support. [CPython JIT build and operation](https://github.com/python/cpython/blob/v3.15.3/Tools/jit/README.md) · [3.15 experimental JIT changes](https://docs.python.org/3.15/whatsnew/3.15.html#upgraded-experimental-jit-compiler) · [PEP 831](https://peps.python.org/pep-0831/) · [Interpreter JIT API](https://docs.python.org/3.15/library/sys.html#sys._jit)

Sampling CPU time and sampling wall time answer different questions. A blocked coroutine, runnable Python frame, and active native worker can all appear differently according to sampling mode and tool. `profiling.sampling` in 3.15 can attach to a process or run a workload under observation, and `profiling.tracing` replaces the deterministic call-tracing implementation historically exposed by `cProfile`. `sys.monitoring.set_local_events` can restrict `PY_START`, `PY_RESUME`, `PY_YIELD`, `PY_RETURN`, or branch events to selected code objects. Returning `DISABLE` from a supported local callback can stop repeat notifications at that location until events restart. [PEP 799](https://peps.python.org/pep-0799/) · [Monitoring events](https://docs.python.org/3.15/library/sys.monitoring.html) · [Profiling package](https://docs.python.org/3.15/library/profiling.html)

## Native extensions, lifetime, and ABI

An asynchronous native decoder owns four independent things. Its Python callback needs an owned reference, its thread must attach to the intended interpreter, its input layout needs a live buffer export, and its configuration belongs to a module instance. A borrowed element from a shared list can be removed by another thread before a subsequent `Py_INCREF`. Acquire a strong reference with `PyList_GetItemRef` or `PyDict_GetItemRef` when applicable, and hold a critical section around grouped access such as `PyDict_Next` on a mutable free-threaded dictionary. A buffer pins layout and permits mutation as specified by its exporter, so a thread reading those bytes concurrently needs immutable ownership or synchronization. Native work can detach through `Py_BEGIN_ALLOW_THREADS`. Access to Python objects and callbacks needs the correct attached state even on a free-threaded build. [Free-threaded extension guide](https://docs.python.org/3.15/howto/free-threading-extensions.html) · [C API thread state](https://docs.python.org/3.15/c-api/init.html) · [Buffer release](https://docs.python.org/3.15/c-api/buffer.html)

`Py_mod_exec` with `PyModule_GetState` supports per-module state, and `PyType_FromModuleAndSpec` associates a heap type with its owner. `Py_mod_multiple_interpreters` describes interpreter compatibility. `Py_mod_gil` declares whether GIL protection is required. An isolated module can still race with itself when its instance is shared across threads, and a synchronized process-global can still violate interpreter isolation. With PEP 788 in 3.15, a native callback can keep a `PyInterpreterView` without extending the interpreter lifetime. `PyThreadState_EnsureFromView` can return failure during shutdown and supplies a token to balance successful entry with `PyThreadState_Release`. A `PyInterpreterGuard` deliberately delays finalization while held. Choose a guard only where the integration can guarantee eventual release. [Extension isolation](https://docs.python.org/3.15/howto/isolating-extensions.html) · [PEP 788](https://peps.python.org/pep-0788/)

The Limited API controls use of source interfaces and the Stable ABI controls permitted compiled dependencies across compatible minor versions and platforms. `Py_LIMITED_API` targets `abi3`. `Py_TARGET_ABI3T` targets the free-threaded Stable ABI from 3.15 and makes `PyObject` and several other structures opaque. Source compatible with both can produce an artifact for both when it obeys the common ABI contract. `PyModExport_<name>` returns unified `PySlot` metadata and can specify `Py_mod_abi` to declare compatibility to the loader. A wheel tag must describe the actual binary and dependency contract, including platform constraints. `PyUnstable_*` functions have explicitly weaker stability than the normal public C API. [Stable ABI](https://docs.python.org/3.15/c-api/stable.html) · [PEP 803](https://peps.python.org/pep-0803/) · [PEP 793](https://peps.python.org/pep-0793/) · [PEP 820](https://peps.python.org/pep-0820/) · [Wheel tags](https://packaging.python.org/en/latest/specifications/platform-compatibility-tags/)

The native builder pattern separates mutation of unpublished storage from transfer of a finished Python object. In 3.15, `PyBytesWriter_Create`, `PyBytesWriter_Finish`, and `PyBytesWriter_Discard` own the buffer life cycle under that pattern. In 3.16a3, `PyListBuilder` avoids repeated list locking before publication. `PyListBuilder_AppendSteal` transfers its reference even on failure, while `PyListBuilder_Append` leaves the caller's reference owned by the caller. `PyDict_AsFrozenDictAndClear` consumes the entries of a dictionary builder into a frozen result on success. `PyUnicodeWriter` becomes available in the Limited API. `PyType_ClearCache` is a no-op in the alpha after the implementation moved to per-type caches. `Py_GetConstant` gains identifiers for types so compiled code can access them without depending on a global object's static layout. The minimum supported interpreter and target ABI govern availability of each symbol. [PEP 782 bytes writer](https://peps.python.org/pep-0782/) · [3.16 list builder](https://docs.python.org/3.16/c-api/list.html#list-builder-api) · [3.16 dictionary API](https://docs.python.org/3.16/c-api/dict.html) · [3.16 C API changes](https://docs.python.org/3.16/whatsnew/3.16.html#c-api-changes)

The alpha's `ctypes.util.struct` and `wrap_dll_function` derive native declarations from annotations and signatures. Layout, dispatch convention, and ownership still come from the native ABI. A C struct with platform-specific alignment needs a corresponding declared layout. The libffi version information requires libffi 3.5 or newer. [3.16 ctypes](https://docs.python.org/3.16/whatsnew/3.16.html#ctypes)

3.16a3 also adds build paths for tvOS, watchOS, and visionOS outside the formal platform tiers, and moves `uuid.uuid4` and `uuid.uuid7` generation to C. Those platform, build, and implementation changes are independent of 3.16 syntax availability. [3.16a3 release details](https://www.python.org/downloads/release/python-3160a3/) · [PEP 11 platform support](https://peps.python.org/pep-0011/)
