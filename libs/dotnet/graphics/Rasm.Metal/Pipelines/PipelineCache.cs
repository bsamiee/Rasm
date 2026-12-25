using System.Reflection;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using CoreFoundation;
using Foundation;
using Metal;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ComputeProgram(IMTLComputePipelineState State, LanguageExt.HashSet<(MTLBindingType Type, nuint Slot)> Writes, bool ReadsOrigin) : IDisposable {
    internal static ComputeProgram? Of(IMTLComputePipelineState? state)
        => state is { Reflection: { } reflection }
            ? new(state, toHashSet(reflection.Bindings.Where(static binding => binding.Access is not MTLBindingAccess.ReadOnly).Select(static binding => (binding.Type, binding.Index))),
                reflection.Bindings.Any(static binding => binding is { Type: MTLBindingType.Buffer, Used: true } && binding.Index == ShadingTypes.grid_origin_slot))
            : null;

    public void Dispose() => State.Dispose();
}

internal sealed class PipelineCache(IMTLDevice device) : IDisposable {
    private const string RunFunction = "color_run";
    private const string StepFunction = "next_step";
    private const int PipelineCapacity = 256;

    private readonly HeldResource<PipelineArchive> _archive = new(() => PipelineArchive.Open(device));
    private readonly IScopedCache<Assembly, IMTLLibrary> _libraries = Scoped<Assembly, IMTLLibrary>(32);
    private readonly IScopedCache<(Assembly Library, string Entry, Seq<string> Steps), ComputeProgram> _kernels =
        Scoped<(Assembly, string, Seq<string>), ComputeProgram>(PipelineCapacity);
    private readonly IScopedCache<(Assembly Library, string Entry, Seq<string> Steps, MTLPixelFormat Target), IMTLRenderPipelineState> _draws =
        Scoped<(Assembly, string, Seq<string>, MTLPixelFormat), IMTLRenderPipelineState>(PipelineCapacity);

    // --- [PIPELINES]

    internal IO<Lifetime<ComputeProgram>> Kernel(KernelDispatch dispatch)
        => IO.lift(() => Cached(_kernels, (dispatch.Library, Entry: dispatch.Function, dispatch.Steps), key => Compiled(key.Library, key.Entry, key.Steps, (_, archive, function, linked) => {
            using MTL4PipelineOptions reflected = new() { ShaderReflection = MTL4ShaderReflection.BindingInfo };
            using MTL4ComputePipelineDescriptor descriptor = new() { Label = key.Entry, Options = reflected, ComputeFunctionDescriptor = function };
            linked.Iter(steps => descriptor.StaticLinkingDescriptor = steps);
            return archive.Built(
                found => ComputeProgram.Of(found.CreateComputePipelineState(descriptor, out _)),
                compiler => (ComputeProgram.Of(compiler.CreateComputePipelineState(descriptor, compilerTaskOptions: null, out NSError? error)), error), key);
        })));

    internal IO<Lifetime<IMTLRenderPipelineState>> Drawing(KernelDispatch dispatch, MTLPixelFormat target)
        => IO.lift(() => Cached(_draws, (dispatch.Library, Entry: dispatch.Steps.IsEmpty ? dispatch.Function : $"{dispatch.Function}_fragment", dispatch.Steps, Target: target),
            key => Compiled(key.Library, key.Entry, key.Steps, (library, archive, function, linked) => Described(library, "present_vertex").Bind(triangle => {
                using MTL4RenderPipelineDescriptor descriptor = new() { Label = key.Entry, VertexFunctionDescriptor = triangle, FragmentFunctionDescriptor = function };
                descriptor.ColorAttachments.GetObject(0).PixelFormat = key.Target;
                linked.Iter(steps => descriptor.FragmentStaticLinkingDescriptor = steps);
                return archive.Built(
                    found => found.CreateRenderPipelineState(descriptor, out _),
                    compiler => (compiler.CreateRenderPipelineState(descriptor, compilerTaskOptions: null, out NSError? error), error), key);
            }))));

    internal static Fin<Lifetime<T>> Cached<TKey, T>(IScopedCache<TKey, T> cache, TKey key, Func<TKey, Fin<T>> create) where TKey : notnull where T : IDisposable
        => cache.ScopedTryGet(key, out Lifetime<T>? held)
            ? held
            : Try.lift(() => cache.ScopedGetOrAdd(key, static (missing, factory) => new Scoped<T>(factory(missing).ThrowIfFail()), create)).Run();

