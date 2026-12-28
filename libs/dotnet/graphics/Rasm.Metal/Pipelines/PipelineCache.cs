using System.Collections.Concurrent;
using System.ComponentModel;
using System.IO.Hashing;
using System.Reflection;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using CoreFoundation;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Frames;
using Rasm.Metal.Pictures;
using Rasm.Storage.Digests;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct ProgramBinding(MTLBindingType Type, nuint Slot, int Element, bool Written, bool Used, bool Layered);

internal sealed record ComputeProgram(IMTLComputePipelineState State, string Name, bool ReadsOrigin, Seq<ProgramBinding> Bindings) : IDisposable {
    internal bool Writes(MTLBindingType type, nuint slot) => Bindings.Exists(binding => binding.Type == type && binding.Slot == slot && binding.Written);

    internal bool Layered(nuint slot) => Bindings.Exists(binding => binding.Type is MTLBindingType.Texture && binding.Slot == slot && binding.Layered);

    internal bool Bound(Seq<nuint> textures, Seq<nuint> buffers)
        => Bindings.ForAll(binding => !binding.Used || (binding.Type is MTLBindingType.Texture ? textures : buffers).Exists(slot => slot == binding.Slot));

    internal Fin<Seq<(nuint Slot, A Held)>> Placed<A>(MTLBindingType type, Seq<A> held, Option<bool> written = default) {
        Seq<ProgramBinding> declared = Bindings.Filter(binding => binding.Type == type && written.ForAll(writes => writes == binding.Written)).Strict();
        return Seq(declared, declared.Filter(static binding => binding.Used).Strict()).Find(slots => Taken(slots).Exists(count => count == held.Count))
            .ToFin(Fault.Of(MetalReason.Mismatch, (Name, type, Stated: held.Count, Declared: declared.Count)))
            .Map(slots => slots.Zip(held, static (binding, item) => (binding.Slot, item)).Strict());

        static Seq<int> Taken(Seq<ProgramBinding> slots) {
            int open = slots.Rev().TakeWhile(static binding => binding.Element > 0).Count;
            return toSeq(Range(slots.Count - open, open + 1));
        }
    }

    internal static ComputeProgram? Of(IMTLComputePipelineState? state, string name) {
        switch (state) {
            case { Reflection: { } reflection }:
                Seq<ProgramBinding> bindings = toSeq(reflection.Bindings).Filter(static binding => binding.Type is MTLBindingType.Texture or MTLBindingType.Buffer).Bind(Slots).Strict();
                return new(state, name, bindings.Exists(static binding => Origin(binding) && binding.Used),
                    toSeq(bindings.Filter(static binding => !Origin(binding)).OrderBy(static binding => binding.Slot)).Strict());
            default:
                state?.Dispose();
                return null;
        }

        static bool Origin(ProgramBinding binding) => binding.Type is MTLBindingType.Buffer && binding.Slot == ShadingTypes.shading_grid_origin_slot;

        static Seq<ProgramBinding> Slots(IMTLBinding binding) {
            Option<IMTLTextureBinding> texture = binding.Type is MTLBindingType.Texture ? Optional(Runtime.GetINativeObject<IMTLTextureBinding>(binding.Handle, owns: false)) : None;
            bool layered = texture.Exists(static held => held.TextureType is MTLTextureType.k2DArray);
            return toSeq(Range(0, int.Max(1, texture.Map(static held => (int)held.ArrayLength).IfNone(1))))
                .Map(element => new ProgramBinding(binding.Type, binding.Index + (nuint)element, element, binding.Access is not MTLBindingAccess.ReadOnly, binding.Used, layered));
        }
    }

    public void Dispose() => State.Dispose();
}

[Description("A function as one pipeline runs it, with the steps stitched into it")]
internal readonly record struct ProgramKey(Assembly Library, string Entry, Seq<(int Index, uint Value)> Constants, Seq<(Assembly Library, string Function)> Steps = default) {
    internal static ProgramKey Of(KernelRecord record) => new(record.Library, record.Function, record.Constants, record.Steps);
}

[Description("A pipeline that draws into a pass, over what the pass holds where its color has a factor to blend by")]
internal readonly record struct RenderKey(PassAttachments Pass, string Vertex, ProgramKey Fragment, Option<MTLBlendFactor> Blend = default);

