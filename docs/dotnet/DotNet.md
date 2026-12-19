# C# and .NET

## Compiler-recognized representations

C# 15 exposes an important distinction between a language protocol and its default representation. A type can participate in union conversions and exhaustive type patterns through a compiler-recognized shape while retaining its own layout. A generated `union ReadingDecision(Accepted, Rejected)` stores boxed structs in an `object?` field. The custom union below keeps both payloads unboxed and lets the same switch express domain coverage. In this shape, the public constructors are the case declaration, `Value` is the general view, and typed accessors are a specialization of the pattern protocol. No handwritten visitor table or application-level tag dispatch escapes the type.

```csharp
using System;
using System.Runtime.CompilerServices;

public readonly record struct Accepted(float Calibrated);
public readonly record struct Rejected(int InstrumentCode);

[Union]
public readonly struct ReadingDecision
{
    private enum Kind : byte { Empty, Accepted, Rejected }

    private readonly Kind _kind;
    private readonly float _calibrated;
    private readonly int _instrumentCode;

    public ReadingDecision(Accepted value) =>
        (_kind, _calibrated, _instrumentCode) = (Kind.Accepted, value.Calibrated, default);

    public ReadingDecision(Rejected value) =>
        (_kind, _calibrated, _instrumentCode) = (Kind.Rejected, default, value.InstrumentCode);

    public object? Value => _kind switch
    {
        Kind.Accepted => new Accepted(_calibrated),
        Kind.Rejected => new Rejected(_instrumentCode),
        _ => null,
    };

    public bool HasValue => _kind is Kind.Accepted or Kind.Rejected;

    public bool TryGetValue(out Accepted value)
    {
        value = new Accepted(_calibrated);
        return _kind is Kind.Accepted;
    }

    public bool TryGetValue(out Rejected value)
    {
        value = new Rejected(_instrumentCode);
        return _kind is Kind.Rejected;
    }
}

public static class ReadingDecisions
{
    public static float? Calibrated(ReadingDecision decision) => decision switch
    {
        Accepted(var value) => value,
        Rejected => null,
        null => throw new InvalidOperationException("Uninitialized reading decision."),
    };
}
```

`ReadingDecision decision = new Accepted(0f)` represents a valid zero. `default(ReadingDecision)` reaches the separate empty arm. The public `Value` view boxes a present value. The typed arms and null pattern use `TryGetValue` and `HasValue` respectively. A new public one-parameter case constructor changes the compiler's case set, so recompiling a named-arm consumer exposes the missing handling. A catch-all would suppress that signal. Keep the synthesized representation when case allocations and boxed storage are acceptable. Custom layout pays back when values cross a hot allocation-sensitive boundary and the constructors, typed accessors, and object view can maintain identical case semantics. [C# 15 custom union pattern and lowering](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/union).

| Compiler-recognized shape | Structural degree of freedom |
| --- | --- |
| Basic union pattern | Gives user-defined storage union conversions and exhaustive type patterns |
| Non-boxing union access pattern | Allows individual type patterns to bypass object projection through the matching overload |
| `closed` hierarchy | Gives exhaustiveness to a class family that needs identity, inheritance, and shared members |
| Collection builder pattern | Gives target-typed collection expressions a builder-owned representation |
| Handler conversion | Places interpolation preparation and conditional hole evaluation under a typed call's control |
| Awaitable and builder patterns | Let a result or its method builder specialize suspension and completion under compiler contracts |
| Ref-like implementer and anti-constraint | Permit a generic capability to admit stack-only representations without boxing or extending their escape |

## C# 15 and the compiler frontier

| Construct | Status and mechanism | Design consequence |
| --- | --- | --- |
| `union` declaration | C# 15, synthesized value type with a case constructor per supplied type | Default storage is `object?`, so value-type cases can allocate when boxed |
| Union conversion | C# 15, binds the applicable public creation member | Source types applicable to multiple cases can make the implicit conversion ambiguous |
| Union null pattern | C# 15, inspects contents through `HasValue` or `Value` | An initialized nullable union, an empty union, and a present non-null case merit separate reasoning |
| `[Union]` | C# 15 protocol for author-defined representation | Constructor overloads define cases, and the compiler relies on the author's behavioral invariants |
| `IUnion` | .NET 11 type used by generated unions | A compile target needs the requisite reference API as well as compiler support |
| `TryGetValue(out Case)` | Optional custom union access pattern | Enables type patterns to inspect value-type cases without going through the boxing `Value` access path |
| `closed` | C# 15 modifier for classes and record classes | Direct children are confined to the declaring assembly, so client switches can cover the known alternatives |
| Closed hierarchy exhaustiveness | C# 15 compiler analysis | A matching direct child covers its descendants. Incompletely covering a child with guarded arms can still leave a hole |
| Extension indexer | C# 15 extension block with a named receiver and `this[...]` | Accessor binding depends on the compile-time receiver and imported scope |
| Collection expression argument list | C# 15 first-position `with(...)` supplies constructor or factory arguments | Comparers and capacities become construction inputs with normal overload resolution |
| Non-virtual static interface member | C# 15 permits this member even on older runtimes lacking default-interface-implementation support | Direct calls on the interface work separately from constrained static virtual dispatch |
| Labeled `break` | C# 15 names an enclosing labeled loop or switch statement | Direct exit preserves structured cleanup and removes a cross-loop sentinel |
| Labeled `continue` | C# 15 names an enclosing labeled loop | Continuation resumes the selected loop's iteration mechanism |
| `safe` modifier | Preview, compilation rules distinguish safety obligations of external calls and certain fields | Annotation concerns memory-safety obligations. The native contract still determines pointer validity |
| `unsafe(expression)` | C# memory-safety preview, `LangVersion=preview` and `AllowUnsafeBlocks` | Establishes a lexical unsafe context where an unsafe block is syntactically unavailable |
| `updated-memory-safety-rules` | Preview compiler feature flag | Adds caller obligations to requires-unsafe members beyond the preview grammar and pointer relaxations |
| `MemorySafetyRulesAttribute` | Emitted by the compiler for assemblies using the updated rules | Safety semantics can cross an assembly boundary through metadata |
| Runtime Async | Opt-in .NET 11 preview through `Features=runtime-async=on` | Changes lowering and execution of supported async methods. The target runtime has to support the new IL contract |

