using System.Runtime.InteropServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using CoreFoundation;
using Foundation;
using Metal;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct PresentTarget(MTLPixelFormat Color0, MTLPixelFormat Color1, MTLPixelFormat DepthStencil, nuint SampleCount, bool Blend);

[StructLayout(LayoutKind.Sequential)]
internal readonly struct PresentUniforms(float opacity, uint flipY) {
    public readonly float Opacity = opacity;
    public readonly uint FlipY = flipY;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ViewportPresenter : IDisposable {
    private const int PipelineCapacity = 32;

    private readonly IMTLDevice device;
    private readonly IMTLSamplerState sampler;
    private readonly Lazy<Fin<IMTLLibrary>> library;
    private readonly IScopedCache<PresentTarget, IMTLRenderPipelineState> pipelines =
        new ConcurrentLruBuilder<PresentTarget, IMTLRenderPipelineState>().WithCapacity(PipelineCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();

    private ViewportPresenter(IMTLDevice device, IMTLSamplerState sampler) {
        this.device = device;
        this.sampler = sampler;
        library = new Lazy<Fin<IMTLLibrary>>(() => LoadLibrary(device));
    }

    // --- [CREATION]

    public static Fin<ViewportPresenter> Create(IMTLDevice device) {
        using MTLSamplerDescriptor descriptor = new() {
            MinFilter = MTLSamplerMinMagFilter.Linear,
            MagFilter = MTLSamplerMinMagFilter.Linear,
            SAddressMode = MTLSamplerAddressMode.ClampToEdge,
            TAddressMode = MTLSamplerAddressMode.ClampToEdge,
        };
        return Optional(device.CreateSamplerState(descriptor)).ToFin(Fault.Of(MetalReason.Refused, device.Name)).Map(state => new ViewportPresenter(device, state));
    }

    // --- [DRAWING]

    public Fin<Unit> Draw(IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source, float opacity = 1f, bool flipY = false) =>
        PipelineCache.Cached(pipelines, target, () => CreatePipeline(target)).Map(held => {
            using Lifetime<IMTLRenderPipelineState> pipeline = held;
            PresentUniforms uniforms = new(opacity, flipY ? 1u : 0u);
            encoder.SetRenderPipelineState(pipeline.Value);
            encoder.SetFragmentTexture(source, 0);
            encoder.SetFragmentSamplerState(sampler, 0);
            unsafe {
                encoder.SetVertexBytes((nint)(&uniforms), (nuint)sizeof(PresentUniforms), 0);
                encoder.SetFragmentBytes((nint)(&uniforms), (nuint)sizeof(PresentUniforms), 0);
            }
            encoder.DrawPrimitives(MTLPrimitiveType.Triangle, 0, 3);
            return unit;
        });

    private Fin<IMTLRenderPipelineState> CreatePipeline(PresentTarget target) =>
        from loaded in library.Value
        from vertex in Optional(loaded.CreateFunction("present_vertex")).ToFin(Fault.Of(MetalReason.Missing, "present_vertex"))
        from fragment in Optional(loaded.CreateFunction("present_fragment")).ToFin(Fault.Of(MetalReason.Missing, "present_fragment"))
        from state in BuildPipeline(vertex, fragment, target)
        select state;

    private Fin<IMTLRenderPipelineState> BuildPipeline(IMTLFunction vertex, IMTLFunction fragment, PresentTarget target) {
        using IMTLFunction ownedVertex = vertex;
        using IMTLFunction ownedFragment = fragment;
        using MTLRenderPipelineDescriptor descriptor = new() {
            VertexFunction = ownedVertex,
            FragmentFunction = ownedFragment,
            DepthAttachmentPixelFormat = target.DepthStencil,
            StencilAttachmentPixelFormat = target.DepthStencil,
            RasterSampleCount = target.SampleCount,
        };
        MTLRenderPipelineColorAttachmentDescriptor color0 = descriptor.ColorAttachments[0];
        color0.PixelFormat = target.Color0;
        if (target.Blend) {
            color0.BlendingEnabled = true;
            color0.SourceRgbBlendFactor = MTLBlendFactor.One;
            color0.DestinationRgbBlendFactor = MTLBlendFactor.OneMinusSourceAlpha;
            color0.SourceAlphaBlendFactor = MTLBlendFactor.One;
            color0.DestinationAlphaBlendFactor = MTLBlendFactor.OneMinusSourceAlpha;
        }
        if (target.Color1 is not MTLPixelFormat.Invalid)
            descriptor.ColorAttachments[1].PixelFormat = target.Color1;
        return Optional(device.CreateRenderPipelineState(descriptor, out NSError error))
            .ToFin(Fault.Of(MetalReason.Refused, target, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));
    }

    private static Fin<IMTLLibrary> LoadLibrary(IMTLDevice device) {
        string name = typeof(ViewportPresenter).Assembly.GetName().Name ?? nameof(ViewportPresenter);
        return Optional(typeof(ViewportPresenter).Assembly.GetManifestResourceStream($"{name}.metallib")).ToFin(Fault.Of(MetalReason.Missing, name)).Bind(stream => {
            using Stream owned = stream;
            byte[] bytes = GC.AllocateUninitializedArray<byte>(checked((int)owned.Length));
            owned.ReadExactly(bytes);
            return Optional(device.CreateLibrary(DispatchData.FromReadOnlySpan(bytes), out NSError error))
                .ToFin(Fault.Of(MetalReason.Refused, name, inner: Optional(error).Map(static failed => Error.New(new NSErrorException(failed)))));
        });
    }

    // --- [RELEASE]

    public void Dispose() {
        pipelines.Clear();
        if (library.IsValueCreated)
            library.Value.IfSucc(static loaded => loaded.Dispose());
        sampler.Dispose();
    }
}
