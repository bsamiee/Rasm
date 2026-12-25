using System.Reflection;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using CoreFoundation;
using Foundation;
using Metal;
using Rasm.Traversals;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ComputeProgram(IMTLComputePipelineState State, LanguageExt.HashSet<(MTLBindingType Type, nuint Slot)> Writes) : IDisposable {
    public void Dispose() => State.Dispose();
}

internal sealed class PipelineCache(IMTLDevice device) : IDisposable {
    private const string RunFunction = "color_run";
    private const string StepFunction = "next_step";
    private const int PipelineCapacity = 256;

    private static readonly Lock s_stitchGraphGate = new();

    private readonly IScopedCache<Assembly, IMTLLibrary> _libraries = Scoped<Assembly, IMTLLibrary>(32);
    private readonly IScopedCache<Seq<string>, ComputeProgram> _runs = Scoped<Seq<string>, ComputeProgram>(PipelineCapacity);
    private readonly IScopedCache<(Seq<string> Functions, MTLPixelFormat Target), IMTLRenderPipelineState> _draws =
        Scoped<(Seq<string>, MTLPixelFormat), IMTLRenderPipelineState>(PipelineCapacity);
    private readonly IScopedCache<(Assembly Library, string Entry), ComputeProgram> _kernels =
        Scoped<(Assembly, string), ComputeProgram>(PipelineCapacity);

    // --- [PIPELINES]

    internal IO<Lifetime<ComputeProgram>> Run(Seq<string> functions)
        => IO.lift(() => Cached(_runs, functions, names => StitchedFrom(names, "color_program", (program, linked) => Dispatched(program, linked, names))));

    internal IO<Lifetime<IMTLRenderPipelineState>> Run(Seq<string> functions, MTLPixelFormat target)
        => IO.lift(() => Cached(_draws, (Functions: functions, Target: target), key => StitchedFrom(key.Functions, "color_program_fragment",
            (IMTLFunction program, MTLLinkedFunctions linked) => Drawn(program, linked, key))));

    internal IO<Lifetime<IMTLRenderPipelineState>> Drawing(string entry, MTLPixelFormat target)
        => IO.lift(() => Cached(_draws, (Functions: Seq(entry), Target: target), key => WithFunction(typeof(PipelineCache).Assembly, entry, program => Drawn(program, linked: null, key))));

    private Fin<ComputeProgram> Dispatched(IMTLFunction program, MTLLinkedFunctions? linked, object subject) {
        using MTLComputePipelineDescriptor descriptor = new() { ComputeFunction = program, LinkedFunctions = linked };
        IMTLComputePipelineState? made = device.CreateComputePipelineState(descriptor, MTLPipelineOption.ArgumentInfo, out MTLComputePipelineReflection reflection, out NSError error);
        return Refused(made, error, subject).Map(state => {
            using MTLComputePipelineReflection described = reflection;
            return new ComputeProgram(state, toHashSet(described.Bindings.Where(static binding => binding.Access is not MTLBindingAccess.ReadOnly)
                .Select(static binding => (binding.Type, binding.Index))));
        });
    }

    private Fin<IMTLRenderPipelineState> Drawn(IMTLFunction program, MTLLinkedFunctions? linked, (Seq<string> Functions, MTLPixelFormat Target) key)
        => WithFunction(typeof(PipelineCache).Assembly, "present_vertex", triangle => {
            using MTLRenderPipelineDescriptor descriptor = new() { VertexFunction = triangle, FragmentFunction = program, FragmentLinkedFunctions = linked };
            descriptor.ColorAttachments[0].PixelFormat = key.Target;
            return Refused(device.CreateRenderPipelineState(descriptor, out NSError error), error, key);
        });

    internal Fin<Lifetime<ComputeProgram>> Kernel(Assembly library, string entry)
        => Cached(_kernels, (Library: library, Entry: entry), key => WithFunction(key.Library, key.Entry,
            function => Dispatched(function, linked: null, key.Entry)));

    internal static Fin<Lifetime<T>> Cached<TKey, T>(IScopedCache<TKey, T> cache, TKey key, Func<TKey, Fin<T>> create) where TKey : notnull where T : IDisposable
        => cache.ScopedTryGet(key, out Lifetime<T>? held)
            ? held
            : Try.lift(() => cache.ScopedGetOrAdd(key, static (missing, factory) => new Scoped<T>(factory(missing).ThrowIfFail()), create)).Run();

