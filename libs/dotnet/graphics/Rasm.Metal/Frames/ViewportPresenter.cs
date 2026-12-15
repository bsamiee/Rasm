using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Foundation;
using Metal;
using Rasm.Metal.Pipelines;
using Rasm.UI.Editing.Values;

namespace Rasm.Metal.Frames;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct PresentTarget(MTLPixelFormat Color0, MTLPixelFormat Color1, MTLPixelFormat Depth, MTLPixelFormat Stencil, nuint SampleCount, bool Blend);

[SmartEnum]
public sealed partial class LineSide {
    public static readonly LineSide Left = new(-1f);
    public static readonly LineSide Right = new(1f);

    internal float Sign { get; }
}

public readonly record struct HalfPlane(UnitLine Edge, LineSide Shown) {
    internal Vector3 Coefficients {
        get {
            Vector2 along = Edge.To.Vector - Edge.From.Vector;
            Vector2 normal = new Vector2(-along.Y, along.X) * Shown.Sign;
            return new(normal, -Vector2.Dot(normal, Edge.From.Vector));
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ViewportPresenter(IMTLDevice device) : IDisposable {
    private const int PipelineCapacity = 32;

    private readonly PipelineCache _functions = new(device);
    private readonly IScopedCache<PresentTarget, IMTLRenderPipelineState> _pipelines =
        new ConcurrentLruBuilder<PresentTarget, IMTLRenderPipelineState>().WithCapacity(PipelineCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly bool _supports32BitFloatFiltering = device.Supports32BitFloatFiltering;

    // --- [DRAWING]

    public Fin<Unit> Draw(IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source, float opacity = 1f, bool flipY = false, Option<HalfPlane> halfPlane = default)
        => PipelineCache.Cached(_pipelines, target, CreatePipeline).Map(held => {
            using Lifetime<IMTLRenderPipelineState> pipeline = held;
            Present_uniforms uniforms = new() {
                opacity = opacity,
                flipped = flipY.Flag,
                software_linear = (!_supports32BitFloatFiltering && source.PixelFormat is MTLPixelFormat.R32Float or MTLPixelFormat.RG32Float or MTLPixelFormat.RGBA32Float).Flag,
                half_plane = halfPlane.Map(static plane => plane.Coefficients).IfNone(Vector3.Zero),
            };
            encoder.SetRenderPipelineState(pipeline.Value);
            encoder.SetCullMode(MTLCullMode.None);
            encoder.SetFragmentTexture(source, 0);
            unsafe {
                encoder.SetVertexBytes((nint)(&uniforms), (nuint)sizeof(Present_uniforms), 0);
                encoder.SetFragmentBytes((nint)(&uniforms), (nuint)sizeof(Present_uniforms), 0);
            }

            encoder.DrawPrimitives(MTLPrimitiveType.Triangle, 0, 3);
            return unit;
        });

    private Fin<IMTLRenderPipelineState> CreatePipeline(PresentTarget target)
        => (from vertex in use(IO.lift(() => _functions.Function(typeof(ViewportPresenter).Assembly, "present_vertex")))
            from fragment in use(IO.lift(() => _functions.Function(typeof(ViewportPresenter).Assembly, "present_fragment")))
            from descriptor in use(() => new MTLRenderPipelineDescriptor {
                VertexFunction = vertex, FragmentFunction = fragment, DepthAttachmentPixelFormat = target.Depth,
                StencilAttachmentPixelFormat = target.Stencil, RasterSampleCount = target.SampleCount,
            })
            from state in IO.lift(() => {
                MTLRenderPipelineColorAttachmentDescriptor color = descriptor.ColorAttachments[0];
                color.PixelFormat = target.Color0;
                color.BlendingEnabled = target.Blend;
                color.DestinationRgbBlendFactor = MTLBlendFactor.OneMinusSourceAlpha;
                color.DestinationAlphaBlendFactor = MTLBlendFactor.OneMinusSourceAlpha;
                descriptor.ColorAttachments[1].PixelFormat = target.Color1;
                return PipelineCache.Refused(device.CreateRenderPipelineState(descriptor, out NSError error), error, target);
            })
            select state).Bracket().RunSafe();

    // --- [RELEASE]

    public void Dispose() {
        _pipelines.Clear();
        _functions.Dispose();
    }
}