[C# 15 release reference](https://learn.microsoft.com/en-us/dotnet/csharp/whats-new/csharp-15), [.NET 11 Runtime Async](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/runtime#runtime-async).

### C# 16 design and active Roslyn work

| Feature | Status observed December 19, 2026 | Scope |
| --- | --- | --- |
| Dictionary expressions | Roslyn feature branch | Key-value construction syntax and dictionary-target semantics |
| Null-conditional await | Roslyn feature branch | Awaiting an operand that can be absent, with explicit null-aware semantics |
| Chained relational comparison | Roslyn feature branch | Binding and evaluation of multiple ordered relational operands |
| Target-typed static member access | Roslyn feature branch | Resolving a static member from a target type supplied by surrounding context |
| Relaxed modifier ordering | Roslyn feature branch | Declaration grammar and modifier placement |
| Compound assignment in initializers | Roslyn feature branch | Applying update semantics to a member during initialization |
| Extension members on typeless receivers | Roslyn feature branch | Target typing at an extension-member binding site before a receiver has a standalone type |
| Runtime Async Streams | Roslyn feature branch | Runtime-assisted suspension for async iterator execution, a distinct work item from Runtime Async methods |
| Extension constants | Roslyn feature branch | Constant values attached through extension declarations and their compile-time resolution |
| Type parameter inference from constraints | Roslyn implementation in progress | Inferring constraints' dependent types instead of requiring all of them in ordinary argument positions |
| Closed enums | C# 16 design focus | Restricting the set of representable or covered enum values, subject to the design's conversion and flags rules |
| Unsafe evolution | Preview already merged with multirelease design activity | Changes pointer operations, caller obligations, and further memory-safety work over multiple releases |

An SDK version identifies a build. Roslyn feature branches and design focus do not establish feature availability in that build. The published C# 15 list and the live Roslyn working set answer separate questions. [C# 16 design focus](https://github.com/dotnet/csharplang/discussions/10276), [Roslyn working set](https://github.com/dotnet/roslyn/blob/main/docs/Language%20Feature%20Status.md#working-set-c).

## Compiler and execution boundaries

On December 19, 2026, the newest general release is **C# 15**, **.NET SDK 11.0.101**, and **.NET runtime 11.0.1**. C# 15 is the default for `net11.0` in that SDK. Microsoft's December 18 Apple silicon .NET 12 daily artifacts are SDK **12.0.100-alpha.1.26618.118** and runtime **12.0.0-alpha.1.26618.118**. Alpha SDK availability and Roslyn feature-branch status are separate facts. [Microsoft .NET downloads](https://dotnet.microsoft.com/en-us/download/dotnet), [.NET 11.0.1 release notes](https://github.com/dotnet/core/blob/main/release-notes/11.0/11.0.1/11.0.1.md), [December 18 SDK artifact](https://ci.dot.net/public/Sdk/12.0.100-alpha.1.26618.118/dotnet-sdk-12.0.100-alpha.1.26618.118-osx-arm64.tar.gz), [December 18 runtime artifact](https://ci.dot.net/public/Runtime/12.0.0-alpha.1.26618.118/dotnet-runtime-12.0.0-alpha.1.26618.118-osx-arm64.tar.gz).

| Mechanism | Consequence for a distributed library |
| --- | --- |
| `LangVersion` | Selects compiler grammar and semantic rules. Does not supply the reference types or runtime support required by a particular lowering |
| Target framework moniker | Selects an API contract. A newer SDK can compile against an older framework's reference assemblies |
| SDK feature band | The feature band combines major/minor with the SDK patch component rounded to the hundreds position. Runtime patches follow their own version line |
| Runtime framework resolution | Selects effective execution runtime under host and runtime-configuration policy |
| Assembly reference contract | Availability includes compiler-required types, such as `UnionAttribute` and `IUnion` for synthesized C# 15 unions |
| Static interface implementation support | The C# 15 relaxation concerns nonvirtual static members. Virtual static dispatch and default interface implementations still depend on runtime support |
| `RuntimeIdentifier` | Variants of runtime and native assets can change deployment semantics under the same target framework |

[Language versioning](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/configure-language-version), [SDK and runtime selection](https://learn.microsoft.com/en-us/dotnet/core/versions/selection), [C# 15 runtime compatibility](https://learn.microsoft.com/en-us/dotnet/csharp/whats-new/csharp-15).

## Binding, inference, and metadata

| Construct | Binding or runtime rule | Consequence |
| --- | --- | --- |
| `where T : IFoo<T>` | Self-referential nominal constraint | Constrained calls can access type-supplied static behavior |
| `allows ref struct` | Anti-constraint expands admissible arguments | Generic method body must obey ref safety even for an unknown instantiation |
| `where T : unmanaged` | Recursive unmanaged field constraint | Does not establish that a native ABI lays out or marshals the type identically |
| `where T : notnull` | Nullability constraint applied by compiler analysis | Does not exclude a runtime null from oblivious callers |
| `where T : default` | Resolves meaning of unconstrained `T?` in overrides and explicit interface implementations | Does not impose a zeroability or default-value guarantee |
| Method type inference | Computes bounds and fixes type variables from input and output inference | Constraints alone traditionally fail to fix a type absent from input positions, with C# 16 work underway |
| Overload resolution | Chooses the best applicable member after conversions and inference | Adding an overload can change recompilation or cause ambiguity |
| Extension lookup | Searches candidate extension scopes after regular member lookup rules | Changing an import or adding an applicable instance member can change binding |
| Target typing | Supplies a contextual type to lambdas, collection expressions, and other typeless expressions | Removing an explicit target can remove the conversion that makes an expression meaningful |
| User-defined conversion | Resolved statically using permitted source and destination types and conversions | Avoid making two cases reachable through equally preferred conversions |
| `checked` operator declaration | Allows numeric dispatch to select checked behavior | User-defined operator code still determines the result and failure |
| Covariant return | Override may narrow a reference return within the applicable rules | Requires runtime support for the relevant override signature |
| Default interface implementation | Interface supplies bodies for members on supporting runtimes | A call through the interface can reach a body absent from class member lookup |
| Static virtual interface member | Constrained static dispatch with a possible interface default | Allows reusable algorithms to select operations through the witness type |
| `dynamic` | Runtime binding with call-site caches | Overload resolution moves from compiler time to execution |
| Nullable annotation | Compiler and metadata representation of intended nullability | Managed reference representation is unchanged |
| Nullable flow state | Compiler analysis of possibly null values at a program point | Dereference warnings depend on flow facts independently of the declaration spelling |
| `Nullable<T>` | Runtime value type combining value presence and a value type | Boxing a missing value yields null and boxing a present value boxes the underlying value |
| `modreq` and `modopt` | CLI custom modifiers enrich signatures | Metadata-level distinction can affect interoperability even when source spelling appears similar |
| `constrained.` | IL prefix for a constrained call, among its uses value-type interface dispatch | Can avoid boxing where the concrete implementation permits it |
| `callvirt` | IL opcode used in virtual dispatch and some nonvirtual instance calls | Opcode alone does not prove that runtime dispatch remains virtual |
| `MethodImpl` | Metadata association can specify an implementation for a declaration | Used in interface mapping and certain override scenarios |
| Type forwarding | Declaration directs resolution of a type to another assembly | Preserves type identity for a supported assembly move |

[C# language specification](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/language-specification/), [ECMA-335 Common Language Infrastructure](https://ecma-international.org/publications-and-standards/standards/ecma-335/).

## Closed sums and pattern analysis

A telemetry parser's incomplete case specifies the minimum accumulated extent, its malformed case specifies recovery data, and its accepted case owns decoded values. Distinct case types remove the need for a caller to re-interpret correlated nullable fields. Keep ordinary incomplete input distinct from invalid input and default-initialized state. A separate state hierarchy can represent which messages are accepted at a given point in the protocol.

### Closed hierarchy or open capability

Use a closed hierarchy when the alternatives share identity or common behavior. `closed` restricts direct derivation to the declaring assembly and implies `abstract`. A descendant without `closed` or `sealed` can itself be extended. A case pattern for that descendant matches its subtypes. A switch over a nullable closed class can require a separate null arm. [Closed classes and coverage](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/closed).

```csharp
public readonly record struct SensorId(ushort Value);

public closed record class InstrumentState(SensorId Sensor);
public sealed record Offline(SensorId Sensor) : InstrumentState(Sensor);
public sealed record Ready(SensorId Sensor, uint NextSequence) : InstrumentState(Sensor);
public sealed record Faulted(SensorId Sensor, int DeviceCode) : InstrumentState(Sensor);

public static class States
{
    public static bool CanAccept(InstrumentState state, uint sequence) => state switch
    {
        Offline => false,
        Faulted => false,
        Ready { NextSequence: var expected } => sequence == expected,
    };
}
```

A finite input protocol and an open interpreter contract evolve independently. Adding a wire case changes downstream coverage. Adding a transport implementing an existing interpreter interface leaves case analysis unchanged.

### Copy semantics and defaults

Record synthesis preserves each member's equality policy. A record containing an array therefore compares that member by reference, and copying with `with` retains the same array unless replaced. Public `init` setters permit callers to vary fields independently. A causal constraint such as an ordered range belongs in a constructor or a value representation that stores the facts from which both endpoints derive. Every struct supports default initialization, so its zero representation needs an explicit meaning at public boundaries. [Records](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/record).

## Indexers, extensions, and generic math

An extension indexer can reinterpret the coordinates exposed by an existing contiguous view without creating a second nominal wrapper or copying data. Indexed access still binds to a specific receiver and key type at compile time.

```csharp
public readonly record struct ChannelBand(Range Channels);
public readonly record struct SampleBatch(ReadOnlyMemory<float> Interleaved, int Width)
{
    public ReadOnlyMemory<float> this[int row] =>
        Interleaved.Slice(checked(row * Width), Width);
}

public static class SampleProjections
{
    extension(SampleBatch batch)
    {
        public ReadOnlyMemory<float> this[int row, ChannelBand band] =>
            batch[row][band.Channels];
    }
}
```

`batch[row, new ChannelBand(1..^1)]` derives a channel projection within one row. It holds a view over the original data. The producing owner still governs lease duration and other aliases may mutate storage. `Width` is a storage stride and belongs to the batch representation. A projection requiring noncontiguous channels needs a different result type, such as a strided view, an iterator, or a materialized array. [Indexers and range lowering](https://learn.microsoft.com/en-us/dotnet/csharp/tutorials/ranges-indexes).

C# 15 extends the extension-block member set with indexers. Lookup first tries applicable declared instance indexers, then implicit instance indexing. Declared extensions follow. The last fallback is implicit extension indexing through an applicable count or length together with an integer indexer or slice operation. Adding an applicable indexer to a dependency can therefore rebind existing source on recompilation. A public extension indexer on `IEnumerable<T>` can imply cheap access when its implementation must enumerate the prefix. Narrow the receiver to a random-access type when constant-time indexing matters. Use a named prefix operation if walking the sequence is part of the contract. [C# 15 extension indexer binding](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-15.0/extension-indexers.md).

### Value construction and pattern construction

`HashSet<string> accepted = [with(StringComparer.OrdinalIgnoreCase), "temp", "TEMP"];` uses C# 15 collection expression arguments. `with(...)` is the first collection element and supplies constructor or factory arguments. The set retains one case-insensitive key. In `template with { Name = "temp" }`, the other use of `with` performs copying and member assignment. Read both by their target.

A collection expression with a spread eagerly reads its elements. Its target controls the allocation strategy and whether the value is a list, array, span, or builder-created collection. If a caller supplies an infinite sequence, spreading it into a list cannot finish. A list pattern probes a count and positions. A slice binding on an array can allocate a new array, while a span slice is a view. Use property patterns for state and list patterns when positional shape is truly part of the value. [Collection expression semantics](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/collection-expressions), [C# 15 collection arguments](https://learn.microsoft.com/en-us/dotnet/csharp/whats-new/csharp-15#collection-expression-arguments).

### Static, dynamic, and nominal dispatch

Generic math can abstract an operator set independently of the numeric carrier, as well as model mixed operands and result dimensions.

```csharp
using System.Numerics;

public readonly record struct Calibration<T>(T Scale, T Offset)
    where T : IMultiplyOperators<T, T, T>, IAdditionOperators<T, T, T>
{
    public T Apply(T raw) => raw * Scale + Offset;
}

```

`new Calibration<decimal>(0.025m, -2m).Apply(120m)` yields `1m`. `Calibration<double>` uses floating-point operators and a different precision contract. `Calibration<int>` accepts integer coefficients, where a desired fractional factor cannot be expressed. Narrow operator constraints admit vectors and domain quantities independently of the full `INumber<T>` contract. An interface such as `IMultiplyOperators<TSelf, TOther, TResult>` can model unlike operands and results, including a dimensional quantity multiplied by a scalar. `T.CreateChecked`, `T.CreateSaturating`, and `T.CreateTruncating` name conversion policy where available through the numeric constraints. Integer and floating-point arithmetic have different overflow and rounding semantics even under a single generic formula. [Generic math](https://learn.microsoft.com/en-us/dotnet/standard/generics/math).

## Delegates and expression representation

The same lambda can lower to a delegate invocation target or an `Expression<TDelegate>` representation according to context. A provider translating `row => row.Reading >= minimum` can see a comparison, property access, and a closure-field read for `minimum`. The provider's parameterization and translation policy then determines whether that value can vary without regenerating its query. `AsEnumerable()` moves subsequent operations to local enumeration. `Compile()` produces a delegate from a tree. Treat dynamic code capability separately when choosing execution in Native AOT. [Expression trees](https://learn.microsoft.com/en-us/dotnet/csharp/advanced-topics/expression-trees/), [IQueryable](https://learn.microsoft.com/en-us/dotnet/api/system.linq.iqueryable).

### Closures and dispatch

A capturing lambda can keep a shared written variable and the objects reachable from it alive. Capture is of a variable, so observing a later write is possible. A `static` lambda excludes enclosing captures. It can still read mutable static state. Delegate creation, allocation of a closure, indirect invocation, and inlining are separate phenomena. A compiler can cache some noncapturing delegates or method groups, and runtime optimizations can reduce some dispatch overhead. A single call site can acquire or eliminate multiple costs independently.

A custom delegate exposes byref parameter modes and permits a ref-like value when its signature and generic constraints admit one. A type-parameter witness moves invocation to a constrained call and can retain a struct receiver. Delegate variance concerns compatible reference conversions. Capture and effect behavior sit outside that variance contract. [Delegates](https://learn.microsoft.com/en-us/dotnet/csharp/programming-guide/delegates/), [Lambda expressions and captures](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/lambda-expressions).

### Expression tree lowering

Modern C# syntax does not all fit the expression tree format. Compiler restrictions cover switch expressions, async lambdas, many pattern forms, ref-like values, and more. A manual expression factory can use some node kinds whose direct C# spelling is restricted. A database provider can additionally refuse a valid node. Use a small domain predicate language when users author dynamic filters. An interpreter maps its permitted cases to provider-specific code. An independent in-memory interpreter can share meaning while respecting differences such as SQL null logic, collation, and numeric coercion. [Expression tree restrictions](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/expression-tree-restrictions).

A predicate composer must use the same `ParameterExpression` object throughout the final body. Two different lambda parameters named `row` are distinct nodes. A visitor that replaces the right lambda's parameter with the left lambda's parameter can combine with `Expression.AndAlso`. A provider may reject `Expression.Invoke` even though the tree can run locally. For a closed filter vocabulary, a fold over an AST can build the entire tree using one parameter from the start. Empty conjunction is true and empty disjunction is false. Those identities are decisions in the algebra and avoid special translations downstream.

## Final encodings and typed interpretations

A closed union gives an initial encoding of a rule language. Each constructor builds data that an interpreter folds. Final encoding abstracts over the operations that a rule can invoke. The program chooses features through its algebra, while each interpreter chooses the representation of numbers and conditions. The same policy computes a Boolean directly or builds a provider-visible expression tree. An evaluator never constructs or traverses a rule AST. Final encoding sacrifices easy inspection and serialization of arbitrary authored rules. Add a reifying interpreter where those capabilities matter, or make a closed AST the persisted source of truth and compile it into a final algebra at execution.

```csharp
using System;
using System.Linq.Expressions;

public readonly record struct Observation(double Signal, double Baseline);

public interface IDeviation<TNumber, TTest>
{
    TNumber Signal { get; }
    TNumber Baseline { get; }
    static abstract TNumber Literal(double value);
    static abstract TNumber Subtract(TNumber value, TNumber baseline);
    static abstract TTest Less(TNumber left, TNumber right);
    static abstract TTest Or(TTest left, TTest right);
}

public static class Review<TAlgebra, TNumber, TTest>
    where TAlgebra : struct, IDeviation<TNumber, TTest>
{
    public static TTest Outside(TAlgebra context, double lower, double upper) =>
        Outside(TAlgebra.Subtract(context.Signal, context.Baseline), lower, upper);

    private static TTest Outside(TNumber residual, double lower, double upper) =>
        TAlgebra.Or(
            TAlgebra.Less(residual, TAlgebra.Literal(lower)),
            TAlgebra.Less(TAlgebra.Literal(upper), residual));
}

public readonly record struct Scalar(Observation Row) : IDeviation<double, bool>
{
    public double Signal => Row.Signal;
    public double Baseline => Row.Baseline;
    public static double Literal(double value) => value;
    public static double Subtract(double value, double baseline) => value - baseline;
    public static bool Less(double left, double right) => left < right;
    public static bool Or(bool left, bool right) => left || right;
}

public readonly record struct NumberNode(Expression Node);
public readonly record struct TestNode(Expression Node);

public readonly record struct Provider(ParameterExpression Row)
    : IDeviation<NumberNode, TestNode>
{
    public NumberNode Signal => Read(static row => row.Signal);
    public NumberNode Baseline => Read(static row => row.Baseline);
    public static NumberNode Literal(double value) => new(Expression.Constant(value));
    public static NumberNode Subtract(NumberNode value, NumberNode baseline) =>
        new(Expression.Subtract(value.Node, baseline.Node));
    public static TestNode Less(NumberNode left, NumberNode right) =>
        new(Expression.LessThan(left.Node, right.Node));
    public static TestNode Or(TestNode left, TestNode right) =>
        new(Expression.OrElse(left.Node, right.Node));

    private NumberNode Read(Expression<Func<Observation, double>> selector) =>
        new(Expression.MakeMemberAccess(Row, ((MemberExpression)selector.Body).Member));

    public Expression<Func<Observation, bool>> Lambda(TestNode test) =>
        Expression.Lambda<Func<Observation, bool>>(test.Node, Row);
}
```

`Review<Scalar, double, bool>.Outside(new Scalar(new Observation(12.4, 10)), -1, 2)` yields true. Instantiate `Provider` with a fresh observation parameter and pass it to `Review<Provider, NumberNode, TestNode>` with the same limits. Its `Lambda` uses that exact parameter object. The provider sees the subtraction and the two comparisons as standard nodes rather than a call to `Review.Outside`. The selector is locally constrained to direct member access. A general selector would require parameter substitution. Numeric and test nodes are distinct nominal values, so a Boolean tree cannot become a numeric expression through the algebra.

The AST contains two references to the residual node. Reusing an expression object does not introduce a provider-visible let-binding or guarantee common-subexpression elimination. The scalar algebra computes the residual once as an argument. Its Boolean operands are eager because C# evaluates method arguments before `Or`; the tree interpreter embeds a short-circuit node. Those semantics agree for the total pure comparisons shown. Adding a throwing operand forces a decision about laziness, for example an explicit deferred-right operator plus provider-specific translation, or a restriction that both operands must be total. NaN, nullable columns, and provider numeric coercions also require an agreed equivalence domain.

| Structure | Consequence |
| --- | --- |
| Initial encoding | Closed C# 15 union supplies inspectable typed syntax and exhaustive interpretation |
| Final encoding | Static abstract algebra methods express capabilities and vary the representation chosen by each implementation |
| Reification | An interpreter reconstructs inspectable syntax, allowing persistence or rewriting of a program that otherwise stays abstract |
| Defunctionalization | Closed data cases replace an open callable set, making replay and transport possible at the cost of a finite operation vocabulary |
| Representation polymorphism | Number, test, or state representations vary by interpreter while a single semantic program retains its own shape |
| Constrained specialization | A concrete struct algebra can enable direct dispatch and inlining when compiled for a concrete instantiation |
| Typed provider lowering | Methods return supported expression nodes under a common parameter and domain model |
| Static functional dependency by convention | The generic algebra, number and test types are related by constraints. C# 15 callers still supply types that normal inference cannot deduce from those constraints alone |
| Expression hygiene | Preserve lexical binding through identity-based substitution and use one consistent row parameter |

[Static virtual interface members](https://learn.microsoft.com/en-us/dotnet/csharp/advanced-topics/interface-implementation/static-virtual-interface-members), [Expression trees](https://learn.microsoft.com/en-us/dotnet/csharp/advanced-topics/expression-trees/).

## Consumer composition and fusion

A transducer transforms a reducer while remaining independent of the reducer's final result. A mapping transducer supplies the projection before calling the next reducer. A filtering transducer either delegates or returns the previous state. A product reducer combines unrelated consumers in one traversal. A short-circuiting product needs an explicit interpretation of early termination, because one consumer finishing does not imply that the other has sufficient input.

```csharp
public interface IReducer<TState, TItem>
{
    static abstract TState Step(TState state, TItem item);
}

public interface IProjection<TIn, TOut>
{
    static abstract TOut Project(TIn value);
}

public readonly struct Projecting<TMap, TNext, TState, TIn, TOut>
    : IReducer<TState, TIn>
    where TMap : IProjection<TIn, TOut>
    where TNext : IReducer<TState, TOut>
{
    public static TState Step(TState state, TIn item) =>
        TNext.Step(state, TMap.Project(item));
}

public readonly struct Pairing<TLeft, TRight, TState1, TState2, TItem>
    : IReducer<(TState1 Left, TState2 Right), TItem>
    where TLeft : IReducer<TState1, TItem>
    where TRight : IReducer<TState2, TItem>
{
    public static (TState1 Left, TState2 Right) Step(
        (TState1 Left, TState2 Right) state, TItem item) =>
        (TLeft.Step(state.Left, item), TRight.Step(state.Right, item));
}
```

A packet-to-reading projection combined as `Projecting<Decode, Pairing<Statistics, ThresholdCounts, ...>, ...>` decodes each accepted packet once. It forwards the common value into both consumers and holds a product of accumulators. A `Pairing` of two separate projecting reducers would decode twice. Moving the projection out of the product is fusion with a visible operational consequence. Choose generic instantiations once at an outer mode switch when runtime settings select among a finite set of combinations. The hot call can then target a closed reducer shape. A dynamic delegate composition keeps runtime extensibility and can avoid generating code for a large Cartesian product of policies.

| Structure | Constraint and effect |
| --- | --- |
| Product reducer | Computes independent summaries in one traversal, with combined state size |
| Transducer | Transforms a reducer without committing to an input collection or eventual result representation |
| Fused projection | Moves a pure shared decode before paired consumers and removes repeated computation |
| Reducer completion | Provides a terminal operation for buffered or partial state, such as flushing an incomplete batch |
| Early termination algebra | Distinguishes each child's completion so a product combines termination law explicitly |
| Seed identity | Defines empty traversal and, with an associative merge, supports partitioned reduction |
| Parallel reduction | Requires partition-independent combination. Floating-point addition can violate regrouping equivalence |
| Policy specialization | Dispatches once into a concrete generic kernel, trading code size for per-element dispatch opportunities |
| Pull-based iterator fusion | Reduces layers of enumeration where implementation supports it. Generated native code determines actual fusion |
| Materialization boundary | Converts a reusable or deferred sequence into owned data, choosing allocation, reuse, and enumeration time |

## LanguageExt effects and witnesses

The upstream LanguageExt.Core prerelease is `5.0.0-beta-78` on the inspected public NuGet index. Its `K<F, A>` convention models a witness for a type constructor, using C# constraints and static interface members for generic composition. [Upstream NuGet package](https://www.nuget.org/packages/LanguageExt.Core/5.0.0-beta-78), [LanguageExt source](https://github.com/louthy/language-ext).

| Type or operation | Semantic distinction |
| --- | --- |
| `K<F, A>` | Type-constructor witness for generic functor, applicative, or monadic composition |
| `Fin<A>` | Evaluated success or `Error`, distinct from the deferred work producing it |
| `Validation<E, A>` | Applicative combination can accumulate independent failures according to its error algebra |
| `IO<A>` | Deferred effect description run with a particular execution scope |
| `Eff<RT, A>` | Effect with a typed capability environment |
| `FinT<M, A>` | Composes a fallible result inside another effect constructor |
| `ReaderT<Env, M, A>` | Defers environment selection while preserving the underlying effect |
| `Traverse` | Sequences pointwise effects according to the selected applicative's rules |
| `TraverseM` | Sequences a monadic traversal with dependency and short-circuit behavior |
| `Map` versus `Bind` | A pure projection preserves effect shape. A dependent effect is selected and flattened with bind |
| `Bracket` | Models acquire, use, release through a resource scope whose implementation controls exit behavior |

`Bind` ensures a dependent step can receive an earlier success. An applicative combine can gather independent results without imagining a dependency between them. Consider reading region, sample rate, and export format from three independent fields. Accumulate all three error sets before requesting a device whose configuration depends on the validated values. Use monadic traversal for causal ordering and explicit applicative semantics for independent values. Concurrency requires a separate execution policy. An applicative on a collection of validation values and an applicative over asynchronous effects can both be called `Apply` while scheduling completely different work. [LanguageExt README and core design](https://github.com/louthy/language-ext).

A durable export can construct a plan under `IO`, interpret its prepare step against either a filesystem or an object store, and return a separately typed commit result. That staging exposes the point where ownership transfers. Composition of two preparation effects still requires a release behavior if preparation two fails. A retry interpreter can rerun pure preparation or an operation with a durable idempotency identifier. A failed response after commit leaves an uncertain outcome unless the backend can answer by that identifier. `IO` expresses suspension of effects, and the independent replay and resource contracts belong to the operation type.

The higher-kinded encoding lets a generic function name `F` and `A` while asking a `Functor<F>`, `Applicative<F>`, or `Monad<F>` witness to supply behavior. It is useful when an algorithm genuinely works over several containers or effect stacks. A `FinT<IO, A>` represents a failure-bearing result inside an I/O computation and provides composition for that nesting. Choose an explicit `IO<Fin<A>>` if the application has few operations and direct code remains clear. Carry operational policies like interruption or parallelism as their own types or arguments.

## Decision DAGs and evaluation order

Roslyn builds pattern decisions from tests, operations that retrieve values, guards, and target leaves. The compiler can share tests among arms. Arm selection preserves the source priority of matching arms and guards. Observing getter or deconstructor invocation as a program effect makes the code depend on a lowering detail. Guards should carry conditions that depend on a bound value and can fail even after the structural pattern succeeded.

| Construct | Semantic condition | Consequence |
| --- | --- | --- |
| Decision DAG | Pattern tests and evaluations share intermediate decisions | Repeated source subpatterns can be evaluated through a shared node |
| Subsumption | An earlier case already covers the later pattern's values | A broader unguarded arm can make a later arm unreachable |
| Relational pattern | Constant relational operand applied according to pattern type rules | Uses built-in pattern semantics and supplies a range to coverage analysis |
| Extended property pattern | Uses dotted member path in a pattern | Null checks along compatible receiver parts follow the recursive pattern rules |
| Positional pattern | Matches tuple members or resolves deconstruction | Shape comes from a suitable `Deconstruct` member or tuple protocol |
| Guard | `when` adds a Boolean test after the structural pattern | A failed guard permits later arms and affects exhaustiveness |
| Discard pattern | Matches any value | A final discard can conceal a future newly declared case |
| List pattern | Uses count or length and suitable indexing | Operates on shape without asking for an enumerable iterator |
| Slice pattern | Captures or constrains a range inside a list pattern | With a binding, slice implementation controls allocation and aliasing |
| `Deconstruct` extension | Positional extraction can bind an eligible extension | Imports can affect pattern binding |
| Closed branch payload | A record case groups only data valid in that branch | Pattern code has fewer unrelated members to recheck |
| Structural match with type guard | A nested type test couples runtime shape and payload | Match a specific subtype before a broader arm whose domain includes it |

A closed hierarchy models one protocol but can be polymorphic in its children. A sequential decoder that returns a closed result hierarchy can treat every subclass of `Malformed` through an error policy while still distinguishing categories under another nested switch. A union made of `Malformed` and its subclass can become ambiguous at creation sites. Model disjoint semantic cases with separately named types whenever overlapping runtime-type tests would erase the distinction. [C# patterns](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/patterns), [Roslyn decision DAG implementation](https://github.com/dotnet/roslyn/blob/main/src/Compilers/CSharp/Portable/Binder/DecisionDagBuilder.cs).

## Async lowering and continuations

The ordinary async lowering constructs a state machine with a state, an async method builder, and fields for values required after suspension. The await fast path reads `IsCompleted` and gets the result synchronously. On suspension, the state machine records necessary data and registers a continuation. Resumption runs `MoveNext` and obtains the awaiter's result, which can throw. A call to an async method returns a task-like handle and the method's synchronous prefix can run on the caller's thread.

| Mechanism | Contract | Failure or cost |
| --- | --- | --- |
| `GetAwaiter` pattern | Instance or extension returns an awaiter shape | The awaited object need not be `Task` |
| `ICriticalNotifyCompletion` | Adds `UnsafeOnCompleted` | Separate from the builder's execution-context policy |
| `IAsyncStateMachine` | `MoveNext` and `SetStateMachine` for compiler-lowered methods | Lifted locals affect retained data across suspension |
| `AsyncMethodBuilderAttribute` | Selects a compiler-recognized method builder | Method-level selection and task-like type requirements depend on the supported form |
| `Task<T>` | Reference object for an operation with a result | Can be awaited multiple times once obtained |
| `ValueTask<T>` | Struct that can hold a result, task, or versioned source reference | Use single-consumption rules when the source backing is unknown |
| `IValueTaskSource<T>` | Reusable operation contract with operation token | Misusing an old token risks observing the wrong operation or failing |
| `ManualResetValueTaskSourceCore<T>` | Implements source machinery used by reusable awaitables | Single ownership, reset, and completion ordering remain producer responsibilities |
| `ConfigureAwait(false)` | Lets an await avoid trying to resume on the captured context/scheduler where applicable | Does not guarantee a thread switch or suppress execution-context flow |
| `ExecutionContext` | Carries logical ambient data over async execution | `AsyncLocal<T>` can incur context changes and retain objects |
| `TaskCompletionSource<T>` | Producer-controlled task completion | Use `TrySet*` under racing completion paths |
| `RunContinuationsAsynchronously` | Prevents completion from directly invoking registered continuations inline where applicable | Can prevent user continuations running within a producer's lock |
| `Task.WaitAsync` | Bounds the caller's wait with timeout or token | The original operation continues unless its own cancellation contract is exercised |
| `OperationCanceledException` | Exception expresses observed cooperative cancellation | Preserve the relevant token when cancellation identity matters |
| `CancellationTokenRegistration` | A disposable callback registration | Already-canceled tokens can cause synchronous registration callbacks |
| `CancellationTokenSource.CreateLinkedTokenSource` | Derived cancellation source for several tokens | Dispose it to release registrations on the source tokens |

### Runtime Async V2

For .NET 11, `<Features>runtime-async=on</Features>` opts project code targeting `net11.0` into Runtime Async. The BCL builds its own participating code with the feature. `EnablePreviewFeatures` is unnecessary for this opt-in. Current documentation gives `<UseRuntimeAsync>false</UseRuntimeAsync>` as the project-level opt-out and records removal of the older `DOTNET_RuntimeAsync` and `UNSUPPORTED_RuntimeAsync` controls. CoreCLR and Native AOT support matter separately from Mono and the workload's execution engine. [Runtime Async configuration and behavior](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/runtime#runtime-async), [Runtime Async implementation tracking](https://github.com/dotnet/runtime/issues/109632).

| Term | Runtime-managed suspension detail |
| --- | --- |
| Runtime Async IL contract | The method uses a special execution contract so the runtime can manage async continuations over the method |
| Runtime Async V2 | .NET 11 revision with runtime-side execution and cross-toolchain work |
| Async variant | Specialized execution form used to participate in the Runtime Async calling convention |
| Transparent await | Runtime helper semantics expose task completion to an optimizer and can simplify a completed-task await path |
| Tail await optimization | Eligible await-and-return paths can bypass unnecessary continuation work |
| Async tiering | Runtime async variants can be tiered and optimized independently as methods become hot |
| Async covariant return thunk | Adapts a `Task<T>` override to the `Task` caller convention in the supported Runtime Async path |
| Async stack reconstruction | Profiler/debugger live stacks can show logical methods with less state-machine infrastructure |
| Async ReadyToRun | Crossgen2 can precompile supported Runtime Async methods and inline supported fast paths |
| Runtime Async Streams | Separate Roslyn work in progress. Conventional `IAsyncEnumerable<T>` remains an established library protocol |

[Runtime async code generation design](https://github.com/dotnet/runtime/blob/main/docs/design/coreclr/botr/runtime-async-codegen.md), [.NET 11 runtime preview 7 optimizer changes](https://github.com/dotnet/core/blob/main/release-notes/11.0/preview/preview7/runtime.md).

## Streaming and backpressure

| Mechanism | Ownership or scheduling rule | Consequence |
| --- | --- | --- |
| `[EnumeratorCancellation]` | Compiler associates an async iterator parameter with enumeration cancellation | A token supplied by `WithCancellation` can reach the iterator body |
| `MoveNextAsync()` | Returns the next-item or completion result through `ValueTask<bool>` | Consume one move before starting another on the same enumerator |
| `ConfiguredCancelableAsyncEnumerable<T>` | Wraps enumerable settings for token and continuation context | Changes enumeration protocol use without creating a queue |
| `BoundedChannelFullMode.Wait` | Writes await space | Applies backpressure when callers await `WriteAsync` |
| `DropOldest` | Evicts oldest buffered data | Favors recency while reducing completeness |
| `SingleReader` and `SingleWriter` | Promise one reader or writer to the implementation | Can permit specialization, and callers own the promise |
| `AllowSynchronousContinuations` | Allows completion to run another participant inline | Producer critical sections and tail latency can include consumer work |
| `TryComplete` | Stops future writes with optional terminal exception | Buffered values may still be drained |
| `ReadAllAsync` | Adapter reads a channel to completion | Fault completion can surface during enumeration |
| `SemaphoreSlim.WaitAsync` | Gates concurrent entries | Precreating all waiting tasks can still be an unbounded queue |
| Fan-in | Merges outputs of more than one producer | Completer needs knowledge of all producer lifetimes |
| Reorder buffer | Retains completed outputs by sequence until gaps close | A slow early item can increase required capacity |
| `System.Linq.AsyncEnumerable` | Async enumerable operators in current .NET library line | Operator degree of concurrency and materialization varies per operator |

[Async stream cancellation](https://learn.microsoft.com/en-us/dotnet/csharp/asynchronous-programming/generate-consume-asynchronous-stream), [Channels](https://learn.microsoft.com/en-us/dotnet/core/extensions/channels), [Async LINQ framework change](https://learn.microsoft.com/en-us/dotnet/core/compatibility/core-libraries/10.0/asyncenumerable).

### Bounded ordered commit

Suppose inputs 21 through 24 enter a two-worker decoding stage and decoding 21 takes longer than 22. The worker count limits active decoding to two. A bounded input channel caps waiting inputs. A distinct ordered stage receives 22 and holds it until 21 is available, then publishes both in order. Left unconstrained, the ordered stage can accumulate later readings while 21 stalls, even if each channel is bounded. To cap the whole pipeline, issue a fixed number of credits and release a credit only when the corresponding sequence has committed or has a terminal outcome. The sum of in-flight and buffered records is then bounded by credits, independently of the relative completion order. A fault for record 21 must cancel or complete upstream and give the ordered stage an explicit terminal record, otherwise sequence 22 remains permanently held.

Cancellation ownership follows commit semantics. A reader can cancel a read and a producer can stop admission. Once a write enters a transaction, the API must specify whether it can roll back, whether it completes independently of client cancellation, and how the client can discover outcome after losing the response. Use an idempotency identifier only where the storage operation has the corresponding atomic deduplication contract. A cancellation token cannot force an arbitrary dependency to undo side effects.

## Ref escape and owned storage

| Construct | Contract or lowering |
| --- | --- |
| Safe-context | Determines where a value that can contain references is allowed to escape |
| Ref-safe-context | Determines where a managed reference itself is allowed to escape |
| `scoped ref` | Limits the escape of the reference passed to the method |
| `scoped` ref-struct value | Limits escape of a by-value ref-like argument and its borrows |
| `UnscopedRefAttribute` | Overrides a default scoped rule in an eligible declaration, exposing a caller-visible escape dependency |
| `ref` field | Stores a managed byref in a ref struct subject to ref-safety rules |
| `readonly ref` field | Restricts reassignment of the reference. A separate `readonly` on the referent controls writes through it |
| `readonly` struct member | Allows access through a read-only receiver without the defensive copy required for potentially mutating members |
| Ref-like generic instantiation | `allows ref struct` admits ref-like arguments and requires ref-safe generic implementation |
| Constrained ref-struct interface call | A ref struct can implement eligible interfaces. Calling through a constrained parameter can preserve its unboxed representation |
| Suspension boundary | Ref-like locals can be used where the compiler can prove they are absent across a yield or await suspension |
| `ReadOnlyMemory<T>` | Storable read-only view with an independently defined owner and lease |
| `IMemoryOwner<T>` | Owns the storage lease and ends it through disposal |
| `ArrayPool<T>.Rent` | Length is at least requested size. The consumer uses the logical slice and owns return exactly once |
| `ArrayPool<T>.Return` | The owner relinquishes all use of aliases. Clearing policy matters for retention and content lifetime |
| `IBufferWriter<T>.GetSpan` | Grants a temporary writable window of at least the requested size |
| `IBufferWriter<T>.Advance` | Commits the actual initialized prefix and ends use of the previously obtained view |
| `ReadOnlySequence<T>` | A possibly segmented logical series. Individual spans can be shorter than the whole |
| `SequencePosition` | Opaque position within a sequence, tied to the sequence representation |
| `SequenceReader<T>` | Stack-only cursor over segmented storage, supports speculative reads without flattening |
| `Pipelines` consumed position | Releases bytes before a boundary |
| `Pipelines` examined position | Reports how far inspection reached and helps determine when the reader should wait for data |

Ref safety is a lifetime rule for compiler-tracked references. A heap-storable memory view can keep a reference or manager alive while the backing owner returns its lease to a pool. A span created later from that view can then read bytes already rented to another consumer. Runtime ownership is a protocol orthogonal to ref escape. [Ref safety rules](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/ref-struct), [Memory owner and consumer guidelines](https://learn.microsoft.com/en-us/dotnet/standard/memory-and-spans/memory-t-usage-guidelines), [System.IO.Pipelines](https://learn.microsoft.com/en-us/dotnet/standard/io/pipelines).

### Speculation across segments

A seven-byte instrument record holds an unsigned kind discriminator, a signed little-endian channel field, and a signed little-endian sample value. Copying the `SequenceReader<byte>` copies cursor state and leaves the input segmented. Reads on the copy commit only when all fields are present.

```csharp
using System.Buffers;

public readonly record struct WireSample(byte Kind, short Channel, int Raw);

public static class Wire
{
    public static bool TryRead(ref SequenceReader<byte> reader, out WireSample sample)
    {
        SequenceReader<byte> cursor = reader;
        (sample, bool complete) = cursor.TryRead(out byte kind)
            && cursor.TryReadLittleEndian(out short channel)
            && cursor.TryReadLittleEndian(out int raw)
            ? (new WireSample(kind, channel, raw), true)
            : (default, false);
        reader = complete ? cursor : reader;
        return complete;
    }
}
```

A first segment `01 02` and second segment `00 78 00` are insufficient. The speculative cursor sees kind 1 and channel 2 but cannot commit a four-byte sample. With a subsequent segment `00 00`, the cursor returns raw value 120 and advances seven logical bytes. The result contains only values. A `PipeReader` coordinator can advance consumed to the last whole record and examined to the last inspected byte when awaiting an incomplete record. When processing stops because a downstream queue fills, examined must represent actual inspection rather than the end of unprocessed input. The empty-at-EOF and partial-at-EOF cases have distinct domain meanings. Use a semantic decode step after framing if a complete record can still carry an unknown kind.

## Attributes, interception, and Roslyn

An attribute can name metadata consumed by the compiler, runtime, framework, generator, or an ordinary reflection client. The same spelling style can request generation, encode a flow-analysis contract, or configure a runtime layout restriction. Attribute arguments are constrained by metadata representation. Attribute constructors are ordinary code and can execute when reflection constructs an instance. Treat the declarative and execution phases separately. [Attribute specification](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/language-specification/attributes).

| Construct | Consumer and implication |
| --- | --- |
| `AttributeUsageAttribute` | Declares legal targets, multiplicity, and inheritance behavior of an attribute type |
| `[return: ...]` | Applies metadata to the returned value rather than the method declaration itself |
| `[field: ...]` | Targets a backing field where one exists, including applicable synthesized fields |
| Generic attribute | Encodes a closed constructed attribute type in metadata. Type arguments must be representable in attributes |
| `CustomAttributeData` | Examines encoded arguments without constructing the attribute instance |
| `ConditionalAttribute` | Compiler can omit calls to a conditional method or emission of a conditional attribute when its symbol is absent |
| `CallerArgumentExpressionAttribute` | Compiler supplies source expression text to an omitted optional argument |
| `InterpolatedStringHandlerAttribute` | Compiler uses type-specific interpolation lowering |
| `InterpolatedStringHandlerArgumentAttribute` | Supplies call-site receiver or argument values to the handler constructor |
| Handler `out bool` | Constructor can suppress interpolation work, including evaluation of holes |
| `DoesNotReturnIfAttribute` | Compiler nullability and control-flow contract depends on the supplied Boolean value |
| `MemberNotNullWhenAttribute` | Refines member null state on a specified Boolean return value |
| `NotNullIfNotNullAttribute` | Relates result nullability to an argument's flow state |
| `CollectionBuilderAttribute` | Participates in target construction from collection expressions |
| `ExperimentalAttribute` | Carries diagnostic identity, independent of the compiler's preview grammar switch |
| `ModuleInitializerAttribute` | Compiler arranges eligible static calls in module initialization |
| `UnsafeAccessorAttribute` | Runtime resolves an external accessor to an otherwise inaccessible member by shape and name |
| `LibraryImportAttribute` | Source generator emits native import/marshalling support at compile time |
| `GeneratedRegexAttribute` | Source generator supplies an implementation for a particular regex declaration, subject to supported features |
| `LoggerMessageAttribute` | Source generator supplies strongly typed logging code at the declaration boundary |
| `JsonSerializableAttribute` | System.Text.Json generator emits metadata or specialized serialization for the declared model |
| `InterceptsLocationAttribute` | Compiler feature for generated substitution of a particular source call site |
| `InterceptorsNamespaces` | Compiler opt-in scope for namespaces declaring interceptors in supported builds |

A source generator creates additional compilation inputs. It cannot rewrite an existing syntax tree through the supported source generator model. An interceptor is a separate compiler mechanism that can substitute a specific call site with a compatible interceptor. Location identity is generated from current source through Roslyn APIs and is sensitive to source changes. A build-level opt-in for a framework generator is distinct from treating interception as a general stable library dispatch contract. [Interceptors feature specification](https://github.com/dotnet/roslyn/blob/main/docs/features/interceptors.md), [Compiler-interpreted attributes](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/attributes/general).

### Incremental source generation

| Roslyn API | Incremental design consequence |
| --- | --- |
| `IIncrementalGenerator.Initialize` | Declares a graph of compiler inputs, projections, and output registrations |
| `ForAttributeWithMetadataName` | Finds candidates using attribute identity and can prune unrelated syntax |
| `GeneratorAttributeSyntaxContext.TargetSymbol` | Enables semantic checks of type shape, generic arity, containing declarations, and symbol identity |
| `SymbolEqualityComparer` | Compares symbols with an explicit nullability distinction when needed |
| `SyntaxValueProvider.CreateSyntaxProvider` | Separates cheap syntactic candidacy from semantic transformation |
| `IncrementalValuesProvider<T>` | Enables item-wise caching suited to per-declaration emission |
| `IncrementalValueProvider<T>` | Represents a single value and can fan it out when combined with many values |
| `WithComparer` | Selects the equality relation that determines invalidation for a stage |
| `Collect` | Turns item values into one collection. A changed item can invalidate the whole aggregate |
| `Combine` | Adds dependencies on both sides. Combining each item with all of `Compilation` can induce broad invalidation |
| `AdditionalTextsProvider` | Brings externally supplied build inputs into the graph with text identity |
| `AnalyzerConfigOptionsProvider` | Supplies immutable snapshots of build-defined configuration |
| `RegisterSourceOutput` | Emits source or diagnostics from incremental values |
| `RegisterPostInitializationOutput` | Emits invariant declarations, such as an internal marker attribute |
| `SourceProductionContext.AddSource` | Adds text by a generator-local hint name that must be unique for emitted files |
| `IOperation` | Analyzer-friendly semantically bound operations distinct from concrete syntax |
| `ControlFlowGraph` | Basic blocks, successors, and region structure for a supported operation body |

A codec generator can transform each semantically recognized frame into a model containing fully qualified type identity, member width, byte order, and deterministic symbol-derived order. A source emitter consumes only that value model. Projecting directly to `ImmutableArray<FieldModel>` inside a record can still yield identity-sensitive array equality. Use a value comparer over members or a representation explicitly designed for structural equality. For a global dispatcher, gather only the stable discriminator-to-decoder pairs at a separate `Collect` node. Editing one field then reruns its frame codec and reruns the dispatcher solely if the pair changed. Two declarations with equal discriminators are a conflict at dispatcher composition. Encoding that conflict before code emission avoids output dependent on traversal order.

For partial methods, properties, indexers, constructors, and events, match the exact feature and compiler version of the declaration pair. Partial member generation must preserve parameter modifiers, constraints where applicable, generic nesting, member accessibility, and reference return shape. A generator should emit a stable hint name that includes fully qualified ownership and generic arity. Reuse Roslyn symbol display formats where a generated type reference needs qualification. [Roslyn incremental generator cookbook](https://github.com/dotnet/roslyn/blob/main/docs/features/incremental-generators.cookbook.md), [Roslyn incremental design](https://github.com/dotnet/roslyn/blob/main/docs/features/incremental-generators.md), [Partial members](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/partial-member).

## JIT specialization and memory behavior

| Mechanism | Distinction |
| --- | --- |
| Tier 0 | Prioritizes startup and can collect profile data, so a Tier 0 trace may differ from steady state |
| Tier 1 | Optimized recompilation, potentially using execution profiles |
| Dynamic PGO | Runtime profile informs branch likelihood, type guards, and specialization |
| Guarded devirtualization | Guards on a frequent runtime type, with a general fallback for other cases |
| On-stack replacement | Changes active hot-loop execution to optimized code while the method is already running |
| Generic code sharing | Compatible instantiations can share code, with runtime dictionaries carrying exact instantiation details |
| Generic dictionary lookup | Resolves information unique to a generic type or method instantiation |
| Struct generic specialization | Value-type instantiations often require specialized native code, increasing image or code-cache size |
| Generic interface dispatch cell | Supplies call-site dispatch information and can cache target resolution |
| Escape analysis | Can allow local allocations to disappear or move into a shorter lifetime |
| Struct promotion | Treats struct fields as optimizer-visible independent values |
| Bounds-check elimination | Proves index bounds from control flow and eliminates redundant guards |
| `AggressiveInlining` | Requests more favorable inlining treatment, subject to optimizer constraints |
| `AggressiveOptimization` | Trades away aspects of tiered behavior to favor immediate optimization |
| ReadyToRun | Emits native code with runtime fixups while retaining a JIT execution path |
| Composite ReadyToRun | Precompiles an assembly group with a broader version bubble |
| Write barrier | Tracks relevant managed reference writes for the collector |
| Large object heap | Large allocations have different collection and compaction implications |
| Pinned object heap | Separates objects allocated with a pinned designation from ordinary moving allocations |
| Card table | Records regions dirtied by managed reference updates |

Stable performance claims name tier, instruction set, input distribution, and storage. A monomorphic interface call can become an inlined specialized operation after Dynamic PGO. A heterogeneous loop using the same interface type can exercise the general path, and an AOT build cannot apply the identical runtime profile policy. A method returning a small struct can remain in registers. Embedding a reference and using interface dispatch can introduce boxing or GC accounting. Use JIT disassembly and allocation evidence for the exact binary distribution, including target CPU and execution engine. [.NET tiering and runtime configuration](https://learn.microsoft.com/en-us/dotnet/core/runtime-config/compilation), [.NET 11 runtime changes](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/runtime), [CoreCLR Book of the Runtime](https://github.com/dotnet/runtime/tree/main/docs/design/coreclr/botr).

.NET 11 documents ReadyToRun specialization for `Comparer<T>.Default` and `EqualityComparer<T>.Default`, cached interface dispatch on applicable non-JIT platforms, and target-specific minimum hardware updates. Those changes can alter comparisons between one runtime generation and another without changing a C# signature. Distinguish architecture-specific intrinsic minimums from runtime startup support and from CPU features available at an individual call site. [.NET 11 runtime release reference](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/runtime).

## SIMD, numerics, and representation

| Mechanism | Boundary issue |
| --- | --- |
| `Vector<T>` | Hardware-accelerated portable vector width depends on process hardware and runtime |
| `Vector128<T>`, `Vector256<T>`, `Vector512<T>` | Fixed-width vectors aid explicit blocking and also require width and tail policy |
| Architecture intrinsics | `Avx2`, `AdvSimd`, and other intrinsic families require applicable `IsSupported` paths |
| `TensorPrimitives` | Library algorithms supply span-oriented numeric kernels with stated overlap and length rules |
| `SearchValues<T>` | Precomputes reusable search information for repeated `IndexOfAny`-style operations |
| `MemoryMarshal.Cast<TFrom, TTo>` | Reinterprets element representation. Does not canonicalize endianness or define a wire format |
| `BinaryPrimitives` | Explicit-endian scalar accesses keep transport encoding distinct from host memory layout |
| `InlineArrayAttribute` | Transparent fixed-count inline storage through compiler and runtime support |
| `DefaultInterpolatedStringHandler` | Formats into temporary storage before producing a string, with a distinct final string allocation |
| `IUtf8SpanFormattable` | Formats directly into caller-provided UTF-8 byte storage |
| `ISpanParsable<TSelf>` | Static parsing contract over character spans |
| `IUtf8SpanParsable<TSelf>` | Static parsing contract over UTF-8 byte spans |
| `IBinaryInteger<TSelf>` | Bit-oriented numeric capability with shifts, population count, and endian APIs |
| `IFloatingPointIeee754<TSelf>` | Expresses IEEE operations and special values |
| `CreateSaturating` | Clamps when conversion semantics prescribe saturation |
| `CreateTruncating` | Requests truncating conversion semantics rather than range failure |
| Fused multiply-add | Rounds the product-plus-add as one operation and can change numerical results |
| Structure of arrays | Adjacent same-field values favor vector loads and memory locality |
| Array of structures | Adjacent fields of one record favor access to complete records |

.NET 11 exposes lane composition on the documented vector families. `ZipLower` and `ZipUpper` interleave corresponding halves of two inputs, while `UnzipEven` and `UnzipOdd` recover parity-selected lanes across the pair. `ConcatLowerUpper` selects halves without a user-supplied permutation table. `CreateGeometricSequence`, `CreateAlternatingSequence`, and `CreateHarmonicSequence` construct coefficient patterns directly. For two four-lane channels `[a,b,c,d]` and `[e,f,g,h]`, `Zip` yields `[a,e,b,f]` and `[c,g,d,h]`. A kernel can stay in separate channel vectors and interleave solely at the publication boundary. The API defines lane semantics while the target CPU and JIT determine instruction lowering. [.NET 11 SIMD lane composition](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/runtime#simd-lane-construction-and-composition).

In a calibration pass, a structure of arrays permits contiguous loads of raw values and contiguous writes of readings. If coefficients vary per sample, load coefficient vectors as well. A vectorized multiply-add can change rounding compared to scalar multiply followed by addition. A scalar tail must share the same numerical contract when the caller requires consistent results at vector boundaries. At small batch sizes, vector setup and data rearrangement can cost more than scalar arithmetic. Divide the implementation along observable policy and measured size rather than an arbitrary vector width. [Hardware intrinsics](https://learn.microsoft.com/en-us/dotnet/api/system.runtime.intrinsics), [.NET generic math](https://learn.microsoft.com/en-us/dotnet/standard/generics/math), [TensorPrimitives](https://learn.microsoft.com/en-us/dotnet/api/system.numerics.tensors.tensorprimitives), [SearchValues](https://learn.microsoft.com/en-us/dotnet/api/system.buffers.searchvalues-1).

## AOT, trimming, and native ABI

| Mechanism | Boundary contract |
| --- | --- |
| `PublishAot` | Produces native executable output for a particular supported target environment |
| `IsAotCompatible` | Declares intended compatibility and enables relevant analysis for library authors |
| `PublishTrimmed` | Allows the linker to remove code and metadata it considers unreachable |
| `DynamicallyAccessedMembersAttribute` | States what a flowing type value requires to remain available |
| `DynamicDependencyAttribute` | Describes a dependency the linker cannot infer from call flow |
| `RequiresUnreferencedCodeAttribute` | Marks an operation with a trimming contract callers must address |
| `RequiresDynamicCodeAttribute` | Marks an operation whose behavior can require runtime code generation |
| `RuntimeFeature.IsDynamicCodeSupported` | Separates supported dynamic-code execution paths from fallback paths |
| `RuntimeFeature.IsDynamicCodeCompiled` | Signals whether supported dynamic code is compiled to native code |
| `AssemblyLoadContext` | Maps dependency resolution and type identity across load scopes |
| Collectible assembly load context | Unload is cooperative and roots can retain the load context |
| `LibraryImport` | Generator projects the supported managed signature into a native call |
| `CustomMarshallerAttribute` | Registers a marshaller shape for supported source-generated scenarios |
| `MarshalUsingAttribute` | Applies specific marshalling rules to parameters, fields, or return values where supported |
| `DisableRuntimeMarshallingAttribute` | Changes the assembly's runtime marshalling behavior, with implications for blittability and signatures |
| `SafeHandle` | Supplies managed ownership for a native resource and integrates with supported marshalling |
| `DangerousAddRef` / `DangerousRelease` | Protects a handle lease when manually extracting and using its native value |
| `GC.KeepAlive` | Establishes managed reachability until an explicit program point. Does not pin storage |
| `fixed` | Pins compatible managed storage for a lexical scope |
| `GCHandle` | Roots a managed target or pins it when created with applicable handle kind |
| `UnmanagedCallersOnlyAttribute` | Exposes a compatible static managed method to an unmanaged caller contract |
| `delegate* unmanaged` | Uses a native-compatible function pointer and specified calling convention |
| `UnmanagedCallConvAttribute` | Specifies an applicable native calling convention for interop |
| `SuppressGCTransitionAttribute` | Removes transition setup for an eligible native call with strict execution constraints |
| `ExtendedLayoutAttribute` | Sets extended layout metadata and is incompatible with simultaneous `StructLayout` and `InlineArray` |
| `SetLastError` | Captures the native error state for retrieval through the matching managed API |
| Blittability | Determines whether compatible managed and native representations can be passed directly |
| ABI version | Coordinates type width, calling convention, symbol spelling, ownership, threading, and struct layout across separately released code |

Trimming is a static reachability problem. Native AOT adds an ahead-of-time compilation constraint. An unconstrained `MakeGenericType` flow can require a generic native instantiation the compiler had no way to emit. Annotating preserved members solves reflection reachability for declared members. It cannot reserve every possible runtime-generated instruction sequence. A generated table keyed by domain discriminators can make every payload type, codec, and factory visible before publish. A plugin system that discovers arbitrary assemblies at runtime has a different capability contract from an AOT-compiled app with a fixed native export table. [Native AOT deployment](https://learn.microsoft.com/en-us/dotnet/core/deploying/native-aot/), [Trim warning guidance](https://learn.microsoft.com/en-us/dotnet/core/deploying/trimming/fixing-warnings), [Assembly loading](https://learn.microsoft.com/en-us/dotnet/core/dependency-loading/understanding-assemblyloadcontext).

A native acquisition API accepts a pointer, capacity, and output count. Length is the number of bytes written under the ABI, and the wrapper checks that count before slicing. A synchronous call can pin a span for the duration. A call that returns while native code retains the pointer requires an independently owned native allocation or a pin retained until confirmed native completion. A callback has its own lifetime and execution thread. Keep its managed context rooted until deregistration and completion establish that invocation is impossible. A native close invoked through `SafeHandle.ReleaseHandle` must honor the native resource's documented threading and error contract.

### Updated memory safety preview

```xml
<PropertyGroup>
  <TargetFramework>net11.0</TargetFramework>
  <LangVersion>preview</LangVersion>
  <AllowUnsafeBlocks>true</AllowUnsafeBlocks>
  <Features>$(Features);updated-memory-safety-rules</Features>
</PropertyGroup>
```

The preview language setting enables pointer declaration, address-taking, eligible `sizeof`, and lexical `fixed` relaxations. The feature flag changes the meaning of a member's `unsafe` modifier. Signature annotation propagates a caller obligation. A lexical block or `unsafe(expression)` supplies access context in the implementation. Both roles may appear on the same declaration. With the updated rules a `LibraryImport` contract must be marked `safe` or `unsafe`, and an explicit or extended layout field requires a safety classification under the same model. An unsafe parameterless constructor also affects whether a generic instantiation can satisfy `new()` or `struct`: an unsafe expression site can discharge an obligation that a field or base-type declaration cannot.

```csharp
public static class NativeSamples
{
    public static unsafe ushort ReadHostOrder(ushort* sample) => unsafe(*sample);
}
```

The return expression marks the actual dereference. The signature makes callers responsible for providing a valid, aligned address readable for the entire operation. The return uses host byte order. A portable wire format needs an explicit endian operation and a bounded managed view. [C# memory-safety preview rules and flags](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/unsafe-code#the-updated-memory-safety-model-preview).

A native signature's correct spelling comes from the header and platform ABI. C `long` varies by 64-bit ABI, while C# `long` stays 64 bits. A C Boolean width can differ from Win32 `BOOL`. `nint` and `nuint` track native pointer width but carry no ownership, mutability, or thread affinity. A managed ref struct, an inline array, and a native array field can look adjacent in source while having distinct layout and marshalling rules. [Native interop best practices](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/best-practices), [Source-generated P/Invoke](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/pinvoke-source-generation), [Native marshalling defaults](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/type-marshalling).

## .NET 11 transport contracts

The .NET 11 serializer translates C# 15 unions and closed hierarchies through different contract models. Union writing emits the active case's JSON directly. Union reading first selects a case and then reads its ordinary type contract. A closed hierarchy can supply deterministic inferred polymorphic discriminators through reflection or source generation. Runtime opt-in alone cannot add cases omitted from a generated context.

```csharp
using System.Text.Json.Serialization;

public sealed record Vibration(double Rms, int Window);
public sealed record Temperature(double Celsius);

[JsonUnion(TypeClassifier = typeof(JsonUnionTypeStructuralClassifier))]
public union Measurement(Vibration, Temperature);

[JsonSerializable(typeof(Measurement))]
public partial class MeasurementJson : JsonSerializerContext
{
}
```

An object containing `Rms` and `Window` selects the vibration case under its structural contract. Changing both cases to objects with a `Value` property defeats structural discrimination even if one property is an integer and the other a string. Classification examines root property names and required members. If case identity is stable wire data, define discriminator selection through a classifier or configure explicit polymorphic discriminators. For a union of `int` and `decimal`, both cases share the number token kind. A CLR type distinction therefore does not establish a unique JSON interpretation.

| .NET 11 mechanism | Contract and consequence |
| --- | --- |
| `JsonTypeInfoKind.Union` | Exposes union metadata as a separate contract kind |
| `JsonUnionCaseInfo` | Describes one union case and its serialization contract |
| `JsonUnionTypeStructuralClassifier` | Narrows by root-level object property requirements, with ambiguity or zero matches reported as `JsonException` |
| `JsonTypeClassifierFactory` | Creates a classifier from case metadata and allows explicit wire-case selection |
| `JsonTypeClassifierContext` | Supplies metadata for selecting from the permitted union case types |
| `JsonUnionAttribute.TypeClassifier` | Scope of case-selection policy is one union type |
| `JsonSerializerOptions.TypeClassifiers` | Registers classifier factories with a runtime options instance |
| `JsonSourceGenerationOptionsAttribute.TypeClassifiers` | Registers classifier factories with generated serialization metadata |
| `JsonPolymorphicAttribute.InferClosedTypePolymorphism` | Infers compatible descendants for a specific closed hierarchy |
| `JsonSourceGenerationOptionsAttribute.InferClosedTypePolymorphism` | Includes inferred polymorphic metadata at generation time |
| `JsonDerivedType(typeof(Derived<>), ...)` | Resolves an open registration against the constructed base, including reordered and nested type arguments |
| `SYSLIB1229` | Flags open derived-type registrations that source generation cannot resolve |
| `JsonSerializer.SerializeAsyncEnumerable` | Writes an async sequence to `Stream` or `PipeWriter`, with generated `JsonTypeInfo<T>` overloads |
| `topLevelValues: true` | Writes JSON Lines with LF framing independent of indentation or newline options |

[.NET 11 System.Text.Json changes](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/libraries#systemtextjson-improvements).

## .NET 12 execution direction

The December 18 daily SDK artifact is a .NET 12 alpha distribution. The CoreCLR-on-WebAssembly plan separates portable interpretation, native ahead-of-time publication, and RyuJIT-generated ReadyToRun code from desktop-style JIT execution. The .NET 12 tracking issue lists enabling CoreCLR as default and removing .NET 12 Mono runtime and cross-AOT packs as work items. That status cannot establish availability for a particular workload, device, or daily artifact. Code constrained to `net11.0` can already run with a different execution engine depending on its target and workload. [CoreCLR WebAssembly plan](https://github.com/dotnet/runtime/issues/134337), [.NET 12 Mono packs tracking issue](https://github.com/dotnet/runtime/issues/134397), [.NET 11 WebAssembly runtime notes](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/runtime#webassembly-improvements).

| Term | Architecture constraint |
| --- | --- |
| VMR | The unified dotnet/dotnet source repository is a component integration point for daily builds |
| Runtime identifier | Selects platform-specific runtime and native asset variants at restore or publish |
| Cross-AOT pack | Helps produce target-specific native code from a build host |
| CoreCLR interpreter | Executes supported code on platforms where runtime native code generation is restricted |
| WebAssembly ReadyToRun | Bridges ahead-of-time code generation and portable runtime execution under its target constraints |
| Mono runtime retirement work | A platform migration with workload-specific readiness and compatibility concerns |
| `dotnetup` | Current preview toolchain manager with stable, preview, and daily resolution channels |

[dotnetup channels](https://learn.microsoft.com/en-us/dotnet/core/tools/dotnetup/concepts/channels), [.NET SDK daily build source](https://learn.microsoft.com/en-us/dotnet/core/tools/dotnet-install-script).