internal sealed class PipelineCache(IMTLDevice device) : IDisposable {
    private const string RunFunction = "imaging_color_steps";
    private const string StepFunction = "imaging_next_step";
    private const int PipelineCapacity = 256;

    private readonly ConcurrentDictionary<(Assembly Library, string Entry), bool> _stitchable = new();
    private readonly HeldResource<PipelineArchive> _archive = new(() => PipelineArchive.Open(device));
    private readonly IScopedCache<Assembly, IMTLLibrary> _libraries = Scoped<Assembly, IMTLLibrary>(32);
    private readonly IScopedCache<ProgramKey, ComputeProgram> _kernels = Scoped<ProgramKey, ComputeProgram>(PipelineCapacity);
    private readonly IScopedCache<RenderKey, IMTLRenderPipelineState> _draws = Scoped<RenderKey, IMTLRenderPipelineState>(PipelineCapacity);
    private readonly IScopedCache<(MTLCompareFunction Compare, bool Writes), IMTLDepthStencilState> _depths =
        Scoped<(MTLCompareFunction, bool), IMTLDepthStencilState>(2 * Enum.GetValues<MTLCompareFunction>().Length);

    // --- [PIPELINES]

    internal Fin<Lifetime<ComputeProgram>> Kernel(ProgramKey program, bool compiles)
        => Cached(_kernels, program, key => Compiled(key, (_, archive, function, linked) => {
            using MTL4PipelineOptions reflected = new() { ShaderReflection = MTL4ShaderReflection.BindingInfo };
            using MTL4ComputePipelineDescriptor descriptor = new() { Label = key.Entry, Options = reflected, ComputeFunctionDescriptor = function };
            linked.Iter(steps => descriptor.StaticLinkingDescriptor = steps);
            return archive.Built(
                found => ComputeProgram.Of(found.CreateComputePipelineState(descriptor, out NSError? _), key.Entry),
                compiler => (ComputeProgram.Of(compiler.CreateComputePipelineState(descriptor, compilerTaskOptions: null, out NSError? error), key.Entry), error), key);
        }), compiles);

    internal Fin<Lifetime<IMTLRenderPipelineState>> Drawing(RenderKey drawn, bool compiles = true)
        => Cached(_draws, drawn, key => key.Pass.Metal4 ? DrawnByMetal4(key) : DrawnByMetal3(key), compiles);

    private Fin<IMTLRenderPipelineState> DrawnByMetal4(RenderKey key)
        => Compiled(key.Fragment, (library, archive, fragment, linked) => Specialized(library, key.Vertex, []).Bind(vertex => {
            using MTL4RenderPipelineDescriptor descriptor = new() {
                Label = key.Fragment.Entry, VertexFunctionDescriptor = vertex, FragmentFunctionDescriptor = fragment, RasterSampleCount = key.Pass.Samples,
            };
            linked.Iter(steps => descriptor.FragmentStaticLinkingDescriptor = steps);
            key.Pass.Colors.AsIterable().Iter((format, slot) => {
                MTL4RenderPipelineColorAttachmentDescriptor color = descriptor.ColorAttachments.GetObject((nuint)slot);
                (color.PixelFormat, color.WriteMask) = (format, slot is 0 ? MTLColorWriteMask.All : MTLColorWriteMask.None);
                color.BlendingState = slot is 0 && key.Blend.IsSome ? MTL4BlendState.Enabled : MTL4BlendState.Disabled;
                (color.SourceRgbBlendFactor, color.DestinationRgbBlendFactor) = (key.Blend.IfNone(MTLBlendFactor.One), MTLBlendFactor.OneMinusSourceAlpha);
                color.DestinationAlphaBlendFactor = MTLBlendFactor.OneMinusSourceAlpha;
            });
            return archive.Built(
                found => found.CreateRenderPipelineState(descriptor, out _),
                compiler => (compiler.CreateRenderPipelineState(descriptor, compilerTaskOptions: null, out NSError? error), error), key);
        }));

