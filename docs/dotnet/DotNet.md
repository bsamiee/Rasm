# [CSHARP_AND_DOTNET]

Language, library, and runtime behavior behind the C# this workspace compiles, for the frameworks its projects target.

Use [functional C#](../functional/CSharp.md) for the form code takes, [Rhino](Rhino.md) for plug-in code, [MSBuild](MSBuild.md) for builds, and [DotNet](../DotNet.md) for project files, targets, and settings. Skills hold package members: `dotnet:languageext`, `dotnet:thinktecture`, `dotnet:mapperly`, `dotnet:memory`, and `dotnet:ui`.

## [01]-[VERSIONS]

Compiler, framework, and runtime move apart, and each decides a different thing:

| [INDEX] | [CHOICE]                | [DECIDES]                                         | [HERE]                                            |
| :-----: | :---------------------- | :------------------------------------------------ | :------------------------------------------------ |
|  [01]   | SDK on the path         | Compiler, analyzers, and build logic              | Daily build of the next major, `dotnet --version` |
|  [02]   | `LangVersion`           | Grammar, inference, and binding                   | `preview` in every project                        |
|  [03]   | `TargetFramework`       | Library members and compiler types a project sees | `net10.0` where Rhino loads it, else `net11.0`    |
|  [04]   | Runtime the host starts | JIT, garbage collector, and library behavior      | Rhino's bundled runtime for a plug-in             |

- Members of a newer framework need a project targeting it, or `NET11_0_OR_GREATER` in one that targets both
- Shared build files generate the compiler types an older framework lacks, so `closed` and `union` compile in every project
- Compiled code keeps the overloads, conversions, and `switch` cases it was built with. Rebuild consumers when a library adds a case or overload

Syntax past C# 14, and what each form needs:

| [INDEX] | [FEATURE]                                                | [NEEDS]                                                       |
| :-----: | :------------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | `closed` hierarchies, `union` declarations               | `IsClosedTypeAttribute`, `UnionAttribute`, `IUnion`           |
|  [02]   | Collection expression arguments (`[with(comparer), ..]`) | Constructor or builder taking the argument                    |
|  [03]   | Extension indexers                                       | Named receiver                                                |
|  [04]   | Labeled `break` and `continue`                           | Label on an enclosing loop or `switch`                        |
|  [05]   | Static interface members without `abstract`              | Nothing further                                               |
|  [06]   | Attributes on union cases (`[param: Tag(1)] Ack`)        | Attribute accepting parameters                                |
|  [07]   | Type arguments inferred from constraints                 | `Features` `type-parameter-inference-from-constraints`, unset |
|  [08]   | Memory safety rules, `safe` and `unsafe` contracts       | `MemorySafetyRulesVersion` `2`, unset                         |

These proposals have no form in the compiler: dictionary expressions (`["a": 1]`), `closed enum`, `case` declarations inside a `union`, members on a typeless collection expression, target-typed statics (`.Ordinal`), `await?`, chained comparisons (`a <= b <= c`), and extension constants. [Feature status](https://github.com/dotnet/roslyn/blob/main/docs/Language%20Feature%20Status.md)

## [02]-[CLOSED_VALUES]

Closed records hold states that share a base, and unions join types that exist already:

```csharp
public sealed record Ack(uint Sequence);
public sealed record Resend(uint Expected);
public sealed record Reject(int Code);
public readonly union Reply(Ack, Resend, Reject);
public closed record Link {
    public sealed record Open(uint Next) : Link;
    public sealed record Faulted(int Code) : Link;
    public (Link Next, Reply Reply) Receive(uint sequence)
        => this switch {
            Open { Next: var next } when sequence == next => (new Open(unchecked(next + 1u)), new Ack(next)),
            Open { Next: var next } => (this, new Resend(next)),
            Faulted { Code: var code } => (this, new Reject(code)),
        };
}
```

`Link` is a state machine: folding inputs through `Receive` replays a session with nothing sent, and the replies come back as values in order.

Closed hierarchies:
- Direct subtypes sit in the declaring assembly. Seal each, as an open one lets any assembly derive below it
- Guarded arms cover nothing, so a guarded case needs an unguarded arm after it (CS8846)
- Generic cases must name their type parameters in the base (CS9383), so a hierarchy with a case over any `T` stays `abstract`
- Cases added later throw `SwitchExpressionException` in assemblies built before them

Unions:
- Generated unions hold one `object?`, so a value type boxes when it enters and a pattern unboxes it
- Types declared for a union are sealed records, as a struct gains nothing there
- `default(Reply)` holds no case and throws in a `switch` with no `null` arm, which the compiler does not report
- Cases match by the type of the value held, so give 2 roles of one scalar 2 types
- `Reply?` adds an outer absence, and a `null` arm matches both that and an empty union
- Hand-written `[Union]` structs store values inline and expose `TryGetValue(out Ack)` per case and `HasValue`, which patterns call without boxing

Patterns and copies:
- Patterns can read a property once, twice, or in another order, so bind a value whose reads have an effect before the `switch`
- `with` shares reference members between copies, and arrays inside a record compare by reference
- `default` and array cells of a struct skip its constructor, so a struct with an invariant treats zero as a state

[Closed hierarchies](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-15.0/closed-hierarchies.md) · [Unions](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-15.0/unions.md) · [Case attributes](https://github.com/dotnet/csharplang/blob/main/proposals/union-case-attributes.md)

## [03]-[CONSTRUCTION_AND_BINDING]

- Collection expressions take storage and duplicate handling from their target, and a set keeps one of equal values
- Spreads run at once, so a source without an end never returns
- `new Dictionary<K, V>(entries, comparer)` throws where `entries` repeats a key, and `{ [key] = value }` after it replaces
- Collection expressions have no type of their own. Give one a target (`ImmutableArray.CreateRange<int>([1, 2, 3])`) before calling an extension
- Members of a type win over extensions, so an extension stops being called once a rebuilt type gains that member
- Arrays convert to spans during binding, so an added span overload takes calls an `IEnumerable<T>` overload served before
- `[OverloadResolutionPriority]` picks between applicable overloads of one type
- Type parameters that appear in a constraint alone need explicit arguments at the call, as inference reads neither constraints nor the target
- Lambdas returning a value on one path and an error on another state their result (`static Fin<int> (row) => …`), as no common type is inferred
- Attributes on a record parameter stay on the parameter. `[property: JsonPropertyName("data")]` reaches the property a serializer reads
- `scoped` keeps a reference inside a call, and `[UnscopedRef]` lets a struct member return a reference to its own storage
- Readonly receivers copy a struct before a member not marked `readonly`
- Interpolated string handlers can skip holes, and `[Conditional]` skips arguments, so neither holds a call the program needs

[Collection arguments](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-15.0/collection-expression-arguments.md) · [Extension indexers](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-15.0/extension-indexers.md) · [Span conversions](https://github.com/dotnet/csharplang/blob/main/proposals/csharp-14.0/first-class-span-types.md) · [Ref safety](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/ref-struct)

## [04]-[QUERIES_AND_TREES]

Query clauses become lambdas passed to `Select` and `SelectMany` of the source's type:
- First source of a query runs while the query is built, and every later one inside a lambda. Over `IO`, put a host read there in `IO.lift`
- Spans, `ref` locals, and `in` parameters cannot enter a clause, as no lambda holds them
- `let` is a `Select` that runs once per element in process, and a provider translating the query can repeat its expression

Libraries that read a member selector (`static state => state.Name`) receive a tree, never a compiled function:
- Reuse the `ParameterExpression` objects a body already names. New parameters of the same name are unbound
- One node placed twice runs twice. `Expression.Block` with an assigned variable evaluates it once under `Compile`
- Providers translating a tree (SQL) reject nodes they do not know, `Block` and `Invoke` among them, and set their own rules for null and NaN
- Captured variables are member reads on a closure object, which a provider binds as a parameter or refuses
- `AsEnumerable()` moves the operators after it from the provider into the process

[Expression factories](https://learn.microsoft.com/en-us/dotnet/api/system.linq.expressions.expression) · [Tree restrictions](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/expression-tree-restrictions)

## [05]-[SOURCE_GENERATORS]

Generators run on every edit, so each pipeline step hands on the least data its output reads:

```csharp
[Generator]
public sealed class FrameGenerator : IIncrementalGenerator {
    public void Initialize(IncrementalGeneratorInitializationContext context) {
        IncrementalValuesProvider<FrameModel> frames = context.SyntaxProvider.ForAttributeWithMetadataName(
            "WireFrameAttribute", static (_, _) => true, static (found, token) => FrameModel.Read((INamedTypeSymbol)found.TargetSymbol, token));
        context.RegisterSourceOutput(frames, static (output, frame) => output.AddSource(frame.Hint, frame.Codec));
        context.RegisterSourceOutput(frames.Select(static (frame, _) => (frame.Name, frame.Tag)).Collect(), static (output, rows) => Dispatch.Write(output, rows));
    }
}
```

- Models are records of strings and numbers with structural equality. `ImmutableArray<T>` members compare by reference and need a comparer
- Equal models stop the pipeline, so an edit of a field type rewrites its codec and leaves the dispatcher alone
- Combining `CompilationProvider` reruns a step on every edit in the project
- `Collect()` goes after each item is reduced, for output that needs all of them
- Combine a step with `AnalyzerConfigOptionsProvider` through one selected value, as the provider changes whole
- Hint names state enough to separate nested and generic types
- `ITypeSymbol.UnionCaseTypes` lists the cases of a union
- Use [architecture](../architecture/CSharp.md) for how a generator is packed

[Incremental generators](https://github.com/dotnet/roslyn/blob/main/docs/features/incremental-generators.md) · [Cookbook](https://github.com/dotnet/roslyn/blob/main/docs/features/incremental-generators.cookbook.md)

## [06]-[STREAMS]

Bytes arrive in segments of any size, so a decoder returns what it read and how far it looked:

```csharp
public sealed record Frame(short Channel, int Reading);
public sealed record Need(long Bytes);
public sealed record Unknown(byte Kind);
public readonly union FrameRead(Frame, Need, Unknown);
internal static class Frames {
    private const byte Kind = 1;
    private const int Width = sizeof(byte) + sizeof(short) + sizeof(int);
    internal static async ValueTask<(FrameRead Read, bool Ended)> ReadAsync(PipeReader pipe, CancellationToken token) {
        ReadResult held = await pipe.ReadAsync(token).ConfigureAwait(false);
        (FrameRead read, SequencePosition consumed, SequencePosition examined) = Decoded(held.Buffer);
        pipe.AdvanceTo(consumed, examined);
        return (read, held.IsCompleted);
    }
    private static (FrameRead Read, SequencePosition Consumed, SequencePosition Examined) Decoded(ReadOnlySequence<byte> input) {
        SequenceReader<byte> cursor = new(input);
        return cursor.TryReadExact(Width, out ReadOnlySequence<byte> frame)
            ? (Decoded(frame, stackalloc byte[Width]), cursor.Position, cursor.Position)
            : (new Need(Width - cursor.Remaining), input.Start, input.End);
    }
    private static FrameRead Decoded(ReadOnlySequence<byte> frame, Span<byte> bytes) {
        frame.CopyTo(bytes);
        return bytes[0] switch {
            Kind => new Frame(BinaryPrimitives.ReadInt16LittleEndian(bytes[1..]), BinaryPrimitives.ReadInt32LittleEndian(bytes[(1 + sizeof(short))..])),
            byte kind => new Unknown(kind),
        };
    }
}
```

- Results hold copied values, so the pipe takes its buffer back before anyone awaits further work
- `examined` reaches the end only when the frame is short. Reporting complete bytes as examined leaves them unread until more arrive
- `Need` at the end of input tells a clean end from a truncated frame by its size
- Input that ended can still hold whole frames, so the caller reads on until `Need`
- `FirstSpan` alone misreads a frame crossing 2 segments
- `BinaryPrimitives` states byte order, and `MemoryMarshal.Cast` takes the machine's order and alignment
- Spans end with their call, as no field, lambda, `await`, or iterator holds one. Methods returning `IO` or a task take `ReadOnlyMemory<T>`
- Pooled buffers can be longer than asked, so read the logical length, and drop each view before the release
- `IBufferWriter<T>.GetSpan` ends its loan at `Advance`. Ask again for the next write

[Pipelines](https://learn.microsoft.com/en-us/dotnet/standard/io/pipelines) · [Memory ownership](https://learn.microsoft.com/en-us/dotnet/standard/memory-and-spans/memory-t-usage-guidelines)

## [07]-[ASYNC]

- `ValueTask` results are awaited once, as their source can be reused after `GetResult`. `Task` can be awaited again
- Library awaits take `ConfigureAwait(false)`, which skips the captured context and leaves `AsyncLocal<T>` flowing
- Completed awaits continue on the same stack, so code after an `await` can still run on the caller's thread
- `TaskCompletionSource<T>` takes `RunContinuationsAsynchronously`, or a consumer runs inside the thread and lock completing it
- `Task.WaitAsync(token)` ends the wait and leaves the operation running. Pass the token to the operation to end it
- Callbacks registered on a canceled token run at once, inside `Register`
- Async iterators run nothing until the first move, and take their token through `[EnumeratorCancellation]`
- Bounded channels limit what waits in the queue. Limit work past it with a semaphore entered before accepting and released after publishing
- `BoundedChannelFullMode.DropOldest` suits values a newer one replaces, never a sequence a consumer must see whole
- `SingleReader` and `SingleWriter` are promises the channel trusts without a check

[Task-like types](https://learn.microsoft.com/en-us/dotnet/csharp/asynchronous-programming/async-return-types) · [Channels](https://learn.microsoft.com/en-us/dotnet/core/extensions/channels) · [`ConfigureAwait`](https://devblogs.microsoft.com/dotnet/configureawait-faq/)

## [08]-[SERIALIZATION]

Wire names are stated at the type, so a renamed case still reads stored files:

```csharp
[JsonPolymorphic(TypeDiscriminatorPropertyName = "kind")]
[JsonDerivedType(typeof(Instant), "instant")]
[JsonDerivedType(typeof(Averaged), "average")]
public closed record Reading {
    public sealed record Instant(double Value) : Reading;
    public sealed record Averaged(double Value, int Count) : Reading;
}
```

- Each case needs its `JsonDerivedType` row, as an unlisted one fails when written
- Stored keys, ids, and random seeds never derive from the name of a type, as a rename then changes saved files and pictures
- `[GenerateShape(InferClosedTypePolymorphism = true)]` derives the cases of a closed record for PolyType readers, MessagePack included
- Smart enums and value objects write their key through generated converters, and reading runs their validation
- Unions carry no discriminator, so a reader tells their cases apart by token kind or by property names no other case has
- `System.Text.Json` reads and writes unions from `net11.0`
- `JsonSerializerContext` lists types at build, and an options instance starts empty and caches what it reads, so hold one

[Polymorphism](https://learn.microsoft.com/en-us/dotnet/standard/serialization/system-text-json/polymorphism) · [PolyType](https://eiriktsarpalis.github.io/PolyType/)

## [09]-[NUMBERS]

- Projects check integer overflow, so arithmetic meant to wrap (hashes, sequence numbers) sits inside `unchecked(…)`
- `CreateChecked` throws past the range, `CreateSaturating` stops at its bound, and `CreateTruncating` keeps the low bits
- `FusedMultiplyAdd` rounds once where `a * b + c` rounds twice. Use one form for a vector pass and its scalar tail, or their results differ
- Sums of integers widen before they multiply, and `Int128` holds sums of squares of any `int` sequence
- Passes over bands join count, sum, and sum of squares, and divide once at the end, as a mean of band means weighs each band alike
- `TensorPrimitives` covers named operations over spans. Write a kernel with `Vector128<T>` or wider where none fits
- `Vector<T>` takes the machine's width, so a layout or test that assumes a count uses a fixed-width type
- `Avx2.IsSupported` and `AdvSimd.IsSupported` guard their own calls, and the portable vector types need no guard

[Generic math](https://learn.microsoft.com/en-us/dotnet/standard/generics/math) · [`TensorPrimitives`](https://learn.microsoft.com/en-us/dotnet/api/system.numerics.tensors.tensorprimitives)

## [10]-[RUNTIME]

- Methods start unoptimized and recompile once called often, so measurements warm up first
- Generic code over a struct compiles per type and can inline its calls. Over classes it shares one body and looks types up
- `AggressiveOptimization` turns off recompilation and profiles. `AggressiveInlining` asks the inliner alone
- Interface calls through a `where T : struct, IRule` parameter box nothing, and the same call through `IRule` does
- Reference fields cost a write barrier on assignment, inside structs too
- Pinned objects stop the collector from compacting around them. Take a buffer native code keeps from `GC.AllocateArray(pinned: true)`
- `SearchValues<T>` earns its construction over repeated searches, so hold it in a static field

[Tiered compilation](https://learn.microsoft.com/en-us/dotnet/core/runtime-config/compilation) · [Garbage collection](https://github.com/dotnet/runtime/blob/main/docs/design/coreclr/botr/garbage-collection.md)

## [11]-[NATIVE_CALLS]

C headers bind through ClangSharp at build, as [DotNet](../DotNet.md) lists, and one public type owns each object native code hands out. `[LibraryImport]` declares a call no header here owns:

```csharp
public sealed unsafe class DistanceField : SafeHandleZeroOrMinusOneIsInvalid {
    private DistanceField(nint opened) : base(ownsHandle: true) => SetHandle(opened);
    public static IO<DistanceField> Open(ReadOnlyMemory<Vector3> points)
        => IO.lift(() => {
            distance_field* opened = null;
            using MemoryHandle pinned = points.Pin();
            return NativeMethods.distance_field_open((Vector3*)pinned.Pointer, (nuint)points.Length, &opened)
                .ToFin(points.Length, (nint)opened).Map(static made => new DistanceField(made));
        });
    public IO<ReadOnlyMemory<float>> Distances(ReadOnlyMemory<Vector3> at)
        => IO.lift(() => {
            float[] distances = new float[at.Length];
            bool held = false;
            using MemoryHandle pinned = at.Pin();
            DangerousAddRef(ref held);
            try {
                fixed (float* first = distances)
                    return NativeMethods.distance_field_read((distance_field*)handle, (Vector3*)pinned.Pointer, (nuint)at.Length, first)
                        .ToFin(at.Length, (ReadOnlyMemory<float>)distances);
            } finally {
                DangerousRelease();
            }
        });
    protected override bool ReleaseHandle() => NativeMethods.distance_field_close((distance_field*)handle) is distance_status.done;
}
```

`ToFin` maps each status to the assembly's reason in one `switch` and yields the value on success alone.

- `fixed` holds an address for the call alone. Memory native code keeps is native or pinned until it reports completion
- `long` in C is 32 bits on Windows and 64 on macOS and Linux, and a C `bool` is one byte. Take widths from the header
- Generated bindings take raw pointers, so nothing counts a `SafeHandle` for them. `DangerousAddRef` and `DangerousRelease` around the call do
- `SafeHandle` parameters of a `[LibraryImport]` are counted without it, and a close on another thread waits for counted calls
- Objects whose native memory points into another's hold a counted reference to its handle until their own release
- Pointers are no type arguments, so one crosses `Fin`, `Func`, and tuples as `nint`
- `[UnmanagedCallersOnly]` methods end the process when an exception leaves them
- Callbacks, their context, and the thread they need stay alive until the library confirms removal
- `SuppressGCTransition` suits calls under a microsecond that never block or call back
- Use the interop reference of `dotnet:coding` for bindings, statuses, handles, and callbacks

[Interop practices](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/best-practices) · [Generated P/Invoke](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/pinvoke-source-generation)
