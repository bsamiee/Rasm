using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Foundation;
using Metal;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct PresentTarget(MTLPixelFormat Color0, MTLPixelFormat Color1, MTLPixelFormat Depth, MTLPixelFormat Stencil, nuint SampleCount, bool Blend);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ViewportPresenter(IMTLDevice device) : IDisposable {
    private const int PipelineCapacity = 32;

    private readonly PipelineCache _functions = new(device);
    private readonly IScopedCache<PresentTarget, IMTLRenderPipelineState> _pipelines =
        new ConcurrentLruBuilder<PresentTarget, IMTLRenderPipelineState>().WithCapacity(PipelineCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly bool _supports32BitFloatFiltering = device.Supports32BitFloatFiltering;

    // --- [DRAWING]

    public Fin<Unit> Draw(IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source, float opacity = 1f, bool flipY = false) =>
        PipelineCache.Cached(_pipelines, target, () => CreatePipeline(target)).Map(held => {
            using Lifetime<IMTLRenderPipelineState> pipeline = held;
            Present_uniforms uniforms = new() {
                opacity = opacity,
                flipped = flipY.Flag,
                software_linear = (!_supports32BitFloatFiltering && source.PixelFormat is MTLPixelFormat.R32Float or MTLPixelFormat.RG32Float or MTLPixelFormat.RGBA32Float).Flag,
            };
            encoder.SetRenderPipelineState(pipeline.Value);
            encoder.SetFragmentTexture(source, 0);
            unsafe {
                encoder.SetVertexBytes((nint)(&uniforms), (nuint)sizeof(Present_uniforms), 0);
                encoder.SetFragmentBytes((nint)(&uniforms), (nuint)sizeof(Present_uniforms), 0);
            }
            encoder.DrawPrimitives(MTLPrimitiveType.Triangle, 0, 3);
            return unit;
        });

    private Fin<IMTLRenderPipelineState> CreatePipeline(PresentTarget target) =>
        from vertex in _functions.Function(typeof(ViewportPresenter).Assembly, "present_vertex")
        from fragment in _functions.Function(typeof(ViewportPresenter).Assembly, "present_fragment")
        from state in BuildPipeline(vertex, fragment, target)
        select state;

    private Fin<IMTLRenderPipelineState> BuildPipeline(IMTLFunction vertex, IMTLFunction fragment, PresentTarget target) {
        using IMTLFunction ownedVertex = vertex;
        using IMTLFunction ownedFragment = fragment;
        using MTLRenderPipelineDescriptor descriptor = new() {
            VertexFunction = ownedVertex,
            FragmentFunction = ownedFragment,
            DepthAttachmentPixelFormat = target.Depth,
            StencilAttachmentPixelFormat = target.Stencil,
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
        return PipelineCache.Refused(device.CreateRenderPipelineState(descriptor, out NSError error), error, target);
    }

    // --- [RELEASE]

    public void Dispose() {
        _pipelines.Clear();
        _functions.Dispose();
    }
}