    private Fin<IMTLRenderPipelineState> DrawnByMetal3(RenderKey key) {
        using MTLRenderPipelineDescriptor descriptor = new() {
            Label = key.Fragment.Entry, DepthAttachmentPixelFormat = key.Pass.Depth, StencilAttachmentPixelFormat = key.Pass.Stencil, RasterSampleCount = key.Pass.Samples,
        };
        key.Pass.Colors.AsIterable().Iter((format, slot) => {
            MTLRenderPipelineColorAttachmentDescriptor color = descriptor.ColorAttachments[slot];
            (color.PixelFormat, color.WriteMask) = (format, slot is 0 ? MTLColorWriteMask.All : MTLColorWriteMask.None);
            color.BlendingEnabled = slot is 0 && key.Blend.IsSome;
            (color.SourceRgbBlendFactor, color.DestinationRgbBlendFactor) = (key.Blend.IfNone(MTLBlendFactor.One), MTLBlendFactor.OneMinusSourceAlpha);
            color.DestinationAlphaBlendFactor = MTLBlendFactor.OneMinusSourceAlpha;
        });
        return WithFunction(key.Fragment with { Entry = key.Vertex, Constants = [] }, vertex => WithFunction(key.Fragment, fragment => {
            (descriptor.VertexFunction, descriptor.FragmentFunction) = (vertex, fragment);
            return Refused(device.CreateRenderPipelineState(descriptor, out NSError error), error, key);
        }));
    }

    internal Fin<Lifetime<IMTLDepthStencilState>> DepthTest(MTLCompareFunction compare, bool writes)
        => Cached(_depths, (Compare: compare, Writes: writes), key => {
            using MTLDepthStencilDescriptor descriptor = new() { DepthCompareFunction = key.Compare, DepthWriteEnabled = key.Writes };
            return Optional(device.CreateDepthStencilState(descriptor)).ToFin(Fault.Of(MetalReason.Refused, key));
        });

    [Description("What was made before, or is made now where its caller can wait for that")]
    private static Fin<Lifetime<T>> Cached<TKey, T>(IScopedCache<TKey, T> cache, TKey key, Func<TKey, Fin<T>> create, bool compiles = true) where TKey : notnull where T : IDisposable
        => cache.ScopedTryGet(key, out Lifetime<T>? held) ? held
            : compiles ? Try.lift(() => cache.ScopedGetOrAdd(key, static (missing, factory) => new Scoped<T>(factory(missing).ThrowIfFail()), create)).Run()
            : Fault.Of(MetalReason.Unsupported, key);

    internal static IScopedCache<TKey, T> Scoped<TKey, T>(int capacity) where TKey : notnull where T : IDisposable
        => new ConcurrentLruBuilder<TKey, T>().WithCapacity(capacity).AsScopedCache().WithAtomicGetOrAdd().Build();

    // --- [FUNCTIONS]

    private Fin<T> Compiled<T>(ProgramKey program, Func<IMTLLibrary, PipelineArchive, MTL4FunctionDescriptor, Option<MTL4StaticLinkingDescriptor>, Fin<T>> compile)
        => WithLibrary(program.Library, library =>
            from archive in _archive.Value
            from function in Specialized(library, program.Entry, program.Constants)
            from linked in program.Steps.IsEmpty ? Seq<MTL4FunctionDescriptor>() : program.Steps.Distinct().Add((KernelRecord.Shaders, StepFunction))
                .Traverse(step => WithLibrary(step.Library, held => Specialized(held, step.Function, program.Constants))).As()
            from compiled in compile(library, archive, function, linked.IsEmpty ? None : Some(new MTL4StaticLinkingDescriptor {
                PrivateFunctionDescriptors = [new MTL4StitchedFunctionDescriptor { FunctionGraph = Stitched(program.Steps.Map(static step => step.Function)), FunctionDescriptors = [.. linked] }],
            }))
            select compiled);

    private static Fin<MTL4FunctionDescriptor> Specialized(IMTLLibrary library, string name, Seq<(int Index, uint Value)> constants)
        => Optional(library.CreateFunction(name)).ToFin(Fault.Of(MetalReason.Missing, name)).Map<MTL4FunctionDescriptor>(function => {
            using (function) {
                MTL4LibraryFunctionDescriptor described = new() { Library = library, Name = name };
                return function.FunctionConstants.Count is 0
                    ? described
                    : new MTL4SpecializedFunctionDescriptor { FunctionDescriptor = described, ConstantValues = Values(toSeq(function.FunctionConstants.Values), constants) };
            }
        });

