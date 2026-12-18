using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Foundation;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.UI.Editing.Values;

namespace Rasm.Metal.Frames;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct PresentTarget(
    MTLPixelFormat Color0, MTLPixelFormat Color1, MTLPixelFormat Depth, MTLPixelFormat Stencil,
    nuint SampleCount, bool Blend, MTLCompareFunction DepthCompare = MTLCompareFunction.LessEqual);

public sealed record ProjectedFrame(
    Matrix4x4 WorldToClip, Camera Camera, float SheetDepth,
    int Columns, int Rows, float SilhouetteThreshold, bool FlipY = false);

[SmartEnum]
public sealed partial class LineSide {
    public static readonly LineSide Left = new(static edge => edge);
    public static readonly LineSide Right = new(static edge => new UnitLine(edge.To, edge.From));

    [UseDelegateFromConstructor]
    internal partial UnitLine Directed(UnitLine edge);
}

public readonly record struct HalfPlane(UnitLine Edge, LineSide Shown);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ViewportPresenter(IMTLDevice device) : IDisposable {

    private readonly PipelineCache _functions = new(device);
    private readonly IScopedCache<(PresentTarget Target, Type Uniforms), IMTLRenderPipelineState> _pipelines =
        new ConcurrentLruBuilder<(PresentTarget Target, Type Uniforms), IMTLRenderPipelineState>().WithCapacity(32).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly IScopedCache<MTLCompareFunction, IMTLDepthStencilState> _depth =
        new ConcurrentLruBuilder<MTLCompareFunction, IMTLDepthStencilState>().WithCapacity(Enum.GetValues<MTLCompareFunction>().Length).AsScopedCache().WithAtomicGetOrAdd().Build();

    // --- [DRAWING]

    public Fin<Unit> Draw(
        IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source,
        float opacity = 1f, bool flipY = false, Option<HalfPlane> halfPlane = default, Option<UnitRect> clip = default)
        => Submit(encoder, target, source, Presentation(source, opacity, flipY, halfPlane, clip), 3);

    public Fin<Unit> DrawProjected(
        IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source,
        Option<IMTLTexture> depth, ProjectedFrame projection, float opacity = 1f, Option<HalfPlane> halfPlane = default, Option<UnitRect> clip = default) {
        (int columns, int rows) = depth.IsSome ? (projection.Columns, projection.Rows) : (1, 1);
        return (from valid in Fault.Unless(columns > 0 && rows > 0 && (long)columns * rows <= uint.MaxValue / 6
                    && (depth.IsSome ? projection.SilhouetteThreshold >= 0f : projection.SheetDepth is > 0f and < float.PositiveInfinity), ImagingReason.Range, projection)
                from readable in Fault.Unless(depth.ForAll(texture => texture.Supports(device, MTLTextureUsage.ShaderRead)), ImagingReason.Unsupported, projection)
                from held in PipelineCache.Cached(_depth, target.DepthCompare, comparison => {
                    using MTLDepthStencilDescriptor descriptor = new() { DepthCompareFunction = comparison, DepthWriteEnabled = false };
                    return Optional(device.CreateDepthStencilState(descriptor)).ToFin(Fault.Of(MetalReason.Refused, comparison));
                })
                select held).Bind(held => {
                    using Lifetime<IMTLDepthStencilState> state = held;
                    encoder.SetDepthStencilState(state.Value);
                    encoder.SetVertexTexture(depth.IfNone(source), 0);
                    return Submit(encoder, target, source, new Present_projected_uniforms {
                        world_to_clip = projection.WorldToClip, camera = projection.Camera.Parameters,
                        sheet_depth = projection.SheetDepth, silhouette_threshold = projection.SilhouetteThreshold,
                        columns = (uint)columns, rows = (uint)rows, worn = depth.IsSome.Flag,
                        presentation = Presentation(source, opacity, projection.FlipY, halfPlane, clip),
                    }, 6 * (nuint)columns * (nuint)rows);
                });
    }

    private Present_uniforms Presentation(IMTLTexture source, float opacity, bool flipY, Option<HalfPlane> halfPlane, Option<UnitRect> clip)
        => new() {
            opacity = opacity,
            flipped = flipY.Flag,
            software_linear = (!device.Supports32BitFloatFiltering && source.PixelFormat is MTLPixelFormat.R32Float or MTLPixelFormat.RG32Float or MTLPixelFormat.RGBA32Float).Flag,
            half_plane = halfPlane.Map(static plane => plane.Shown.Directed(plane.Edge))
                .Map(static edge => new Present_half_plane { start = edge.From.Vector, end = edge.To.Vector })
                .IfNone(default(Present_half_plane)),
            clip = clip.Map(static area => new Vector4(area.Low.Vector, (float)area.High.X, (float)area.High.Y)).IfNone(new Vector4(0f, 0f, 1f, 1f)),
        };

    private Fin<Unit> Submit<T>(IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source, T parameters, nuint vertices) where T : unmanaged
        => Fault.Unless(source.Supports(device, MTLTextureUsage.ShaderRead), ImagingReason.Unsupported, (source.PixelFormat, source.Usage))
            .Bind(_ => PipelineCache.Cached(_pipelines, (Target: target with { DepthCompare = default }, Uniforms: typeof(T)), CreatePipeline))
            .Map(held => {
                using Lifetime<IMTLRenderPipelineState> pipeline = held;
                encoder.SetRenderPipelineState(pipeline.Value);
                encoder.SetCullMode(MTLCullMode.None);
                encoder.SetFragmentTexture(source, 0);
                unsafe {
                    T uniforms = parameters;
                    encoder.SetVertexBytes((nint)(&uniforms), (nuint)sizeof(T), 0);
                    encoder.SetFragmentBytes((nint)(&uniforms), (nuint)sizeof(T), 0);
                }

                encoder.DrawPrimitives(MTLPrimitiveType.Triangle, 0, vertices);
                return unit;
            });

    private Fin<IMTLRenderPipelineState> CreatePipeline((PresentTarget Target, Type Uniforms) key) {
        PresentTarget target = key.Target;
        (string vertexName, string fragmentName) = key.Uniforms == typeof(Present_uniforms)
            ? ("present_vertex", "present_fragment")
            : ("present_projected_vertex", "present_projected_fragment");
        using MTLRenderPipelineDescriptor descriptor = new() {
            DepthAttachmentPixelFormat = target.Depth, StencilAttachmentPixelFormat = target.Stencil, RasterSampleCount = target.SampleCount,
        };
        MTLRenderPipelineColorAttachmentDescriptor color = descriptor.ColorAttachments[0];
        color.PixelFormat = target.Color0;
        color.BlendingEnabled = target.Blend;
        color.DestinationRgbBlendFactor = MTLBlendFactor.OneMinusSourceAlpha;
        color.DestinationAlphaBlendFactor = MTLBlendFactor.OneMinusSourceAlpha;
        descriptor.ColorAttachments[1].PixelFormat = target.Color1;
        return _functions.Function(typeof(ViewportPresenter).Assembly, vertexName).Bind(vertex => {
            using IMTLFunction ownedVertex = vertex;
            return _functions.Function(typeof(ViewportPresenter).Assembly, fragmentName).Bind(fragment => {
                using IMTLFunction ownedFragment = fragment;
                (descriptor.VertexFunction, descriptor.FragmentFunction) = (ownedVertex, ownedFragment);
                return PipelineCache.Refused(device.CreateRenderPipelineState(descriptor, out NSError error), error, target);
            });
        });
    }

    // --- [RELEASE]

    public void Dispose() {
        _depth.Clear();
        _pipelines.Clear();
        _functions.Dispose();
    }
}
