using System.Reflection;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using CoreFoundation;
using Foundation;
using Metal;
using Rasm.Traversals;

namespace Rasm.Metal.Pipelines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PipelineCache(IMTLDevice device) : IDisposable {
    private const string RunFunction = "color_run";
    private const string StepFunction = "next_step";
    private const int PipelineCapacity = 256;

    private static readonly Lock s_stitchGraphGate = new();

    private readonly IScopedCache<Assembly, IMTLLibrary> _libraries = Scoped<Assembly, IMTLLibrary>(32);
    private readonly IScopedCache<Seq<string>, IMTLComputePipelineState> _runs = Scoped<Seq<string>, IMTLComputePipelineState>(PipelineCapacity);
    private readonly IScopedCache<(Assembly Library, string Entry), IMTLComputePipelineState> _kernels =
        Scoped<(Assembly, string), IMTLComputePipelineState>(PipelineCapacity);

    // --- [PIPELINES]

    internal IO<Lifetime<IMTLComputePipelineState>> Run(Seq<string> functions)
        => use(IO.lift(() => Cached(_runs, functions, StitchedFrom)));

    internal Fin<Lifetime<IMTLComputePipelineState>> Kernel(Assembly library, string entry) => Cached(_kernels, (library, entry), KernelPipeline);

    private Fin<IMTLComputePipelineState> KernelPipeline((Assembly Library, string Entry) key)
        => Function(key.Library, key.Entry).Bind(function => {
            using IMTLFunction owned = function;
            return Refused(device.CreateComputePipelineState(owned, out NSError error), error, key.Entry);
        });

    internal static Fin<Lifetime<T>> Cached<TKey, T>(IScopedCache<TKey, T> cache, TKey key, Func<TKey, Fin<T>> create) where TKey : notnull where T : IDisposable
        => cache.ScopedTryGet(key, out Lifetime<T>? held)
            ? held
            : Try.lift(() => cache.ScopedGetOrAdd(key, static (missing, factory) => new Scoped<T>(factory(missing).ThrowIfFail()), create)).Run();

    internal static IScopedCache<TKey, T> Scoped<TKey, T>(int capacity) where TKey : notnull where T : IDisposable
        => new ConcurrentLruBuilder<TKey, T>().WithCapacity(capacity).AsScopedCache().WithAtomicGetOrAdd().Build();

    private Fin<IMTLComputePipelineState> StitchedFrom(Seq<string> functions)
        => (from library in use(IO.lift(() => Library(typeof(PipelineCache).Assembly)))
            let source = library.Value
            from linked in functions.Distinct().Add(StepFunction).MapM(name => use(IO.lift(() => Function(source, name))))
            from stitched in use(IO.lift(() => Stitched(functions, linked)))
            from run in use(IO.lift(() => Function(stitched, RunFunction)))
            from program in use(IO.lift(() => Function(source, "color_program")))
            from libraryFunctions in use(() => Linked(run))
            from descriptor in use(() => new MTLComputePipelineDescriptor { ComputeFunction = program, LinkedFunctions = libraryFunctions })
            from compiled in IO.lift(() => Refused(device.CreateComputePipelineState(descriptor, MTLPipelineOption.None,
                out MTLComputePipelineReflection _, out NSError error), error, functions))
            select compiled).Bracket().RunSafe();

    private static MTLLinkedFunctions Linked(IMTLFunction run) {
        MTLLinkedFunctions linked = MTLLinkedFunctions.Create();
        linked.PrivateFunctions = [run];
        return linked;
    }

    private Fin<IMTLLibrary> Stitched(Seq<string> functions, Seq<IMTLFunction> linked) {
        lock (s_stitchGraphGate)
            return (from inputs in toSeq(Range(0, 4)).MapM(static index => use(() => new MTLFunctionStitchingInputNode((nuint)index)))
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

    internal Fin<IMTLFunction> Function(Assembly library, string name)
        => Library(library).Bind(loaded => {
            using Lifetime<IMTLLibrary> held = loaded;
            return Function(held.Value, name);
        });

    private static Fin<IMTLFunction> Function(IMTLLibrary library, string name) => Optional(library.CreateFunction(name)).ToFin(Fault.Of(MetalReason.Missing, name));

    internal static Fin<T> Refused<T>(T? made, NSError? error, object subject) where T : class
        => Optional(made).ToFin(Fault.Of(MetalReason.Refused, subject, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));

    // --- [RELEASE]

    public void Dispose() {
        _runs.Clear();
        _kernels.Clear();
        _libraries.Clear();
    }
}