    internal Fin<bool> Stitchable(PixelKernel kernel)
        => _stitchable.TryGetValue((kernel.Library, kernel.Entry), out bool known)
            ? known
            : WithLibrary(kernel.Library, library => Optional(library.CreateFunction(kernel.Entry)).ToFin(Fault.Of(MetalReason.Missing, kernel.Entry)).Map(function => {
                using (function)
                    return _stitchable.GetOrAdd((kernel.Library, kernel.Entry), function.FunctionType is MTLFunctionType.Visible);
            }));

    private static MTLFunctionConstantValues Values(Seq<MTLFunctionConstant> declared, Seq<(int Index, uint Value)> constants) {
        MTLFunctionConstantValues values = new();
        declared.Filter(constant => constant.IsRequired || constants.Exists(stated => stated.Index == (int)constant.Index)).Iter(constant => {
            uint value = constants.Find(stated => stated.Index == (int)constant.Index).Map(static stated => stated.Value).IfNone(0u);
            values.SetConstantValue((nint)(&value), constant.Type, constant.Index);
        });
        return values;
    }

    private static MTLFunctionStitchingGraph Stitched(Seq<string> steps) {
        MTLFunctionStitchingInputNode[] inputs = [.. Enumerable.Range(0, 4).Select(static index => new MTLFunctionStitchingInputNode((nuint)index))];
        Seq<MTLFunctionStitchingFunctionNode> nodes = steps.Tail.Fold(steps.Take(1).Map(name => new MTLFunctionStitchingFunctionNode(name, [.. inputs], [])).Strict(), (held, name) => {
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
            from alike in Alike(assembly, toHashSet(library.FunctionNames))
            select library).Bind(loaded => {
                using Lifetime<IMTLLibrary> held = loaded;
                return read(held.Value);
            });

    private static Fin<Unit> Alike(Assembly source, HashSet<string> functions) {
        Seq<(string Records, string? Digest)> stated = Layouts(source).Filter(static row => row.Key.StartsWith("layout ", StringComparison.Ordinal))
            .Map(static row => (row.Key["layout ".Length..], row.Value)).Strict();
        return Fault.Unless(!stated.IsEmpty, MetalReason.Missing, (source, "layout digest")).Bind(_ => stated.TraverseM(row => Fault.Unless(
            functions.Contains($"layout_{row.Digest}") && Layouts(Assembly.Load(row.Records)).Exists(held => held.Key is "layout" && string.Equals(held.Value, row.Digest, StringComparison.Ordinal)), MetalReason.Mismatch, row)).As()
            .Map(static _ => unit));

        static Seq<(string Key, string? Value)> Layouts(Assembly assembly) => toSeq(assembly.GetCustomAttributes<AssemblyMetadataAttribute>()).Map(static held => (held.Key, held.Value));
    }

    private unsafe Fin<IMTLLibrary> Loaded(UnmanagedMemoryStream stream, string name) {
        using UnmanagedMemoryStream owned = stream;
        using DispatchData data = DispatchData.FromReadOnlySpan(new ReadOnlySpan<byte>(owned.PositionPointer, checked((int)owned.Length)));
        return Refused(device.CreateLibrary(data, out NSError error), error, name);
    }

    private Fin<T> WithFunction<T>(ProgramKey program, Func<IMTLFunction, Fin<T>> compile)
        => WithLibrary(program.Library, library => Optional(library.CreateFunction(program.Entry)).ToFin(Fault.Of(MetalReason.Missing, program.Entry)).Bind(declared => {
            using (declared)
            using (MTLFunctionConstantValues values = Values(toSeq(declared.FunctionConstants.Values), program.Constants))
                return Refused(library.CreateFunction(program.Entry, values, out NSError error), error, program.Entry).Bind(function => {
                    using (function)
                        return compile(function);
                });
        }));

    internal static Fin<T> Refused<T>(T? made, NSError? error, object subject) where T : class
        => Optional(made).ToFin(Fault.Of(MetalReason.Refused, subject, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));

    // --- [CLEANUP]

    public void Dispose() {
        _depths.Clear();
        _draws.Clear();
        _kernels.Clear();
        _libraries.Clear();
        _archive.Dispose();
    }
}

internal sealed class PipelineArchive(IMTL4Compiler compiler, IMTL4PipelineDataSetSerializer binaries, DirectoryInfo folder, Seq<IMTL4Archive> stored) : IDisposable {
    private static readonly TimeSpan s_quiet = TimeSpan.FromSeconds(4);
    private static readonly DispatchQueue s_saving = DispatchQueue.GetGlobalQueue(DispatchQualityOfService.Utility);
    private static readonly Lock s_compiling = new();

    private int _compiled;
    private int _saved;

    // --- [OPENING]

    internal static Fin<PipelineArchive> Open(IMTLDevice device)
        => Fault.Unless(device.SupportsFamily(MTLGpuFamily.Metal4), MetalReason.Missing, device.Name).Bind(_ => Try.lift(() => Opened(device, Folder())).Run());

    private static Fin<PipelineArchive> Opened(IMTLDevice device, DirectoryInfo folder) {
        using MTL4PipelineDataSetSerializerDescriptor captured = new() { Configuration = MTL4PipelineDataSetSerializerConfiguration.Binaries };
        IMTL4PipelineDataSetSerializer binaries = device.CreatePipelineDataSetSerializer(captured);
        using MTL4CompilerDescriptor descriptor = new() { PipelineDataSetSerializer = binaries };
        return PipelineCache.Refused(device.CreateCompiler(descriptor, out NSError? error), error, device.Name)
            .Map(compiler => new PipelineArchive(compiler, binaries, folder, (folder.Exists ? toSeq(folder.GetFiles()) : []).Choose(file => {
                using NSUrl location = NSUrl.FromFilename(file.FullName);
                return Optional(device.CreateArchive(location, out _));
            }).Strict()));
    }

    internal static DirectoryInfo Folder() {
        Type owner = typeof(PipelineArchive);
        UInt128 version = new XxHash128().Id(owner.Module.ModuleVersionId).Text(NSProcessInfo.ProcessInfo.OperatingSystemVersionString).GetCurrentHashAsUInt128();
        return new(Path.Join(Environment.GetFolderPath(Environment.SpecialFolder.InternetCache),
            NSBundle.MainBundle.BundleIdentifier ?? Path.GetFileName(Environment.ProcessPath), owner.Assembly.GetName().Name, $"{version:x32}"));
    }

    // --- [COMPILING]

    internal Fin<T> Built<T>(Func<IMTL4Archive, T?> found, Func<IMTL4Compiler, (T? Made, NSError? Error)> made, object subject) where T : class {
        lock (s_compiling)
            return stored.Choose(archive => Optional(found(archive))).Head.Match(Some: Fin.Succ, None: () => {
                (T? compiled, NSError? error) = made(compiler);
                return PipelineCache.Refused(compiled, error, subject).Map(Recorded);
            });
    }

    private T Recorded<T>(T made) {
        int count = ++_compiled;
        s_saving.DispatchAfter(new DispatchTime(DispatchTime.Now, s_quiet), () => _ = Saved(count));
        return made;
    }

    private Fin<Unit> Saved(int count) {
        lock (s_compiling)
            return count == _saved || count != _compiled ? unit : Try.lift(() => {
                _saved = count;
                folder.Create();
                Optional(folder.Parent).ToSeq().Bind(static parent => toSeq(parent.GetDirectories())).Filter(other => !string.Equals(other.Name, folder.Name, StringComparison.Ordinal)).Iter(static old => old.Delete(recursive: true));
                using NSUrl location = NSUrl.FromFilename(Path.Join(folder.FullName, $"{Guid.CreateVersion7()}.metallib"));
                return binaries.SerializeAsArchiveAndFlush(location, out _);
            }).Run().Map(static _ => unit);
    }

    public void Dispose() {
        _ = Saved(_compiled);
        stored.Iter(static archive => archive.Dispose());
        compiler.Dispose();
        binaries.Dispose();
    }
}