    internal static IScopedCache<TKey, T> Scoped<TKey, T>(int capacity) where TKey : notnull where T : IDisposable
        => new ConcurrentLruBuilder<TKey, T>().WithCapacity(capacity).AsScopedCache().WithAtomicGetOrAdd().Build();

    private Fin<T> StitchedFrom<T>(Seq<string> functions, string entry, Func<IMTLFunction, MTLLinkedFunctions, Fin<T>> compile)
        => (from library in use(IO.lift(() => Library(typeof(PipelineCache).Assembly)))
            let source = library.Value
            from linked in functions.Distinct().Add(StepFunction).MapM(name => use(IO.lift(() => Function(source, name))))
            from stitched in use(IO.lift(() => Stitched(functions, linked)))
            from run in use(IO.lift(() => Function(stitched, RunFunction)))
            from program in use(IO.lift(() => Function(source, entry)))
            from libraryFunctions in use(() => Linked(run))
            from compiled in IO.lift(() => compile(program, libraryFunctions))
            select compiled).Bracket().RunSafe();

    private static MTLLinkedFunctions Linked(IMTLFunction run) {
        MTLLinkedFunctions linked = MTLLinkedFunctions.Create();
        linked.PrivateFunctions = [run];
        return linked;
    }

    private Fin<IMTLLibrary> Stitched(Seq<string> functions, Seq<IMTLFunction> linked) {
        lock (s_stitchGraphGate)
            return (from inputs in Range(0, 4).MapM(static index => use(() => new MTLFunctionStitchingInputNode((nuint)index)))
                    from opened in use(() => new MTLFunctionStitchingFunctionNode(functions[0], [.. inputs], []))
                    from nodes in functions.Tail.FoldM(Seq(opened), (held, name) =>
                        from step in use(() => new MTLFunctionStitchingFunctionNode(StepFunction, [held.Count is 1 ? inputs[3] : held[^2]], []))
                        from applied in use(() => new MTLFunctionStitchingFunctionNode(name, [held[^1], inputs[1], inputs[2], step], []))
                        select held.Add(step).Add(applied))
                    from graph in use(() => new MTLFunctionStitchingGraph(RunFunction, [.. nodes.Init], nodes[^1], []))
                    from descriptor in use(() => new MTLStitchedLibraryDescriptor { FunctionGraphs = [graph], Functions = [.. linked] })
                    from stitched in IO.lift(() => Refused(device.CreateLibrary(descriptor, out NSError? error), error, functions))
                    select stitched).Bracket().RunSafe();
    }

    // --- [LIBRARIES]

    private Fin<Lifetime<IMTLLibrary>> Library(Assembly assembly)
        => Cached(_libraries, assembly, source =>
            from name in Optional(source.GetName().Name).ToFin(Fault.Of(MetalReason.Missing, source))
            from stream in Optional(source.GetManifestResourceStream($"{name}.metallib") as UnmanagedMemoryStream).ToFin(Fault.Of(MetalReason.Missing, name))
            from library in Loaded(stream, name)
            select library);

    private unsafe Fin<IMTLLibrary> Loaded(UnmanagedMemoryStream stream, string name) {
        using UnmanagedMemoryStream owned = stream;
        using DispatchData data = DispatchData.FromReadOnlySpan(new ReadOnlySpan<byte>(owned.PositionPointer, checked((int)owned.Length)));
        return Refused(device.CreateLibrary(data, out NSError error), error, name);
    }

    internal Fin<T> WithFunction<T>(Assembly library, string name, Func<IMTLFunction, Fin<T>> compile)
        => Library(library).Bind(loaded => {
            using Lifetime<IMTLLibrary> held = loaded;
            return Function(held.Value, name).Bind(function => {
                using (function)
                    return compile(function);
            });
        });

    private static Fin<IMTLFunction> Function(IMTLLibrary library, string name) => Optional(library.CreateFunction(name)).ToFin(Fault.Of(MetalReason.Missing, name));

    internal static Fin<T> Refused<T>(T? made, NSError? error, object subject) where T : class
        => Optional(made).ToFin(Fault.Of(MetalReason.Refused, subject, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));

    // --- [CLEANUP]

    public void Dispose() {
        _runs.Clear();
        _draws.Clear();
        _kernels.Clear();
        _libraries.Clear();
    }
}
