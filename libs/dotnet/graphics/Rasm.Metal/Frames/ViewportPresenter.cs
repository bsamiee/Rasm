using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Foundation;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Presentation.Editing.Values;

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
    private readonly IScopedCache<(PresentTarget Target, Type Uniforms, bool Convert), IMTLRenderPipelineState> _pipelines =
        new ConcurrentLruBuilder<(PresentTarget Target, Type Uniforms, bool Convert), IMTLRenderPipelineState>().WithCapacity(32).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly IScopedCache<MTLCompareFunction, IMTLDepthStencilState> _depth =
        new ConcurrentLruBuilder<MTLCompareFunction, IMTLDepthStencilState>().WithCapacity(Enum.GetValues<MTLCompareFunction>().Length).AsScopedCache().WithAtomicGetOrAdd().Build();

    // --- [DRAWING]

    public Fin<Unit> Draw(
        IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source,
        float opacity = 1f, bool flipY = false, Option<HalfPlane> halfPlane = default, Option<UnitRect> clip = default,
        Option<(ColorEncoding Source, ColorEncoding Destination)> color = default)
        => Submit(encoder, target, source, CommandPresentation(source, opacity, flipY, halfPlane, clip), 3, color);

    public Fin<Unit> DrawProjected(
        IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source,
        Option<IMTLTexture> depth, ProjectedFrame projection, float opacity = 1f, Option<HalfPlane> halfPlane = default, Option<UnitRect> clip = default,
        Option<(ColorEncoding Source, ColorEncoding Destination)> color = default) {
        (int columns, int rows) = depth.IsSome ? (projection.Columns, projection.Rows) : (1, 1);
        return from valid in Fault.Unless(columns > 0 && rows > 0 && (long)columns * rows <= uint.MaxValue / 6
                    && (depth.IsSome ? projection.SilhouetteThreshold >= 0f : projection.SheetDepth is > 0f and < float.PositiveInfinity), ImagingReason.Range, projection)
               from readable in Fault.Unless(depth.ForAll(texture => texture.Supports(device, MTLTextureUsage.ShaderRead)), ImagingReason.Unsupported, projection)
               from drawn in Submit(encoder, target, source, new Present_projected_uniforms {
                   world_to_clip = projection.WorldToClip, camera = projection.Camera.Parameters(),
                   sheet_depth = projection.SheetDepth, silhouette_threshold = projection.SilhouetteThreshold,
                   columns = (uint)columns, rows = (uint)rows, worn = depth.IsSome.Flag,
                   presentation = Presentation(source, opacity, projection.FlipY, halfPlane, clip),
               }, 6 * (nuint)columns * (nuint)rows, color, Some(depth.IfNone(source)))
               select drawn;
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

    private static Option<metal_display_encoding> Encoding(ColorEncoding color, MTLPixelFormat format) {
        bool linear = color.Transfer is Transfer.Linear || format is MTLPixelFormat.BGRA8Unorm_sRGB or MTLPixelFormat.RGBA8Unorm_sRGB
            or MTLPixelFormat.RG8Unorm_sRGB or MTLPixelFormat.R8Unorm_sRGB;
        return (color.Gamut == Gamut.StandardRgb, color.Gamut == Gamut.DisplayP3, linear, color.Transfer == Transfer.Gamma.Srgb) switch {
            (true, _, true, _) => Some(metal_display_encoding.linear_srgb),
            (_, true, true, _) => Some(metal_display_encoding.linear_display_p3),
            (true, _, false, true) => Some(metal_display_encoding.srgb),
            (_, true, false, true) => Some(metal_display_encoding.display_p3),
            _ => None,
        };
    }

    private static Fin<Option<Present_color>> Converted(Option<(ColorEncoding Source, ColorEncoding Destination)> color, MTLPixelFormat source, MTLPixelFormat destination)
        => color.Match(Some: mapping => (from input in Encoding(mapping.Source, source)
                                         from output in Encoding(mapping.Destination, destination)
                                         select input == output ? Option<Present_color>.None : Some(new Present_color {
                                             source = new metal_pixel_encoding { encoding = input, alpha = metal_pixel_alpha.premultiplied },
                                             destination = new metal_pixel_encoding { encoding = output, alpha = metal_pixel_alpha.premultiplied },
                                         })).ToFin(Fault.Of(ImagingReason.Unsupported, mapping)),
            None: static () => Option<Present_color>.None);

    private Fin<Unit> Submit<T>(IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source, T parameters, nuint vertices,
        Option<(ColorEncoding Source, ColorEncoding Destination)> color, Option<IMTLTexture> projectedDepth = default) where T : unmanaged
        => (from valid in Fault.Unless(encoder.Device.Handle == device.Handle && source.Supports(device, MTLTextureUsage.ShaderRead),
                ImagingReason.Unsupported, (source.PixelFormat, source.Usage))
            from converted in Converted(color, source.PixelFormat, target.Color0)
            from pipeline in PipelineCache.Cached(_pipelines, (Target: target with { DepthCompare = default }, Uniforms: typeof(T), Convert: converted.IsSome), CreatePipeline)
            select (Pipeline: pipeline, Color: converted)).Bind(held => {
                using Lifetime<IMTLRenderPipelineState> pipeline = held.Pipeline;
                MTLCompareFunction comparison = projectedDepth.IsSome && target.Depth is not MTLPixelFormat.Invalid ? target.DepthCompare : MTLCompareFunction.Always;
                return PipelineCache.Cached(_depth, comparison, CreateDepthState).Map(depth => {
                    using Lifetime<IMTLDepthStencilState> state = depth;
                    encoder.SetDepthStencilState(state.Value);
                    projectedDepth.Iter(texture => encoder.SetVertexTexture(texture, 0));
                    encoder.SetRenderPipelineState(pipeline.Value);
                    encoder.SetCullMode(MTLCullMode.None);
                    encoder.SetFragmentTexture(source, 0);
                    unsafe {
                        T uniforms = parameters;
                        encoder.SetVertexBytes((nint)(&uniforms), (nuint)sizeof(T), 0);
                        encoder.SetFragmentBytes((nint)(&uniforms), (nuint)sizeof(T), 0);
                        held.Color.Iter(payload => encoder.SetFragmentBytes((nint)(&payload), (nuint)sizeof(Present_color), 1));
                    }

                    encoder.DrawPrimitives(MTLPrimitiveType.Triangle, 0, vertices);
                    return unit;
                });
            });

    private Fin<IMTLDepthStencilState> CreateDepthState(MTLCompareFunction comparison) {
        using MTLDepthStencilDescriptor descriptor = new() { DepthCompareFunction = comparison, DepthWriteEnabled = false };
        return Optional(device.CreateDepthStencilState(descriptor)).ToFin(Fault.Of(MetalReason.Refused, comparison));
    }

    private Fin<IMTLRenderPipelineState> CreatePipeline((PresentTarget Target, Type Uniforms, bool Convert) key) {
        PresentTarget target = key.Target;
        (string vertexName, string fragmentName) = key.Uniforms == typeof(Present_uniforms)
            ? ("present_vertex", key.Convert ? "present_color_fragment" : "present_fragment")
            : ("present_projected_vertex", key.Convert ? "present_projected_color_fragment" : "present_projected_fragment");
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