    internal static IScopedCache<TKey, T> Scoped<TKey, T>(int capacity) where TKey : notnull where T : IDisposable
        => new ConcurrentLruBuilder<TKey, T>().WithCapacity(capacity).AsScopedCache().WithAtomicGetOrAdd().Build();

    // --- [FUNCTIONS]

    private Fin<T> Compiled<T>(
        Assembly source, string entry, Seq<string> steps, Func<IMTLLibrary, PipelineArchive, MTL4FunctionDescriptor, Option<MTL4StaticLinkingDescriptor>, Fin<T>> compile)
        => WithLibrary(source, library =>
            from archive in _archive.Value
            from function in Described(library, entry)
            from linked in steps.IsEmpty ? Seq<MTL4FunctionDescriptor>() : steps.Distinct().Add(StepFunction).Traverse(name => Described(library, name)).As()
            from compiled in compile(library, archive, function, linked.IsEmpty ? None : Some(new MTL4StaticLinkingDescriptor {
                PrivateFunctionDescriptors = [new MTL4StitchedFunctionDescriptor { FunctionGraph = Stitched(steps), FunctionDescriptors = [.. linked] }],
            }))
            select compiled);

    private static Fin<MTL4FunctionDescriptor> Described(IMTLLibrary library, string name)
        => Fault.Unless(library.FunctionNames.Contains(name, StringComparer.Ordinal), MetalReason.Missing, name)
            .Map<MTL4FunctionDescriptor>(_ => new MTL4LibraryFunctionDescriptor { Library = library, Name = name });

    private static MTLFunctionStitchingGraph Stitched(Seq<string> steps) {
        MTLFunctionStitchingInputNode[] inputs = [.. Enumerable.Range(0, 4).Select(static index => new MTLFunctionStitchingInputNode((nuint)index))];
        Seq<MTLFunctionStitchingFunctionNode> nodes = steps.Tail.Fold(Seq(new MTLFunctionStitchingFunctionNode(steps[0], [.. inputs], [])), (held, name) => {
            MTLFunctionStitchingFunctionNode step = new(StepFunction, [held.Count is 1 ? inputs[3] : held[^2]], []);
            return held.Add(step).Add(new MTLFunctionStitchingFunctionNode(name, [held[^1], inputs[1], inputs[2], step], []));
        });
        return new(RunFunction, [.. nodes.Init], nodes[^1], []);
    }

    // --- [LIBRARIES]

    private Fin<T> WithLibrary<T>(Assembly source, Func<IMTLLibrary, Fin<T>> read)
        => Cached(_libraries, source, assembly =>
            from name in Optional(assembly.GetName().Name).ToFin(Fault.Of(MetalReason.Missing, assembly))
            from stream in Optional(assembly.GetManifestResourceStream($"{name}.metallib") as UnmanagedMemoryStream).ToFin(Fault.Of(MetalReason.Missing, name))
            from library in Loaded(stream, name)
            from alike in Fault.Unless(assembly.GetCustomAttributes<AssemblyMetadataAttribute>().Where(static stated => stated.Key is "layout")
                .All(stated => library.FunctionNames.Contains($"layout_{stated.Value}", StringComparer.Ordinal)), MetalReason.Mismatch, name)
            select library).Bind(loaded => {
                using Lifetime<IMTLLibrary> held = loaded;
                return read(held.Value);
            });

    private unsafe Fin<IMTLLibrary> Loaded(UnmanagedMemoryStream stream, string name) {
        using UnmanagedMemoryStream owned = stream;
        using DispatchData data = DispatchData.FromReadOnlySpan(new ReadOnlySpan<byte>(owned.PositionPointer, checked((int)owned.Length)));
        return Refused(device.CreateLibrary(data, out NSError error), error, name);
    }

    internal Fin<T> WithFunction<T>(Assembly source, string name, Func<IMTLFunction, Fin<T>> compile)
        => WithLibrary(source, library => Optional(library.CreateFunction(name)).ToFin(Fault.Of(MetalReason.Missing, name)).Bind(function => {
            using (function)
                return compile(function);
        }));

    internal static Fin<T> Refused<T>(T? made, NSError? error, object subject) where T : class
        => Optional(made).ToFin(Fault.Of(MetalReason.Refused, subject, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));

    // --- [CLEANUP]

    public void Dispose() {
        _draws.Clear();
        _kernels.Clear();
        _libraries.Clear();
        _archive.Dispose();
    }
}
