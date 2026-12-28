using System.Numerics;
using BitFaster.Caching;
using Foundation;
using Metal;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct PresentTarget(
    MTLPixelFormat Color0, MTLPixelFormat Color1, MTLPixelFormat Depth, MTLPixelFormat Stencil,
    nuint SampleCount, bool Blend, MTLCompareFunction DepthCompare = MTLCompareFunction.LessEqual);

public sealed record ProjectedFrame(
    Matrix4x4 WorldToClip, Camera Camera, float SheetDepth,
    int Columns, int Rows, float SilhouetteThreshold, bool FlipY = false) {
    public ReadOnlyMemory<Vector4> ClipPlanes { get; init; }
}

[SmartEnum]
public sealed partial class LineSide {
    public static readonly LineSide Left = new(static edge => edge);
    public static readonly LineSide Right = new(static edge => new UnitLine(edge.To, edge.From));

    [UseDelegateFromConstructor]
    internal partial UnitLine Directed(UnitLine edge);
}

public readonly record struct HalfPlane(UnitLine Edge, LineSide Shown);

public sealed class FramePresenter(IMTLDevice device) : IDisposable {
    private enum Geometry { Fullscreen, Placed, Projected, Clipped }

    private readonly PipelineCache _functions = new(device);

    private readonly IScopedCache<(PresentTarget Target, Geometry Geometry, Option<metal_pixel_alpha> Output), IMTLRenderPipelineState> _pipelines =
        PipelineCache.Scoped<(PresentTarget, Geometry, Option<metal_pixel_alpha>), IMTLRenderPipelineState>(32);
    private readonly IScopedCache<MTLCompareFunction, IMTLDepthStencilState> _depth =
        PipelineCache.Scoped<MTLCompareFunction, IMTLDepthStencilState>(Enum.GetValues<MTLCompareFunction>().Length);

    public Fin<Unit> Draw(
        IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source,
        float opacity = 1f, bool flipY = false, Option<HalfPlane> halfPlane = default, Option<UnitRect> clip = default,
        Option<(ColorMetadata Source, ColorMetadata Destination)> color = default, Option<Vector4> destinationClip = default)
        => Submit(encoder, target, source, Presentation(source, opacity, flipY, halfPlane, clip), destinationClip.IsSome ? 6u : 3u, color, destinationClip: destinationClip);

