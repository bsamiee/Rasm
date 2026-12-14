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
    private const string ProgramKernel = "color_program";
    private const string RunFunction = "color_run";
    private const string StepFunction = "next_step";
    private const int PipelineCapacity = 256;
    private const int LibraryCapacity = 32;

    private static readonly Lock s_stitchGraphGate = new();

    private readonly IScopedCache<Assembly, IMTLLibrary> _libraries =
        new ConcurrentLruBuilder<Assembly, IMTLLibrary>().WithCapacity(LibraryCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly IScopedCache<Seq<string>, IMTLComputePipelineState> _runs =
        new ConcurrentLruBuilder<Seq<string>, IMTLComputePipelineState>().WithCapacity(PipelineCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly IScopedCache<(Assembly Library, string Entry), IMTLComputePipelineState> _kernels =
        new ConcurrentLruBuilder<(Assembly Library, string Entry), IMTLComputePipelineState>().WithCapacity(PipelineCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();

    // --- [PIPELINES]

    internal IO<Lifetime<IMTLComputePipelineState>> Run(Seq<string> functions)
        => use(IO.lift(() => Cached(_runs, functions, named => Library(typeof(PipelineCache).Assembly).Bind(library => StitchedFrom(library, named)))));

    internal IO<Lifetime<IMTLComputePipelineState>> Kernel(Assembly library, string entry)
        => use(IO.lift(() => Cached(_kernels, (library, entry), KernelPipeline)));

    private Fin<IMTLComputePipelineState> KernelPipeline((Assembly Library, string Entry) key)
        => Function(key.Library, key.Entry).Bind(function => {
            using IMTLFunction owned = function;
            return Refused(device.CreateComputePipelineState(owned, out NSError error), error, key.Entry);
        });

    internal static Fin<Lifetime<T>> Cached<TKey, T>(IScopedCache<TKey, T> cache, TKey key, Func<TKey, Fin<T>> create) where TKey : notnull where T : IDisposable
        => cache.ScopedTryGet(key, out Lifetime<T>? held)
            ? held
            : Try.lift(() => cache.ScopedGetOrAdd(key, static (missing, factory) => new Scoped<T>(factory(missing).ThrowIfFail()), create)).Run();

    private Fin<IMTLComputePipelineState> StitchedFrom(Lifetime<IMTLLibrary> library, Seq<string> functions) {
        using Lifetime<IMTLLibrary> ownedLibrary = library;
        return (from linked in functions.Distinct().Add(StepFunction).MapM(name => use(IO.lift(() => Function(ownedLibrary.Value, name))))
                from stitched in use(IO.lift(() => Stitched(functions, linked)))
                from compiled in IO.lift(() => CompileStitched(ownedLibrary.Value, stitched, functions))
                select compiled).Bracket().RunSafe();
    }

    private Fin<IMTLComputePipelineState> CompileStitched(IMTLLibrary library, IMTLLibrary stitched, Seq<string> functions)
        => Function(stitched, RunFunction).Bind(run => {
            using IMTLFunction ownedRun = run;
            return Function(library, ProgramKernel).Bind(program => {
                using IMTLFunction ownedProgram = program;
                using MTLLinkedFunctions linkedFunctions = Linked(ownedRun);
                using MTLComputePipelineDescriptor descriptor = new() { ComputeFunction = ownedProgram, LinkedFunctions = linkedFunctions };
                return Refused(
                    device.CreateComputePipelineState(descriptor, MTLPipelineOption.None, out MTLComputePipelineReflection _, out NSError pipelineError),
                    pipelineError, functions);
            });
        });

    private static MTLLinkedFunctions Linked(IMTLFunction run) {
        MTLLinkedFunctions linked = MTLLinkedFunctions.Create();
        linked.PrivateFunctions = [run];
        return linked;
    }

    private Fin<IMTLLibrary> Stitched(Seq<string> functions, Seq<IMTLFunction> linked) {
        lock (s_stitchGraphGate)
            return (from color in use(static () => new MTLFunctionStitchingInputNode(0))
                    from position in use(static () => new MTLFunctionStitchingInputNode(1))
                    from extent in use(static () => new MTLFunctionStitchingInputNode(2))
                    from first in use(static () => new MTLFunctionStitchingInputNode(3))
                    from opened in use(() => new MTLFunctionStitchingFunctionNode(functions[0], [color, position, extent, first], []))
                    from nodes in functions.Tail.FoldM(Seq(opened), (held, name) =>
                        from step in use(() => new MTLFunctionStitchingFunctionNode(StepFunction, [held.Count is 1 ? first : held[^2]], []))
                        from applied in use(() => new MTLFunctionStitchingFunctionNode(name, [held[^1], position, extent, step], []))
                        select held.Add(step).Add(applied))
                    from graph in use(() => new MTLFunctionStitchingGraph(RunFunction, [.. nodes], nodes[^1], []))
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

    private static Fin<IMTLFunction> Function(IMTLLibrary library, string name)
        => Optional(library.CreateFunction(name)).ToFin(Fault.Of(MetalReason.Missing, name));

    internal static Fin<T> Refused<T>(T? made, NSError? error, object subject) where T : class
        => Optional(made).ToFin(Fault.Of(MetalReason.Refused, subject, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));

    // --- [RELEASE]

    public void Dispose() {
        _runs.Clear();
        _kernels.Clear();
        _libraries.Clear();
    }
}
