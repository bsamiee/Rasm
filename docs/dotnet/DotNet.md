# C# and .NET

## .NET 12 alpha and the C# 15 contract

Microsoft's December 18, 2026 daily distribution pairs SDK **12.0.100-alpha.1.26618.118** with runtime **12.0.0-alpha.1.26618.118** on macOS Arm64. The runtime archive identifies integrated source revision `3a82b491c58a94aa5d40387b47f3256d24f0f79d` in the unified `dotnet/dotnet` repository. Its compiler selects **C# 15** as the highest released language version, including for `net12.0`. December 19 is the evidence date. The artifact establishes one SDK and runtime combination. Component repositories can advance independently of an integrated daily. [SDK artifact](https://ci.dot.net/public/Sdk/12.0.100-alpha.1.26618.118/dotnet-sdk-12.0.100-alpha.1.26618.118-osx-arm64.tar.gz), [runtime artifact](https://ci.dot.net/public/Runtime/12.0.0-alpha.1.26618.118/dotnet-runtime-12.0.0-alpha.1.26618.118-osx-arm64.tar.gz), [integrated revision](https://github.com/dotnet/dotnet/commit/3a82b491c58a94aa5d40387b47f3256d24f0f79d), [compiler language cap in that revision](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/roslyn/src/Compilers/Core/MSBuildTask/Microsoft.CSharp.Core.targets#L23-L32).

| Decision | Contract |
| --- | --- |
| SDK selection | Controls the compiler and build logic. SDK feature bands and runtime servicing releases have independent version sequences |
| `TargetFramework=net12.0` | Selects compile-time reference assemblies. A compiler-recognized member can still require a type present in those assemblies |
| `LangVersion=15.0` | Selects stable C# 15 semantics. `preview` additionally opens implemented preview syntax in the selected compiler |
| Framework resolution | A framework-dependent application requests a framework and policy in its runtime config. A self-contained publication supplies its own runtime |
| Runtime identifier and workload | Select platform assets, execution engine and native toolchain under a common TFM |
| Compiler, CLR and library compatibility | A feature can need new syntax alone, metadata interpreted by consumers, recognized reference types, or a new execution contract |

For example, C# 15 permits nonvirtual static interface members even when an older runtime lacks default interface implementation support. A direct call to an interface's static helper needs no constrained virtual dispatch. A call to `TPolicy.Apply` through a `static abstract` constraint has a different runtime contract. Generated unions need the recognized `UnionAttribute` and `IUnion` definitions. The chosen grammar does not supply missing reference types. [Language version selection](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/configure-language-version), [host and SDK selection](https://learn.microsoft.com/en-us/dotnet/core/versions/selection), [nonvirtual interface members](https://github.com/dotnet/roslyn/pull/83097), [C# 15 release provenance](https://github.com/dotnet/core/blob/main/release-notes/11.0/preview/rc1/csharp.md).

## Union representations and exhaustive elimination