    public Fin<Unit> DrawProjected(
        IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source,
        Option<IMTLTexture> depth, ProjectedFrame projection, float opacity = 1f, Option<HalfPlane> halfPlane = default, Option<UnitRect> clip = default,
        Option<(ColorMetadata Source, ColorMetadata Destination)> color = default) {
        (int columns, int rows) = depth.IsSome ? (projection.Columns, projection.Rows) : (1, 1);
        return from valid in Fault.Unless(columns > 0 && rows > 0 && (long)columns * rows <= uint.MaxValue / 6
                    && (depth.IsSome ? projection.SilhouetteThreshold >= 0f : projection.SheetDepth is > 0f and < float.PositiveInfinity), ImagingReason.Range, projection)
               from readable in Fault.Unless(depth.ForAll(texture => texture.Supports(device, MTLTextureUsage.ShaderRead)), ImagingReason.Unsupported, projection)
               let presentation = Presentation(source, opacity, projection.FlipY, halfPlane, clip)
               from drawn in Submit(encoder, target, source, presentation, 6 * (nuint)columns * (nuint)rows, color, (depth.IfNone(source), new Present_projected_uniforms {
                   presentation = presentation,
                   world_to_clip = projection.WorldToClip, camera = projection.Camera.Parameters(),
                   sheet_depth = projection.SheetDepth, silhouette_threshold = projection.SilhouetteThreshold,
                   columns = (uint)columns, rows = (uint)rows, worn = depth.IsSome.Flag,
               }), clipping: projection.ClipPlanes)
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

    private static Option<metal_pixel_encoding> Encoding(ColorMetadata metadata, MTLPixelFormat format) {
        ColorEncoding color = metadata.Encoding;
        bool hardware = format is MTLPixelFormat.BGRA8Unorm_sRGB or MTLPixelFormat.RGBA8Unorm_sRGB or MTLPixelFormat.RG8Unorm_sRGB
            or MTLPixelFormat.R8Unorm_sRGB or MTLPixelFormat.BGR10_XR_sRGB or MTLPixelFormat.BGRA10_XR_sRGB;
        bool linear = color.Transfer is Transfer.Linear || hardware;
        Option<shading_color_primaries> stated = (color.Gamut, color.Transfer) switch {
            (_, var transfer) when transfer is not Transfer.Linear && transfer != Transfer.Gamma.Srgb => None,
            (var gamut, _) when gamut == Gamut.StandardRgb => Some(shading_color_primaries.rec709),
            (var gamut, _) when gamut == Gamut.DisplayP3 => Some(shading_color_primaries.display_p3),
            (var gamut, _) when gamut == Gamut.Rec2020 => Some(shading_color_primaries.rec2020),
            _ => None,
        };
        return metadata.Content is PixelContent.Colors
            ? stated.Map(primaries => new metal_pixel_encoding {
                encoding = new shading_color_encoding { primaries = primaries, transfer = linear ? shading_color_transfer.linear : shading_color_transfer.srgb },
                alpha = metadata.Content.Code(),
            }) : None;
    }

    internal static Fin<Option<Present_color>> Converted(Option<(ColorMetadata Source, ColorMetadata Destination)> color, MTLPixelFormat source, MTLPixelFormat destination)
        => color.Filter(static pair => pair.Source.Content is PixelContent.Colors || pair.Destination.Content is PixelContent.Colors).Match(
            Some: mapping => (from input in Encoding(mapping.Source, source)
                              from output in Encoding(mapping.Destination, destination)
                              let compress = mapping.Source.EdrHeadroom > mapping.Destination.EdrHeadroom
                              select !compress && input.encoding.Equals(output.encoding) && input.encoding.transfer is shading_color_transfer.linear
                                  && input.alpha is metal_pixel_alpha.premultiplied && output.alpha is metal_pixel_alpha.premultiplied
                                  ? Option<Present_color>.None
                                  : Some(new Present_color {
                                      source = input, destination = output,
                                      source_peak = mapping.Source.EdrHeadroom, destination_peak = compress ? mapping.Destination.EdrHeadroom : 0f,
                                      levels = destination switch {
                                          MTLPixelFormat.RGBA8Unorm or MTLPixelFormat.BGRA8Unorm => byte.MaxValue,
                                          MTLPixelFormat.RGB10A2Unorm or MTLPixelFormat.BGR10A2Unorm => (1 << 10) - 1,
                                          _ => 0f,
                                      },
                                  })).ToFin(Fault.Of(ImagingReason.Unsupported, mapping)),
            None: static () => Option<Present_color>.None);

    private Fin<Unit> Submit(IMTLRenderCommandEncoder encoder, PresentTarget target, IMTLTexture source, Present_uniforms presentation, nuint vertices,
        Option<(ColorMetadata Source, ColorMetadata Destination)> color, Option<(IMTLTexture Depth, Present_projected_uniforms Record)> projection = default,
        Option<Vector4> destinationClip = default, ReadOnlyMemory<Vector4> clipping = default)
        => (from valid in Fault.Unless(encoder.Device.Handle == device.Handle && source.Supports(device, MTLTextureUsage.ShaderRead),
                ImagingReason.Unsupported, (source.PixelFormat, source.Usage))
            from bounded in Fault.Unless(clipping.Length <= InternalMetalTypes.present_most_sections, ImagingReason.Range, clipping.Length)
            from converted in Converted(color, source.PixelFormat, target.Color0)
            let geometry = !clipping.IsEmpty ? Geometry.Clipped : projection.IsSome ? Geometry.Projected : destinationClip.IsSome ? Geometry.Placed : Geometry.Fullscreen
            from pipeline in PipelineCache.Cached(_pipelines,
                (Target: target with { DepthCompare = default }, Geometry: geometry, Output: converted.Map(static colors => colors.destination.alpha)), CreatePipeline)
            select (Pipeline: pipeline, Uniforms: presentation with { sections = (uint)clipping.Length, color = converted.IfNone(presentation.color) })).Bind(held => {
                using Lifetime<IMTLRenderPipelineState> pipeline = held.Pipeline;
                MTLCompareFunction comparison = projection.IsSome && target.Depth is not MTLPixelFormat.Invalid ? target.DepthCompare : MTLCompareFunction.Always;
                return PipelineCache.Cached(_depth, comparison, CreateDepthState).Bind(depth => {
                    using Lifetime<IMTLDepthStencilState> state = depth;
                    return DrawTriangles(encoder, vertices, clipping, () => {
                        encoder.SetDepthStencilState(state.Value);
                        encoder.SetRenderPipelineState(pipeline.Value);
                        encoder.SetCullMode(MTLCullMode.None);
                        encoder.SetFragmentTexture(source, 0);
                        unsafe {
                            Present_uniforms uniforms = held.Uniforms;
                            encoder.SetFragmentBytes((nint)(&uniforms), (nuint)sizeof(Present_uniforms), 0);
                            projection.Iter(projected => {
                                Present_projected_uniforms record = projected.Record;
                                encoder.SetVertexTexture(projected.Depth, 0);
                                encoder.SetVertexBytes((nint)(&record), (nuint)sizeof(Present_projected_uniforms), 0);
                            });
                            destinationClip.Iter(destination => encoder.SetVertexBytes((nint)(&destination), (nuint)sizeof(Vector4), 1));
                        }
                    });
                });
            });

    private Fin<Unit> DrawTriangles(IMTLRenderCommandEncoder encoder, nuint vertices, ReadOnlyMemory<Vector4> clipping, Action bind) {
        unsafe {
            fixed (Vector4* planes = clipping.Span) {
                nuint length = (nuint)clipping.Length * (nuint)sizeof(Vector4);
                if (length > 0)
                    encoder.SetFragmentBytes((nint)planes, length, 1);
                bind();
                encoder.DrawPrimitives(MTLPrimitiveType.Triangle, 0, vertices);
                return unit;
            }
        }
    }

    private Fin<IMTLDepthStencilState> CreateDepthState(MTLCompareFunction comparison) {
        using MTLDepthStencilDescriptor descriptor = new() { DepthCompareFunction = comparison, DepthWriteEnabled = false };
        return Optional(device.CreateDepthStencilState(descriptor)).ToFin(Fault.Of(MetalReason.Refused, comparison));
    }

    private Fin<IMTLRenderPipelineState> CreatePipeline((PresentTarget Target, Geometry Geometry, Option<metal_pixel_alpha> Output) key) {
        PresentTarget target = key.Target;
        string vertexName = key.Geometry switch {
            Geometry.Fullscreen => "present_vertex",
            Geometry.Placed => "present_placed_vertex",
            _ => "present_projected_vertex",
        };
        string fragmentName = key.Geometry is Geometry.Clipped ? "present_sectioned_fragment" : "present_fragment";
        using MTLRenderPipelineDescriptor descriptor = new() {
            DepthAttachmentPixelFormat = target.Depth, StencilAttachmentPixelFormat = target.Stencil, RasterSampleCount = target.SampleCount,
        };
        MTLRenderPipelineColorAttachmentDescriptor color = descriptor.ColorAttachments[0];
        color.PixelFormat = target.Color0;
        color.BlendingEnabled = target.Blend;
        color.SourceRgbBlendFactor = key.Output == Some(metal_pixel_alpha.straight) ? MTLBlendFactor.SourceAlpha : MTLBlendFactor.One;
        color.DestinationRgbBlendFactor = MTLBlendFactor.OneMinusSourceAlpha;
        color.DestinationAlphaBlendFactor = MTLBlendFactor.OneMinusSourceAlpha;
        descriptor.ColorAttachments[1].PixelFormat = target.Color1;
        descriptor.ColorAttachments[1].WriteMask = MTLColorWriteMask.None;
        return _functions.WithFunction(typeof(FramePresenter).Assembly, vertexName, [], vertex =>
            _functions.WithFunction(typeof(FramePresenter).Assembly, fragmentName, key.Output.ToSeq().Map(static alpha => ((int)InternalMetalTypes.present_constant_alpha, (uint)alpha)), fragment => {
                (descriptor.VertexFunction, descriptor.FragmentFunction) = (vertex, fragment);
                return PipelineCache.Refused(device.CreateRenderPipelineState(descriptor, out NSError error), error, target);
            }));
    }

    public void Dispose() {
        _depth.Clear();
        _pipelines.Clear();
        _functions.Dispose();
    }
}