`union Decision(Accepted, Rejected)` declares a nominal value type. Roslyn synthesizes the case constructors, implements `IUnion` and stores contents through an `object?` property. A value-type alternative therefore boxes in the synthesized representation. Direct unions discriminate by the active value's type. When two outcomes contain the same scalar, give each outcome a distinct type. A custom `[Union]` type supplies its own storage through the same conversion and matching protocol. [C# 15 union specification](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-15.0/unions.md), [union reference](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/union).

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
    private readonly int _bits;

    public ReadingDecision(Accepted value) =>
        (_kind, _bits) = (Kind.Accepted, BitConverter.SingleToInt32Bits(value.Calibrated));

    public ReadingDecision(Rejected value) =>
        (_kind, _bits) = (Kind.Rejected, value.InstrumentCode);

    public object? Value => _kind switch
    {
        Kind.Accepted => new Accepted(BitConverter.Int32BitsToSingle(_bits)),
        Kind.Rejected => new Rejected(_bits),
        _ => null,
    };

    public bool HasValue => _kind is Kind.Accepted or Kind.Rejected;

    public bool TryGetValue(out Accepted value)
    {
        value = new Accepted(BitConverter.Int32BitsToSingle(_bits));
        return _kind is Kind.Accepted;
    }

    public bool TryGetValue(out Rejected value)
    {
        value = new Rejected(_bits);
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

Both case types fit one payload field. `BitConverter` preserves floating-point bits, including the distinction between signed zeros. `ReadingDecision decision = new Accepted(0f)` is present while `default(ReadingDecision)` has absent contents. The typed arms take the `TryGetValue` path and the null arm takes `HasValue`. The general `Value` projection still boxes a present alternative. A broader pattern that requires the object projection can reintroduce that allocation. Layout stays an implementation detail unless an independent ABI contract exposes it. [Union matching and non-boxing accesses](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-15.0/unions.md#union-matching).

- Public one-parameter constructors determine the case set by default. A public nested `IUnionMembers` implemented by the enclosing type can supply the protocol instead, using static `Create` members. This leaves other constructors free to serve unrelated purposes.
- Creation members and the mandatory `Value` getter must agree on the possible values. Optional `HasValue` and typed `TryGetValue` must be observationally equivalent to the corresponding tests on `Value`. Roslyn uses that contract in lowering and coverage analysis.
- With overlapping case types, constructor overload selection and later type tests are separate operations. A derived value satisfies a base case's type pattern regardless of which constructor accepted it. Generic substitution can also make cases coincide. Use distinct nominal payloads where constructor identity must survive matching.
- Match contents explicitly when absence has meaning. For nullable value-type unions, `null` matches an absent outer value or null inner contents. An outer `Nullable<T>.HasValue` check distinguishes those cases before entering an inner switch.
- A match with named cases lets recompilation expose a new alternative. A wildcard can be appropriate for an open dispatch boundary with a real default policy. It suppresses the coverage signal when added variants need separate decisions.

A `closed` class or record class describes a closed set of direct descendants in the declaring assembly and is implicitly abstract. A direct subtype can remain open. A match for that subtype covers its descendants, while splitting the subtype with guarded arms can leave unmatched values. Pick a closed class family when cases share persistent identity or behavior, or when a case subtype must remain usable through an open base contract. Pick a union when the alternatives already have suitable nominal types or when the carrier needs independent storage. [Closed hierarchy specification and emitted metadata](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-15.0/closed-hierarchies.md).

```csharp
public readonly record struct SensorId(ushort Value);

public closed record class InstrumentState(SensorId Sensor);
public sealed record Offline(SensorId Sensor) : InstrumentState(Sensor);
public sealed record Ready(SensorId Sensor, uint NextSequence) : InstrumentState(Sensor);
public sealed record Faulted(SensorId Sensor, int DeviceCode) : InstrumentState(Sensor);

public static class Admission
{
    public static bool Accepts(InstrumentState state, uint sequence) => state switch
    {
        Offline => false,
        Ready { NextSequence: var expected } => sequence == expected,
        Faulted => false,
    };
}
```

A closed event vocabulary can coexist with an open storage or transport interface. A new event changes exhaustive interpreters. A new implementation of the transport leaves the event vocabulary intact. A transition returning a new `InstrumentState` plus an operation description preserves that separation, permitting replay without issuing effects again.

Record equality delegates to the equality of each member. An array member compares by reference, and a record copy with `with` retains aliases unless the member is replaced. A constructor enforcing a relationship between public `init` members can still permit a subsequent `with` expression to break that relationship. Put the invariant in the stored representation or keep every independently assignable member valid by itself. Value types additionally expose their zero-initialized state through `default`, arrays and other zero initialization. An explicit parameterless constructor does not replace it. [Record equality and copy semantics](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/record), [struct initialization](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/struct#struct-initialization-and-default-values).

### Decision DAGs and positional shape

Roslyn lowers patterns to a decision DAG containing tests, evaluations, guards and target leaves. The selected arm respects source priority. The compiler can share intermediate evaluations, so the number and order of getter, indexer or `Deconstruct` calls carry no domain meaning. Distinguish an unguarded arm that covers a case from an arm that merely recognizes its shape. For example, `Ready { NextSequence: var expected } when expected == sequence` consumes only the matching part of `Ready`. The other `Ready` values still need a decision. [Pattern rules](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/patterns), [Roslyn decision DAG builder](https://github.com/dotnet/roslyn/blob/main/src/Compilers/CSharp/Portable/Binder/DecisionDagBuilder.cs).

| Form | Observable contract |
| --- | --- |
| Relational pattern | Tests a constant bound through built-in pattern semantics. Reuse a guard for conditions requiring another bound value or a user-defined relation |
| Extended property pattern | Applies recursive member access with null testing along the path |
| Positional pattern | Binds tuple positions or an applicable `Deconstruct`, including a candidate discovered through extension lookup |
| List pattern | Tests count and positions. A bound array slice can allocate, while a span slice is a borrow of the same storage |
| Tuple switch | Eliminates a product of decisions together. Coverage can expose a missing combination that separate flags would obscure |
| Labeled `break` and `continue` | Name an enclosing breakable statement or loop respectively. Exiting through a label retains structured cleanup |

A parser's `Incomplete` case can carry the minimum extent needed, `Malformed` can identify a recovery position, and `Accepted` can own decoded values. A tuple such as `(bool Success, int? Need, Error? Error, Packet? Value)` admits independent combinations that the consumer must rule out again. A product belongs inside a case when its members coexist. A sum belongs around alternatives when their payloads differ. [Labeled control-flow specification](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-15.0/labeled-break-continue.md).

## Construction, indexed projections and overloads

C# 15 separates construction policy from elements inside the same target-typed expression. In `HashSet<string> channels = [with(StringComparer.OrdinalIgnoreCase), .. configured, "TEMP"];`, the first item selects constructor arguments. A `[CollectionBuilder]` target receives those leading arguments followed by its element span. Supported interface targets have a restricted comparer form. The target determines materialization and ownership, including whether a span uses compiler-chosen storage. Spread eagerly consumes its source. A materializer over an infinite source cannot complete. The parser reserves initial `with(` in an element position, so parenthesize a call to an ordinary method named `with`. This grammar is separate from record copying with `with { ... }`. [Collection expression arguments specification](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-15.0/collection-expression-arguments.md), [collection expression semantics](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/collection-expressions).

```csharp
using System;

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

`batch[row, new ChannelBand(1..^1)]` yields one contiguous view inside a row. Width belongs to the storage layout. A noncontiguous projection needs a strided view, an iterator or a copy, each with a different ownership and access contract. The extension gives a pre-existing type coordinates that callers can infer from the key. It grants no control of the original lease. [Ranges and indices](https://learn.microsoft.com/en-us/dotnet/csharp/tutorials/ranges-indexes), [extension indexer specification](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-15.0/extension-indexers.md).

Indexer lookup tries applicable declared instance indexers, implicit instance indexing, declared extension indexing, then implicit extension indexing. The last phase looks for count or length and compatible positional indexing or slicing. Extension search reaches the first scope with applicable candidates, and ambiguity there fails overload resolution. A new instance member can rebind a source consumer at recompilation. Extension indexers require a named receiver, can return by reference and can supply setters, while `init`, virtual dispatch and capture in expression trees are unavailable. `[IndexerName]` can change the metadata name without changing the bracket syntax.

Span conversions influence inference and overload selection. The .NET 12 `Array.GetValue(params ReadOnlySpan<int>)` and `SetValue(object?, params ReadOnlySpan<int>)` overloads let dynamic-rank callers pass stack-backed coordinates, preserving arbitrary lower bounds and rank checks. An explicit `ReadOnlySpan<int>` local selects the span overload. The `object?` boundary still boxes value-type elements. The index-vector allocation disappears while element boxing remains. The alpha also provides `Array.CreateFilled<T>(int length, T value)`. It fills a typed array with the supplied value, so a mutable reference value is shared across elements. Use an element factory when each position needs independent identity. Review other overload families for changed source binding when a span or params collection overload is added. Use `[OverloadResolutionPriority]` where the library owner needs to prefer an applicable overload within the language's priority rules. [Pinned Array API](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/src/libraries/System.Runtime/ref/System.Runtime.cs#L566-L599), [implementation](https://github.com/dotnet/runtime/pull/135355), [span conversions and overload selection](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-14.0/first-class-span-types.md), [overload priority rules](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-13.0/overload-resolution-priority.md).

## Function values, binding and generic witnesses

| Form | What the caller or implementation chooses |
| --- | --- |
| Static local function | The implementation names reusable control flow with no enclosing capture. A local function can declare its own type parameters and constraints |
| Lambda / method group | Target type controls conversion. A method group's overload set must resolve under the target signature |
| Custom delegate | Declares `ref`, `in`, `out` and `ref readonly` contracts. Variance applies to compatible reference conversions |
| `delegate* managed` / `delegate* unmanaged` | Encodes direct function-pointer invocation and calling convention. Capture, delegate identity and ownership need independent contracts |
| `Expression<TDelegate>` | Retains inspectable typed nodes under the expression-tree grammar. A provider chooses translation, parameters and execution |
| Struct witness / constrained method | The caller supplies a concrete policy type. Instance state can carry operands while static abstract members supply its operation family |
| `dynamic` | Runtime binder and a cached call site choose a member using runtime information |
| `IQueryable<T>` | The query provider owns interpretation until local enumeration or materialization moves the execution boundary |

Capturing a local captures its variable, so later writes can affect invocations and extend the reachability of its object graph. `static` excludes enclosing captures and permits access to static state. A directly invoked capturing local function can compile without a heap closure, while converting it to a delegate can require one. Delegate caching, closure allocation, indirect invocation and inlining are independent costs. An API accepting a closure can expose state explicitly as a generic argument to a static callback, or make the stateful function a struct policy when the receiver and invocation convention matter. [Lambda capture and type inference](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/lambda-expressions), [local functions](https://learn.microsoft.com/en-us/dotnet/csharp/programming-guide/classes-and-structs/local-functions), [function pointer signatures](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/unsafe-code#function-pointers).

`Func` and `Action` cover ordinary value signatures. A custom shape such as `public delegate int Decode<TView>(scoped ref TView input) where TView : allows ref struct;` represents a callback that can mutate a borrowed cursor and admits ref-like instantiations. The scope acts on the reference passed to the delegate. `(ref cursor) => ...` can draw the parameter type from its target delegate, but the modifier must agree. Optional parameters and `params` on lambdas belong to the inferred or target callable signature. The static type at the call decides whether a caller can omit or expand arguments. [Lambda signatures and modifiers](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/lambda-expressions), [method conversions and variance](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/language-specification/conversions).

| Constraint or metadata | Consequence |
| --- | --- |
| `where T : IFoo<T>` | Self-referential constraint permits static abstract and static virtual dispatch through `T` |
| `allows ref struct` | Anti-constraint admits stack-only arguments while requiring the generic body to satisfy ref-safety for any permitted argument |
| `unmanaged` | Recursively excludes managed references. Native packing and marshalling remain a separate contract |
| `notnull` | Nullable analysis constraint. An oblivious caller can supply a runtime null |
| `default` | Disambiguates unconstrained `T?` on overrides or explicit interface implementations |
| `constrained.` | IL prefix can avoid boxing for value-type dispatch. It also participates in static interface dispatch |
| `callvirt`, `MethodImpl` | One identifies a call instruction, the other associates a declaration and implementation in metadata. Dispatch optimization happens later |
| Default interface implementation / covariant return | A dispatch through an interface can reach an interface body absent from class member lookup. Eligible overriding members can narrow a reference return |
| Checked operator | `operator checked` permits a different operator implementation for checked dispatch. The operator implementation determines overflow and failure behavior |
| `modreq`, `modopt`, type forwarding | CLI signatures can carry custom modifiers, and a forwarded definition retains identity across a declared assembly move |

Ordinary method inference computes bounds and fixes type variables from arguments and applicable output inference. Constraints primarily test a candidate after inference. In C# 15, a parameter appearing only in `where TPolicy : IPolicy<TState>` will not make `TState` inferable from an argument of type `TPolicy`. Put the dependent type in an inferable argument, make the public entry point a generic type, or keep that instantiation explicit. A static interface operand constraint also lets the same algorithm express mixed dimensions, because `IMultiplyOperators<TSelf, TOther, TResult>` keeps input and result types distinct. `INumber<T>` would demand arithmetic and ordering far beyond a multiply-and-add kernel. `CreateChecked`, `CreateSaturating` and `CreateTruncating` make conversion policy explicit. Their availability and results follow the participating types. [Static virtual dispatch](https://learn.microsoft.com/en-us/dotnet/csharp/advanced-topics/interface-implementation/static-virtual-interface-members), [generic math](https://learn.microsoft.com/en-us/dotnet/standard/generics/math), [C# specification](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/language-specification/), [ECMA-335](https://ecma-international.org/publications-and-standards/standards/ecma-335/).

.NET 12 extends the matching metadata vocabulary with `Type.GetInterfacesWithSameMetadataDefinitionAs(Type)`. For a type implementing `IContract<int>` and `IContract<long>`, passing the open definition `typeof(IContract<>)` or either closed instantiation selects both. It returns inherited interfaces, omits the receiver itself, and leaves result order unspecified. That operation finds the generic family. A subsequent exact-argument choice remains part of registry semantics. `TypeName.CreateSimpleTypeName(metadataName, declaringType, assemblyInfo)` constructs escaped metadata names with nested and assembly identity, without loading the type. The two operations belong on opposite sides of the loading boundary. `AssemblyLoadContext` makes that boundary observable because identical assembly-qualified names can resolve to different types in different contexts. [Interface-family implementation](https://github.com/dotnet/runtime/pull/137016), [pinned metadata reference](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/src/libraries/System.Reflection.Metadata/ref/System.Reflection.Metadata.cs#L2445), [load-context type identity](https://learn.microsoft.com/en-us/dotnet/core/dependency-loading/understanding-assemblyloadcontext).

### Expression trees and programs with multiple interpretations

The compiler can lower the same lambda to either a delegate or an expression tree. In a tree for `row => row.Reading >= minimum`, a captured variable commonly appears as a field access on a closure object. A provider decides whether it evaluates that field, binds a server parameter or refuses translation. `AsEnumerable()` makes subsequent operators local. `Compile()` chooses .NET execution, with an interpretation option and platform-dependent support for emitted native code. Compiler expression-tree restrictions and a provider's accepted node set are independent. A manually constructed tree can represent nodes whose C# lambda syntax Roslyn rejects. A valid `Expression.Invoke` can run locally even when a query provider cannot translate it. [Expression trees](https://learn.microsoft.com/en-us/dotnet/csharp/advanced-topics/expression-trees/), [compiler restrictions](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/expression-tree-restrictions), [query providers](https://learn.microsoft.com/en-us/dotnet/api/system.linq.iqueryprovider).

An initial encoding gives each operation a typed data case, then folds the cases into a result. Its syntax can be inspected, rewritten, persisted or replayed. In a final encoding, a generic program constructs its result through an algebra. An interpreter can compute directly while another interpreter builds inspectable syntax. Each interpreter fixes its own representation. A finite user-authored filter language can keep an initial encoding on disk and use final-style dispatch once its constructors have been selected.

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

`Review<Scalar, double, bool>.Outside(new Scalar(new Observation(12.4, 10)), -1, 2)` yields `true`. A `Provider` initialized with `Expression.Parameter(typeof(Observation))` runs the same program with separate numeric and predicate representations. Its final lambda binds that exact parameter object. The provider can inspect subtraction and comparisons without translating a call to `Review.Outside`. The private selector accepts direct member access by construction. Replacing it with an arbitrary selector requires scope-aware parameter substitution that preserves bindings by object identity. Same-named `ParameterExpression` instances are distinct variables.

The scalar computes its residual once. Sharing the residual node in a tree gives the provider an expression graph with a shared object but imposes no server-side temporary or common-subexpression elimination. Scalar `Or` receives two already evaluated operands. The expression interpreter encodes short-circuit evaluation with `OrElse`. The two interpretations agree here under the stated domain of pure, total comparisons and compatible floating-point behavior. A potentially throwing expression forces the algebra to define a suspended right operand or to exclude partial operations. SQL null propagation, NaN comparison and numeric coercion can likewise require a separate translation law. For a first-order predicate AST, construct every leaf using one parameter and fold with `AndAlso` and `OrElse`, choosing `true` and `false` as the respective empty identities. [Expression factory APIs](https://learn.microsoft.com/en-us/dotnet/api/system.linq.expressions.expression), [static interface constraints](https://learn.microsoft.com/en-us/dotnet/csharp/advanced-topics/interface-implementation/static-virtual-interface-members).

### Reducer transforms and effects

A transducer transforms a reducer independently of the input collection and final result. Mapping composes a projection before the reducer. Pairing combines accumulators and applies two reducer steps to a single observed element. Positioning a decode outside the pair decodes once. Pairing two reducers that each include a decode duplicates the work even though both forms compose.

```csharp
public interface IReducer<TState, TItem>
{
    static abstract TState Step(TState state, TItem item);
}

public interface IProjection<TIn, TOut>
{
    static abstract TOut Project(TIn item);
}

public readonly struct Projecting<TMap, TNext, TState, TIn, TOut>
    : IReducer<TState, TIn>
    where TMap : IProjection<TIn, TOut>
    where TNext : IReducer<TState, TOut>
{
    public static TState Step(TState state, TIn item) =>
        TNext.Step(state, TMap.Project(item));
}

public readonly struct Pairing<TLeft, TRight, TLeftState, TRightState, TItem>
    : IReducer<(TLeftState Left, TRightState Right), TItem>
    where TLeft : IReducer<TLeftState, TItem>
    where TRight : IReducer<TRightState, TItem>
{
    public static (TLeftState Left, TRightState Right) Step(
        (TLeftState Left, TRightState Right) state, TItem item) =>
        (TLeft.Step(state.Left, item), TRight.Step(state.Right, item));
}
```

Stopping and completing deserve their own operations when a reducer buffers data or decides it has enough. If one component finds a match and the other computes the maximum, the pair can finish early only when its combined contract permits it. A parallel fold needs a seed identity and an associative merge over partitions. Floating-point summation can violate regrouping equivalence, so reproducible summation needs an explicit partition and merge policy. A finite set of runtime modes can dispatch once into concrete generic instantiations and keep inner iteration specialized. Delegate composition keeps open extension without a Cartesian product of native instantiations. Neither a chain of LINQ operators nor a nested witness type alone establishes optimizer fusion. [Generic static interface members](https://learn.microsoft.com/en-us/dotnet/csharp/advanced-topics/interface-implementation/static-virtual-interface-members), [LINQ execution forms](https://learn.microsoft.com/en-us/dotnet/csharp/linq/get-started/introduction-to-linq-queries).

In LanguageExt **5.0.0-beta-78**, `K<F, A>` encodes a type-constructor application through a witness. Generic operations constrain `F` through `Functor<F>`, `Applicative<F>`, `Monad<F>` or related traits. C# query expressions lower into methods such as `Select` and `SelectMany`, which decide whether a query is a collection, a fallible computation, deferred I/O or a compound interpretation. Query syntax supplies scope and projection. The declared methods supply effect behavior. [NuGet prerelease](https://www.nuget.org/packages/LanguageExt.Core/5.0.0-beta-78), [LanguageExt traits and effects](https://github.com/louthy/language-ext), [query expression translation](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/language-specification/expressions#1223-query-expressions).

| Shape | Semantic decision |
| --- | --- |
| `Fin<A>` / `Validation<E, A>` | An evaluated success or error versus applicative combination that can accumulate independent failures |
| `IO<A>` / `Eff<RT, A>` | Deferred operation with an execution scope versus an effect with a typed capability environment |
| `FinT<M, A>` / `ReaderT<Env, M, A>` | Place failure or environment selection inside an underlying effect constructor |
| `Map` / `Bind` | Transform a value within its effect, or choose and flatten a dependent operation |
| `Traverse` / `TraverseM` | Sequence pointwise effects using the chosen applicative or monadic behavior |
| `Bracket` | Express acquisition, use and release as one resource protocol |

Validate independent export settings applicatively so errors can accumulate, then select a storage implementation from the validated settings. Use `Bind` for that dependency. Independent composition does not imply concurrency, and neither form owns retry semantics by itself. If prepare acquires a lease, protect it across subsequent acquisition and cancellation. If commit can succeed while its response is lost, a stable operation identity and backend outcome discovery are the relevant guarantees. A deferred effect value controls execution timing. Idempotency, cancellation and ownership still belong to the operation contract.

## Attributes, generated declarations and compiler tooling

Attributes encode metadata for a particular reader. A generic attribute specifies a closed constructed attribute type representable in metadata. Targets such as `[return: ...]` and `[field: ...]` select different member sites, including eligible synthesized backing fields. `CustomAttributeData` reads encoded values without running an attribute constructor. `GetCustomAttributes` constructs instances and can execute their code. Nullable reference representation, nullable flow state and `Nullable<T>` are separate. Nullable annotations are represented in metadata where needed, and flow attributes refine compiler facts. `Nullable<T>` is a value-type representation whose boxing yields null for an absent value or boxes the underlying value when present. [Attribute specification](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/language-specification/attributes), [nullable analysis attributes](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/attributes/nullable-analysis).

| Attribute or declaration | Reader and operational consequence |
| --- | --- |
| `DoesNotReturnIf`, `MemberNotNullWhen`, `NotNullIfNotNull` | Compiler propagates stated control-flow and nullability facts. Implementation remains responsible for the associated implication |
| `Conditional`, `CallerArgumentExpression` | Compiler can omit a conditional call or attribute emission, or embed the supplied argument's source text at an omitted argument |
| `InterpolatedStringHandler`, `InterpolatedStringHandlerArgument` | Compiler builds a handler from literal length, hole count and designated call arguments. Constructor `out bool` can skip hole evaluation |
| `Experimental` / `ModuleInitializer` | Compiler reports the attached diagnostic identity or arranges an eligible static initializer call |
| `UnsafeAccessor` | Runtime binds a matching external accessor to an inaccessible member. Member shape, name and compatibility remain a runtime contract |
| `LibraryImport`, `GeneratedRegex`, `LoggerMessage`, `JsonSerializable` | Source generators add managed implementations or metadata under framework-specific contracts |
| `InterceptsLocation` / `InterceptorsNamespaces` | Roslyn can substitute a specific compatible source invocation when the interceptor's namespace is enabled |
| `RequireNamedArguments` | .NET 12 adds a metadata marker in `System.Diagnostics.CodeAnalysis`. Its BCL addition leaves C# enforcement to separate tooling |

Dispatch through an interpolated handler can avoid construction and evaluation when logging is disabled. That also means `$"{NextSequence()}"` cannot be used to advance a required operation inside a suppressible interpolation. Handler conversion performs protocol-defined calls, including overload selection for `AppendFormatted`. A handler taking a receiver through an empty string in `InterpolatedStringHandlerArgument` can make its decision using the object on which the enclosing method is invoked. This is a genuine choice about evaluation, independently of any deferred effect abstraction. [Compiler-interpreted attributes](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/attributes/general), [handler lowering](https://learn.microsoft.com/en-us/dotnet/csharp/advanced-topics/performance/interpolated-string-handler), [named argument marker implementation](https://github.com/dotnet/runtime/pull/138159).

A generator contributes new compilation inputs. Partial methods, properties, indexers, events and constructors provide source declarations a generator can complete, subject to each declaration pair's accessibility, parameter modes, constraints and return shape. `field` in a property accessor addresses its synthesized backing field, which makes a generator's choice of backing state observable to field-targeted metadata. Interception is separate. A generator can emit an interceptor for the location returned by Roslyn's interceptable-location API, with identity tied to current source. An interceptor substitutes one source invocation at compile time. It is unsuitable as a cross-assembly runtime dispatch mechanism. [Partial member reference](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/partial-member), [interception design](https://github.com/dotnet/roslyn/blob/main/docs/features/interceptors.md).

For a frame codec generator, project `ForAttributeWithMetadataName` candidates through `GeneratorAttributeSyntaxContext.TargetSymbol` into immutable value models of member width, byte order and deterministic field order. `ITypeSymbol.UnionCaseTypes` exposes compiler-resolved case types and avoids inferring the model from declaration text. `SymbolEqualityComparer` is appropriate while comparing symbols in their analysis context. The persistent incremental model needs an equality relation over the information that drives output. A record containing an `ImmutableArray<T>` can still compare the underlying storage identity. `WithComparer` lets a graph stage compare contents when they are the actual dependency.

`SyntaxValueProvider.CreateSyntaxProvider` separates cheap syntactic candidacy from semantic projection when an attribute is unavailable as the entry point. Use item-wise `IncrementalValuesProvider<T>` for emitting each codec. Collect the narrower discriminator-to-codec pairs for the shared dispatcher. An edit changing a frame's fields should reach its codec while leaving the dispatcher's stable pairs equal. `Collect` and indiscriminate `Combine` with `CompilationProvider` can widen invalidation. `AdditionalTextsProvider` and `AnalyzerConfigOptionsProvider` expose explicit build inputs. `RegisterPostInitializationOutput` suits invariant declarations, while `RegisterSourceOutput` emits model-dependent source or diagnostics. A unique, stable hint name distinguishes nested and generic declarations. `IOperation` and `ControlFlowGraph` serve analyzers that need resolved operations and control-flow regions instead of concrete grammar. [Incremental generator design](https://github.com/dotnet/roslyn/blob/main/docs/features/incremental-generators.md), [incremental cookbook](https://github.com/dotnet/roslyn/blob/main/docs/features/incremental-generators.cookbook.md), [union symbol API](https://github.com/dotnet/roslyn/pull/84707).

## Borrowing, ownership and segmented decoding

| Surface | Lifetime encoded |
| --- | --- |
| Safe-context / ref-safe-context | Bounds where a value containing managed references or a reference itself can escape |
| `scoped` / `[UnscopedRef]` | Restricts escape or exposes a permitted caller-visible escape dependency |
| `readonly ref` / `ref readonly` | Restricts rebinding the storage versus writing through it. A readonly struct receiver can trigger defensive copies of non-readonly members |
| Ref-like generic instantiation | A constrained interface call can use a ref struct without boxing. The value cannot escape across a suspension where it remains live |
| `Span<T>` / `ReadOnlyMemory<T>` | Lifetime-tracked view versus heap-storable view. The owner still determines when the backing storage can be reused |
| `IMemoryOwner<T>` / `ArrayPool<T>.Rent` | An explicit lease versus a rented array that can exceed requested length. Use the logical extent and relinquish aliases at return. Clearing returned references changes retention of the referenced object graph |
| `IBufferWriter<T>.GetSpan` / `Advance` | Temporarily lends writable storage and commits the initialized prefix. Obtain a new window before writing more |
| `ReadOnlySequence<T>` / `SequencePosition` | Segmented logical input and an opaque position tied to that sequence |
| `PipeReader.AdvanceTo(consumed, examined)` | Completes a read by releasing consumed storage and reporting how far inspection proceeded |

A ref escape proof says nothing about whether a pool has reused the storage. Returning an owner while a previously exposed `ReadOnlyMemory<T>` survives leaves a view over a relinquished lease. Read-only views restrict writes through that view while other aliases can still write. For mutable storage, a ref-returning indexer exposes the actual location and a `ref` conditional selects one location without copying its value. Both candidate references must satisfy the escape required by the result. [Ref safety](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/ref-struct), [ref conditional expression](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/conditional-operator#conditional-ref-expression), [memory ownership](https://learn.microsoft.com/en-us/dotnet/standard/memory-and-spans/memory-t-usage-guidelines).

A copy of `SequenceReader<byte>` is a speculative cursor over the same segments. Advancing a candidate cursor and publishing it only on successful framing separates progress from failure. The return value can own ordinary fields while the cursor still borrows its input.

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

Segments `01 02` and `00 78 00` leave the original reader unchanged. With a third segment `00 00`, the reader returns kind 1, channel 2 and raw value 120 and advances seven bytes. A pipeline can release through the last complete frame and report examined through the actual attempted read. Reporting unprocessed bytes as examined during downstream backpressure can delay the next successful read. EOF with no residual bytes and EOF during a partial frame are separate results. A complete frame can still decode to an unknown kind. Separate byte framing from interpretation of the resulting discriminator. [Sequence and pipe consumption](https://learn.microsoft.com/en-us/dotnet/standard/io/pipelines), [SequenceReader operations](https://learn.microsoft.com/en-us/dotnet/api/system.buffers.sequencereader-1).

`MemoryMarshal.Cast<TFrom, TTo>` reinterprets storage under the representation and alignment rules of its types and platform. Use `BinaryPrimitives` to state endianness when byte order belongs to a wire format. `InlineArrayAttribute` defines inline managed storage with a compiler-recognized index and span projection. It leaves marshalling and native aggregate layout to interop rules. Parsing and formatting protocols can keep textual data in its existing representation through `ISpanParsable<T>`, `IUtf8SpanParsable<T>` or `IUtf8SpanFormattable`. A range or span return makes the owner's lifetime part of the caller contract. [BinaryPrimitives](https://learn.microsoft.com/en-us/dotnet/api/system.buffers.binary.binaryprimitives), [inline array specification](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-12.0/inline-arrays.md), [generic parsing and formatting interfaces](https://learn.microsoft.com/en-us/dotnet/standard/generics/math#parsing-and-formatting-interfaces).

## Async lowering, continuations and demand

Conventional lowering emits an `IAsyncStateMachine` whose `MoveNext` drives execution. The builder and fields store state needed after suspension. An already-completed awaiter can proceed through `IsCompleted` and `GetResult`. An incomplete awaiter registers continuation work and crosses a lifetime boundary. The synchronous prefix can run on the caller thread. `GetAwaiter` can resolve by extension, and `AsyncMethodBuilderAttribute` can select a builder for a task-like type or an eligible method. Those are separate protocols for consuming and producing an awaitable. [Async method return and builder shapes](https://learn.microsoft.com/en-us/dotnet/csharp/asynchronous-programming/async-return-types), [awaitable pattern](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/await).

| Contract | Consequence |
| --- | --- |
| `Task<T>` | Once obtained, the same operation can be awaited repeatedly |
| `ValueTask<T>` | Can contain an inline result, a task or a versioned source. Use single-consumption rules when the source is unknown |
| `IValueTaskSource<T>` / `ManualResetValueTaskSourceCore<T>` | Operation tokens distinguish repeated use of one backing source. A producer owns reset, completion and consumer ownership |
| `ICriticalNotifyCompletion.UnsafeOnCompleted` | Awaiter continuation registration and the builder's execution-context policy are distinct |
| `ConfigureAwait(false)` | Skips trying to resume on a captured synchronization context or scheduler. A thread switch and suppression of `ExecutionContext` are separate decisions |
| `ExecutionContext` / `AsyncLocal<T>` | Carries logical ambient state across asynchronous execution and can retain objects |
| `TaskCompletionSource<T>` / `RunContinuationsAsynchronously` | `TrySet*` arbitrates competing completion paths. The option can keep registered continuations out of the completing thread's stack and lock |
| `Task.WaitAsync` | Bounds the caller's wait. The operation needs its own cancellation or stop contract |
| `CancellationTokenRegistration` | Registration on an already canceled token can run the callback synchronously. Dispose linked sources and registrations when their retention period ends |

### Runtime Async on .NET 12

Runtime Async V2, introduced in the .NET 11 line, remains a distinct lowering in the alpha. Application compilation can opt in with `Features=runtime-async=on` on a capable target. The SDK/source settings and eligible runtime library projects can also choose that lowering, with `UseRuntimeAsync=false` supplying a project opt-out where the build enables it. The old runtime environment switches were removed. Compiler support, runtime execution engine and compatibility of each async method are independent. Conventional builder lowering remains relevant for custom task-like types and unsupported forms. [Origin and build switches](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/runtime#runtime-async), [Roslyn implementation status](https://github.com/dotnet/roslyn/blob/main/docs/Language%20Feature%20Status.md#c-150).

The pinned draft CLI extension describes transition points encoded in IL, methods marked `MethodImplOptions.Async`, and async-capable assemblies referencing a core library containing `System.Runtime.CompilerServices.AsyncHelpers`. `RuntimeFeature.Async` was corrected out of the spec. The runtime selects a suitable async variant, obtains or chains continuation state and preserves context on the paths that require it. A transparent await exposes known task completion to optimization. Tail awaits can remove a continuation in eligible cases. Async variants can tier independently, and Crossgen2 can precompile supported variants. Runtime-visible frames also change how a debugger or profiler reconstructs logical stacks. [Pinned runtime-async CLI draft](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/docs/design/specs/runtime-async.md), [CoreCLR code generation](https://github.com/dotnet/runtime/blob/main/docs/design/coreclr/botr/runtime-async-codegen.md).

The .NET 12 implementation shifts context dispatch for some transparent task awaits. With multiple awaiters or asynchronous continuation registration, the task continuation can carry a captured scheduler or synchronization-context designation directly. That removes an otherwise redundant thread-pool hop before dispatch to the requested context. Inline completion, `ConfigureAwait(false)`, execution-context flow and low-stack fallback remain separate cases. Runtime library changes also removed obsolete Mono-based gates from eligible browser and WASI CoreCLR source configurations. Those changes concern eligible builds. They do not turn arbitrary async streams into runtime-async methods. A compatible covariant `Task<T>`-returning override called through a `Task` return contract can require a thunk that adapts the execution convention. [Context dispatch implementation](https://github.com/dotnet/runtime/pull/137450), [configuration changes](https://github.com/dotnet/runtime/pull/138349), [covariant return and ReadyToRun work](https://github.com/dotnet/core/blob/main/release-notes/11.0/preview/preview7/runtime.md).

### Streaming and ordered publication

`IAsyncEnumerable<T>` is a pull protocol. `MoveNextAsync()` returns `ValueTask<bool>`, and each move must finish before the same enumerator is moved again. `[EnumeratorCancellation]` makes a token passed through `WithCancellation` available to the iterator body under the generated enumeration protocol. `ConfigureAwait` on an async enumerable controls the await of enumeration operations. Async LINQ carries transformations through that enumeration. The consumption contract of a particular operator decides when it materializes or stops. [Async iterator cancellation](https://learn.microsoft.com/en-us/dotnet/csharp/asynchronous-programming/generate-consume-asynchronous-stream), [async LINQ framework provenance](https://learn.microsoft.com/en-us/dotnet/core/compatibility/core-libraries/10.0/asyncenumerable).

| Primitive | Flow-control decision |
| --- | --- |
| `BoundedChannelFullMode.Wait` | `WriteAsync` can wait for capacity. The caller must await it to enforce the capacity at admission |
| `DropOldest` | A full buffer trades completeness for recency |
| `SingleReader` / `SingleWriter` | Caller promises the declared degree of concurrency, allowing implementation specialization |
| `AllowSynchronousContinuations` | Completion can run another participant's work inline, including within a producer's critical section |
| `TryComplete` / `ReadAllAsync` | Declares no further writes with optional error. The reader can still drain buffered values before completion |
| `SemaphoreSlim.WaitAsync` | Limits active entries. Launching one task per item can still create an unbounded wait queue |
| Ordered fan-in | Completion owner accounts for all producers, and sequence gaps govern publication and temporary storage |

Bounded channels around concurrent workers do not bound a separate reorder buffer when the earliest requested result stalls. Issue a fixed set of credits before accepting records and return each credit after the sequence has published or reached a terminal outcome. Then queued inputs, active work and held results share one capacity invariant. A terminal result for a gap must reach the ordered stage. Otherwise later successes can remain trapped there after the failed worker exits. Once a write enters a transaction, cancellation policy belongs to the commit contract, including rollback and discovery after a lost response. [Channels and full modes](https://learn.microsoft.com/en-us/dotnet/core/extensions/channels).

.NET 12 changed the Unix strategy used by `FileStream` and `RandomAccess` for pollable handles. On the affected pipe, socket and character-device paths, `UnixHandleAsyncContext` drives cancellable nonblocking syscalls through epoll or kqueue. Regular files and block devices continue to use thread-pool work. Therefore the same managed async API can carry separate OS-level costs and cancellation behavior according to the supplied handle, even inside one process. A separate Native AOT or browser port must supply equivalent support before making the same scheduling claim. [Unix file and random access implementation](https://github.com/dotnet/runtime/pull/134787), [Unix pipe strategy](https://github.com/dotnet/runtime/pull/134786).

## JSON, HTTP and stream contracts in the alpha

Union serialization projects the case value. Deserialization first chooses a type and then applies its JSON contract. Closed class hierarchies use polymorphic metadata, including inferred closed-type coverage when configured. A wire schema needs its own discrimination policy because CLR cases can project to overlapping JSON shapes. For `int` and `decimal` both cases begin with the number token. Two record cases both named with a `Value` property can overlap for a structural classifier even when their CLR members differ in type. [Pinned System.Text.Json declarations](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/src/libraries/System.Text.Json/ref/System.Text.Json.cs#L1246-L1284), [original union serializer support](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/libraries#systemtextjson-improvements).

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

| Surface | Design boundary |
| --- | --- |
| `JsonTypeInfoKind.Union` / `JsonUnionCaseInfo` | Contract metadata supplies the allowed cases and their serializable types |
| `JsonUnionTypeStructuralClassifier` | Selects from root object-property shape and required members. Zero or ambiguous candidates can produce `JsonException` |
| `JsonTypeClassifierFactory` / `JsonTypeClassifierContext` | Select a classifier from contract metadata. A classifier can inspect the UTF-8 reader and resolve an explicit wire discriminator |
| `JsonUnionAttribute.TypeClassifier` / options `TypeClassifiers` | Choose per-union or shared classifier registration. Source-generated options can register the latter for generated metadata |
| `JsonPolymorphicAttribute.InferClosedTypePolymorphism` | Requests compatible descendants for a closed hierarchy. A generated context must contain the necessary metadata |
| `JsonDerivedType(typeof(Derived<>), ...)` | Resolves open registrations across closed base type arguments. `SYSLIB1229` identifies source-generation cases it cannot resolve |
| `SerializeAsyncEnumerable` | Writes to `Stream` or `PipeWriter`, including overloads taking `JsonTypeInfo<T>`. `topLevelValues: true` produces LF-delimited top-level JSON |

The .NET 12 serializer now permits a setter-only collection property to participate in deserialization, including in generated metadata. The object converter can create the collection and deliver it to the setter. Populate-in-place still needs a readable existing instance. A different .NET 12 change makes pipe-backed asynchronous serialization dispose active enumerators when a pipe reader completes, unwinding nested enumerators inner to outer while preserving pending-operation and disposal failures. Serializer ownership of enumeration does not confer ownership of a resource the producer never transfers. [Setter-only collection implementation](https://github.com/dotnet/runtime/pull/137587), [pipe completion and enumeration cleanup](https://github.com/dotnet/runtime/pull/138970).

| .NET 12 alpha member | Representation or policy exposed |
| --- | --- |
| `HttpClient.QueryAsync` | Sends HTTP QUERY with nullable `Uri` or string target, optional cancellation via overload and an `HttpContent?` request body. The convenience method follows normal response buffering. Use a request message and `ResponseHeadersRead` when the consumer owns streaming |
| `SseParser.Create<T>(Stream, SseParserOptions<T>)` | Couples an `SseItemParser<T>` with `MaxBufferSize` in bytes. The limit governs parser buffering. Consumer queues need their own capacity |
| `UriCreationOptions.AllowImplicitFilePaths` | Supplies a policy for interpreting path-like input as implicit file URIs. `Uri` also explicitly implements `IParsable<Uri>` with relative-or-absolute parsing and implicit file paths disabled |
| `BrotliDecompressionOptions.MaxWindowLog2` | Carries a decoder window bound into `BrotliStream` or `BrotliDecoder` construction. Its default is 24. A window limit and a total decompressed-byte limit address different costs |
| `ZstandardCompressionOptions.HashLog2` / `ChainLog2` | Expose compression table sizes and corresponding static min/max values. Changing the compression strategy can alter their effect |

The pinned alpha source contains the public signatures. HTTP QUERY defines a safe, idempotent method with query content at the HTTP layer. Replay still requires repeatable request content and compatible servers and intermediaries. A query consumer can combine a lazy SSE parser with ordered publication, but the HTTP response, parser buffer and downstream credit limit each belong to a separate owner. [HTTP QUERY standard](https://www.rfc-editor.org/rfc/rfc10008.html), [pinned HTTP implementation](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/src/libraries/System.Net.Http/src/System/Net/Http/HttpClient.cs#L443-L507), [SSE parser options](https://github.com/dotnet/runtime/pull/132275), [URI parser contract](https://github.com/dotnet/runtime/pull/134112), [implicit file paths](https://github.com/dotnet/runtime/pull/133058), [Brotli options](https://github.com/dotnet/runtime/pull/135846), [Zstandard options](https://github.com/dotnet/runtime/pull/135120).

## CoreCLR specialization and numerical semantics

CoreCLR commonly tiers quickly generated code to optimized code. Dynamic PGO feeds branch and call-target information into Tier 1, while on-stack replacement can redirect an already-running loop. Shared reference-type generic instantiations use dictionaries for exact-type information. Value-type instantiations often get distinct native bodies. A generic struct policy can preserve inline state and enable devirtualization, while an exponential number of policy combinations can grow the AOT image or JIT code cache. A steady-state claim must specify the execution engine, tier, input distribution and instruction set. [CoreCLR implementation notes](https://github.com/dotnet/runtime/tree/main/docs/design/coreclr/botr), [tiering and optimization configuration](https://learn.microsoft.com/en-us/dotnet/core/runtime-config/compilation).

**Generic virtual calls.** The .NET 12 alpha JIT can guard devirtualization on both the receiver's class and the generic method instantiation. A shared call site can see multiple method instantiations even with a monomorphic receiver. These versions profile class and method frequencies separately, so the guessed pair can fail even if each observation is individually common. For example, a site that calls `A.Process<int>` or `B.Process<string>` can favor `A` and `Process<string>` independently. The generic virtual target lookup stays on the fallback path. This improves eligible fast paths without turning a generic interface call into a source-level specialization guarantee. [Implementation and profile-correlation limitation](https://github.com/dotnet/runtime/pull/132361), [alpha JIT import and guard selection](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/src/coreclr/jit/importercalls.cpp#L8638-L8653).

**Multiple promoted fields.** Physical promotion lets the JIT track fields of a struct as independent values. The alpha's `GT_STORE_LCL_VARS` can write multiple promoted fields from one struct-producing call or intrinsic. It can consume register returns directly or extract byte ranges into separate scalar locals, with a stack temporary still possible where lowering cannot use the register form. This matters when an expression returns a product of accumulator values across a method boundary. A managed struct representation and a conventional ABI result can still permit register-resident consumption, depending on the fields, architecture and optimization context. [Physical promotion change](https://github.com/dotnet/runtime/pull/137358), [multi-local IR in the alpha](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/src/coreclr/jit/gentree.h#L4027-L4060).

**Collections and search.** Internal `Vector128.EnumerateMatches` and `EnumerateMatchesReverse` let CoreLib process set lanes without open-coding repeated extraction of the most significant bits. The Arm64 implementation can use narrowing shifts for those match masks. The alpha's string, span and `SearchValues<T>` implementations can therefore improve without gaining new public overloads. For recurring searches, retain a `SearchValues<T>` with the corresponding needle set and comparison semantics. For a one-off search, its construction is part of the cost. [CoreLib lane-mask change](https://github.com/dotnet/runtime/pull/138805), [public search contract](https://learn.microsoft.com/en-us/dotnet/api/system.buffers.searchvalues-1).

| Mechanism | Representation or numerical policy |
| --- | --- |
| `Vector<T>` / `Vector128<T>` to `Vector512<T>` | Process-dependent portable width versus explicit block and tail sizes |
| `ZipLower`, `ZipUpper`, `UnzipEven`, `UnzipOdd` | Interleave or recover lanes. A four-lane lower zip of `[a,b,c,d]` and `[e,f,g,h]` is `[a,e,b,f]` |
| `ConcatLowerUpper` and sequence constructors | Select vector halves or build coefficient patterns with geometric, alternating and harmonic sequence members |
| `TensorPrimitives` | Span-oriented kernels whose length, overlap and numeric rules come from each operation |
| `IBinaryInteger<T>` / `IFloatingPointIeee754<T>` | Generic operations for integer bit and endian semantics versus IEEE rounding, special values and fused operations |
| `Decimal32`, `Decimal64`, `Decimal128` | IEEE decimal floating-point with special values and decimal exponent/coefficient operations through `IDecimalFloatingPointIeee754<T>` |
| `TryParsePartial` | Returns the consumed prefix length along with a parsed numeric value, leaving delimiter and residual-input handling to the caller |
| `Wasm.RelaxedSimd` | Platform intrinsics include `SwizzleNative`, `LaneSelectNative`, `DotProductAddNative` and `MultiplyAddEstimate`. Engine-permitted variation is part of the contract |

The inherited lane APIs describe the resulting lanes independently of instruction selection. A structure-of-arrays layout can vectorize calibration by keeping one channel contiguous, then interleave only at publication. An array of structures can favor whole-record operations and may need lane rearrangement for channel kernels. Fused multiply-add rounds differently from separate multiply and addition. A scalar tail must use the same numerical contract where results must agree across block boundaries. For WebAssembly, prefer the strict operation when exceptional values, ambiguous masks or platform-specific rounding would change the domain result. Gate the relaxed implementation on `RelaxedSimd.IsSupported` and keep bounds and tail behavior independent of which path executes. [Alpha intrinsic signatures](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/src/libraries/System.Runtime.Intrinsics/ref/System.Runtime.Intrinsics.cs#L12020-L12047), [relaxed SIMD implementation](https://github.com/dotnet/runtime/pull/130050), [lane operation provenance](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/runtime#simd-lane-construction-and-composition), [TensorPrimitives](https://learn.microsoft.com/en-us/dotnet/api/system.numerics.tensors.tensorprimitives), [pinned decimal and parsing APIs](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/src/libraries/System.Runtime/ref/System.Runtime.cs#L11468).

Other boundaries still determine the measured cost. Escape analysis can remove some allocations and bounds-check elimination can prove some index guards redundant. Write barriers and the card table track relevant managed reference writes even when the fields belong to a value type. Pinning an existing object constrains compaction while it remains pinned. An allocation explicitly made pinned can use the pinned object heap. Large object allocations carry their own collection and compaction policy. `AggressiveInlining` changes the inliner's treatment and `AggressiveOptimization` can bypass the usual tiering and dynamic profiling path. A value-type kernel depends on its exact instantiation and invocation shape. The inherited x64 startup baseline is x86-64-v2 on the documented desktop platforms. An intrinsic such as `Avx2` requires its own `IsSupported` branch. [GC design](https://github.com/dotnet/runtime/blob/main/docs/design/coreclr/botr/garbage-collection.md), [method implementation options](https://learn.microsoft.com/en-us/dotnet/api/system.runtime.compilerservices.methodimploptions), [runtime baseline provenance](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/runtime#updated-minimum-hardware-requirements).

## Native AOT, reflection and the native ABI

Trimming reasons about what remains reachable. Native AOT must also emit the native code for each reachable operation. `DynamicallyAccessedMembers` annotates requirements on flowing type values. `DynamicDependency` supplies a dependency invisible to ordinary call analysis. Neither can supply an unbounded set of runtime-generated generic instantiations. `RequiresUnreferencedCode` and `RequiresDynamicCode` describe different caller obligations. `RuntimeFeature.IsDynamicCodeSupported` and `IsDynamicCodeCompiled` distinguish whether a runtime can execute dynamic code and whether it compiles that code to native instructions. A static discriminator-to-codec registry can make every supported payload and constructed generic call reachable at publish time. Arbitrary assembly loading requires a different deployment contract. [Native AOT deployment](https://learn.microsoft.com/en-us/dotnet/core/deploying/native-aot/), [trimming diagnostics and patterns](https://learn.microsoft.com/en-us/dotnet/core/deploying/trimming/fixing-warnings).

ReadyToRun retains a fallback execution path and uses runtime fixups, with composite ReadyToRun widening the precompiled version bubble. ReadyToRun can also specialize `Comparer<T>.Default` and `EqualityComparer<T>.Default` through precompiled helpers, preserving the managed comparison contract. Native AOT publishes a target-specific executable or supported native library, with platform and interop restrictions. `PublishAot`, `PublishTrimmed` and `IsAotCompatible` express different build and library choices. A collectible `AssemblyLoadContext` requires the absence of retaining roots before unload completes. The .NET 12 native-hosting `coreclr_load_context` option adds an explicit identifier for grouping components into a shared context. Reusing the identifier chooses shared type identity and dependency resolution for those components. [ReadyToRun](https://learn.microsoft.com/en-us/dotnet/core/deploying/ready-to-run), [default comparer specialization provenance](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-11/runtime), [native component hosting context design](https://github.com/dotnet/runtime/blob/main/docs/design/features/native-hosting-load-context.md), [native hosting implementation](https://github.com/dotnet/runtime/pull/135460), [cooperative unload](https://learn.microsoft.com/en-us/dotnet/standard/assembly/unloadability).

| Native or .NET 12 API | Ownership or representation |
| --- | --- |
| `LibraryImport`, `CustomMarshaller`, `MarshalUsing` | Generated projection of a managed signature and selected native marshalling shape |
| `DisableRuntimeMarshalling` | Changes the assembly's runtime-marshalling rules. Blittability and ABI compatibility still need independent reasoning |
| `SafeHandle`, `DangerousAddRef`, `DangerousRelease` | Managed native resource ownership or an explicit lease while code uses the raw handle |
| `fixed`, `GCHandle`, `GC.KeepAlive` | Lexical pinning, a configured handle root or pin, and reachability to a named program point respectively |
| `UnmanagedCallersOnly`, `delegate* unmanaged`, `UnmanagedCallConv` | Define compatible callback entry and native calling convention |
| `SuppressGCTransition` | Opts an eligible short, nonblocking native call into omitting transition setup. Native callbacks and blocking change the applicable contract |
| `SetLastError` | Captures native last-error state for retrieval through `Marshal.GetLastPInvokeError` |
| `ExtendedLayoutAttribute` | Selects an extended layout encoding, mutually exclusive with `StructLayout` and `InlineArray` |
| `Pointer.PointerType` / `Pointer.Value` | Expose boxed reflection pointer type and its `void*` address. Address comparison alone cannot establish pointer-type identity |
| `ComWrappers.GetOrCreateComInterfaceForObject` | The overload with `in Guid interfaceId` returns a COM reference for a requested interface. `StrategyBasedComWrappers` additionally offers a generic interface overload |
| `OperatingSystem.IsApplePlatform`, `IsOpenBSD`, `IsSolaris`, `IsIllumos` | Identify runtime platforms. A predicate's presence leaves actual support and workload availability to their own platform contracts |
| `ExceptionHandling.GetCurrentException()` | Observes the in-flight exception on the current thread for diagnostics during filters or handlers. Nested exception handling can temporarily change the observation |

A COM interface query returns a caller-owned reference. Wrapper caching remains separate from ownership of that reference and from failure to resolve a requested interface. A reflection `Pointer` can cite the declared pointer type even when its address is null. Those APIs permit diagnostics and typed projection while preserving the underlying reference and lifetime obligations. [.NET 12 COM interface selection](https://github.com/dotnet/runtime/pull/134354), [reflection pointer APIs](https://github.com/dotnet/runtime/pull/137769), [alpha platform predicates](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/src/libraries/System.Runtime/ref/System.Runtime.cs#L4973-L4993), [current-exception implementation contract](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/src/libraries/System.Private.CoreLib/src/System/Runtime/ExceptionServices/ExceptionHandling.cs#L46-L63).

Pointer width, integer width, layout, symbol naming and ownership derive from the platform header and ABI. C `long` varies by ABI while C# `long` remains 64 bits. C Boolean representations can differ from Win32 `BOOL`. A synchronous native call can pin a span for its call duration, then project only the extent the ABI reports written. An asynchronous native operation retaining an address requires a pin or independently owned native allocation through confirmed completion. A callback and its managed context have their own deregistration and thread-affinity contract. `GC.KeepAlive` preserves reachability until a program point while conferring no pin. [Interop best practices](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/best-practices), [generated P/Invoke and marshalling](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/pinvoke-source-generation), [native type marshalling](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/type-marshalling).

### Updated memory safety preview

```xml
<PropertyGroup>
  <TargetFramework>net12.0</TargetFramework>
  <LangVersion>preview</LangVersion>
  <AllowUnsafeBlocks>true</AllowUnsafeBlocks>
  <Features>$(Features);updated-memory-safety-rules</Features>
</PropertyGroup>
```

Preview syntax relaxes operations that only create or propagate pointer values. The feature flag adds caller obligations and treats `unsafe` on a member as a *requires-unsafe* declaration. A lexical `unsafe { ... }` block or `unsafe(expression)` supplies an unsafe context in the body. Safety metadata including `MemorySafetyRulesAttribute` lets a consuming compilation interpret an assembly's contract. An updated-rule build can classify native imports and layout fields explicitly with `safe` or `unsafe`. Such a declaration describes caller obligations and leaves the memory proof with the implementation or native caller. The .NET 12 runtime repo has continued opting framework libraries into the updated rules, alongside migration tooling. Library enrollment does not enable the project setting for an application consuming those libraries. [Memory safety preview and activation](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/unsafe-code#the-updated-memory-safety-model-preview), [runtime migration and enrolled target frameworks](https://github.com/dotnet/runtime/pull/139376).

```csharp
public static class NativeSamples
{
    public static unsafe ushort ReadHostOrder(ushort* sample) => unsafe(*sample);
}
```

The signature exposes the obligation for a valid, aligned, readable address. The expression marks the dereference. The returned value uses host byte order. A bounded wire decode can instead take a `ReadOnlySpan<byte>` and call `BinaryPrimitives.ReadUInt16LittleEndian`, with the byte-order decision visible separately from pointer handling. Under the preview rules, an unsafe parameterless constructor also changes whether a type satisfies `new()` or `struct`. An unsafe context at an expression site can discharge that obligation for an instantiation. A field or base-type declaration follows separate restrictions. [Unsafe Evolution specification](https://github.com/dotnet/csharplang/blob/main/proposals/unsafe-evolution.md).

## WebAssembly execution and runtime deployment

.NET 12's CoreCLR WebAssembly work combines interpreted IL, RyuJIT/Crossgen2 ReadyToRun generation, and Native AOT for supported configurations. A browser executing ReadyToRun WebAssembly consumes portable precompiled code. Browser execution is distinct from emitting executable machine code with the desktop JIT. Composite R2R can precompile multiple assemblies within a broader version bubble, trading compilation and package structure against performance and startup requirements. Browser and WASI targets have different native host contracts. The desktop SDK artifact establishes its own SDK and runtime contents. Browser runtime packs, workload manifests and WASI toolchains require independent evidence. [CoreCLR WebAssembly program](https://github.com/dotnet/runtime/issues/134337), [browser composite ReadyToRun implementation](https://github.com/dotnet/runtime/pull/134618), [WASI composite ReadyToRun implementation](https://github.com/dotnet/runtime/pull/133265).

| Status | Artifact or source capability |
| --- | --- |
| Integrated .NET 12 alpha source | CoreCLR browser and WASI ReadyToRun work, with interpreter support and target-specific cross-compilation |
| Merged component source | Browser-wasm64 CoreCLR interpreter plumbing covers memory64, generated call helpers, JS interop and WebCIL. That change rejects ReadyToRun for wasm64 pending its separate implementation |
| Merged component source | `WasmNativeFlavor` selects Development or Production native browser runtimes independently of Debug and Release. Explicit `EnableDiagnostics` overrides the flavor. Managed event delivery can remain available without native EventPipe |
| Merged component source beyond pinned alpha | Native AOT WASI shared libraries and `WasmComponentTypeWit` input support. The pinned alpha's Native AOT WebAssembly targets still reject `NativeLib=Shared` |
| Tracked deployment work | Defaulting customer workloads to CoreCLR, distributing packs, staged R2R loading, and retiring selected Mono runtime and cross-AOT packs remain tracked per workload |

The source default described for the native browser flavors is Development for build and Production for publish. Publish uses its own effective diagnostics choice even for a child build or native relink. Native AOT WASI shared-library support provides a componentization primitive and does not establish compatibility for arbitrary packages or WASI hosts. On the current integration line, Apple Native AOT also moves several platform-framework references to the Mach-O archive members that actually use them. Linker extraction can therefore determine framework dependencies instead of passing the same dependency flags for every application. [Browser memory64 implementation](https://github.com/dotnet/runtime/pull/138166), [browser runtime flavors](https://github.com/dotnet/runtime/pull/137014), [pinned WASM Native AOT targets](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/runtime/src/coreclr/nativeaot/BuildIntegration/Microsoft.NETCore.Native.Wasm.targets#L24), [WASI component support](https://github.com/dotnet/runtime/pull/139481), [Apple Native AOT linking](https://github.com/dotnet/runtime/pull/139316), [Mono pack tracking](https://github.com/dotnet/runtime/issues/134397), [daily channel selection](https://learn.microsoft.com/en-us/dotnet/core/tools/dotnetup/concepts/channels).

## Compiler work beyond C# 15

Roslyn feature branches record implementation work. Language Design Meeting proposals describe candidate semantics. A compiler in the daily SDK can expose only work integrated into that compiler. `LangVersion=preview` selects features implemented and enabled there, and feature-specific compiler switches can still apply. [Pinned Roslyn status in the SDK revision](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/roslyn/docs/Language%20Feature%20Status.md), [current Roslyn working set](https://github.com/dotnet/roslyn/blob/main/docs/Language%20Feature%20Status.md#working-set-c), [C# 16 design focus](https://github.com/dotnet/csharplang/discussions/10276).

| Work item | Open language or compiler question |
| --- | --- |
| Dictionary expressions | Dedicated key/value syntax and collection target semantics, building beyond existing constructor arguments |
| Type parameter inference from constraints | Inferring a dependent type from a constraint where current inference requires an ordinary information-bearing argument |
| Target-typed static member access and typeless extension receivers | Applying contextual type information at member lookup sites whose receiver otherwise lacks a standalone type |
| Null-conditional await and chained relational comparison | Candidate grammar and semantics for absence-aware awaits and ordered tests with intermediate evaluation |
| Modifier ordering, compound assignment in initializers, extension constants | Separate tracked implementations for grammar and binding changes |
| Runtime Async Streams | Separate Roslyn work on runtime-assisted async iterators while `IAsyncEnumerable<T>` remains the existing public pull protocol |
| Closed enums | Design work on enum representability and exhaustive coverage, with conversion and flags semantics still under design |
