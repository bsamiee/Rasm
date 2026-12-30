using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using BitFaster.Caching;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record PassAttachments(
    Seq<MTLPixelFormat> Colors, MTLPixelFormat Depth = MTLPixelFormat.Invalid, MTLPixelFormat Stencil = MTLPixelFormat.Invalid, nuint Samples = 1) {
    public bool Metal4 { get; init; }

    public static PassAttachments Of(MTLRenderPassDescriptor pass) => Of(pass.ColorAttachments, pass.DepthAttachment?.Texture, pass.StencilAttachment?.Texture, pass.DefaultRasterSampleCount);

    public static PassAttachments Of(MTL4RenderPassDescriptor pass) => Of(pass.ColorAttachments, pass.DepthAttachment?.Texture, pass.StencilAttachment?.Texture, pass.DefaultRasterSampleCount) with { Metal4 = true };

    private static PassAttachments Of(MTLRenderPassColorAttachmentDescriptorArray colors, IMTLTexture? depth, IMTLTexture? stencil, nuint samples) {
        Seq<Option<IMTLTexture>> drawn = toSeq(Range(0, PaceTypes.scheduling_color_limit)).Map(slot => Optional(colors[slot].Texture)).Strict();
        return new(drawn.Map(static color => color.Map(static texture => texture.PixelFormat).IfNone(MTLPixelFormat.Invalid)).Strict(),
            depth?.PixelFormat ?? MTLPixelFormat.Invalid, stencil?.PixelFormat ?? MTLPixelFormat.Invalid,
            (drawn.Somes() + Seq(Optional(depth), Optional(stencil)).Somes()).Head.Map(static texture => {
                nuint count = SampleCount(texture.Handle, Selector.GetHandle("sampleCount"));
                GC.KeepAlive(texture);
                return count;
            }).IfNone(samples));
    }

    [LibraryImport(Constants.ObjectiveCLibrary, EntryPoint = "objc_msgSend")]
    private static partial nuint SampleCount(nint texture, nint selector);
}

public sealed record PictureView(Matrix4x4 WorldToClip, Camera Camera, Either<UnitsNet.Length, (IMTLTexture Depth, int Columns, int Rows, UnitsNet.Length Jump)> Surface) {
    public ReadOnlyMemory<Vector4> Sections { get; init; }

    public MTLCompareFunction DepthCompare { get; init; } = MTLCompareFunction.LessEqual;

    public bool WritesDepth { get; init; }
}

public sealed record PresentedPicture(IMTLTexture Texture, Either<(Vector2 First, Vector2 Last), PictureView> Place) {
    public static (Vector2 First, Vector2 Last) Whole => (new(-1f, 1f), new(1f, -1f));

    public Option<UnitRect> Crop { get; init; }

    public Option<UnitLine> Edge { get; init; }

    public float Opacity { get; init; } = 1f;

    public bool BottomUp { get; init; }

    public bool Blends { get; init; } = true;

    public Option<(PixelContent Source, PixelContent Destination)> Color { get; init; }

    public uint Frame { get; init; }
}

// --- [PRESENTER] -----------------------------------------------------------------------

internal enum ShaderFunction {
    ImagingPresentFragment, ImagingPresentPlacedVertex, ImagingPresentProjectedVertex, ImagingPresentSectionedFragment, ImagingPresentVertex,
}

public sealed class FramePresenter {
    private const int RecordAlignment = 16;

    internal static FrozenDictionary<ShaderFunction, ProgramKey> Programs { get; } = Enum.GetValues<ShaderFunction>()
        .ToFrozenDictionary(identity, static shader => new ProgramKey(KernelRecord.Shaders, JsonNamingPolicy.SnakeCaseLower.ConvertName(shader.ToString()), []));

    private readonly record struct Record(MTLRenderStages Stage, nuint Slot, ReadOnlyMemory<byte> Bytes) {
        internal static Record Of<T>(MTLRenderStages stage, nuint slot, params ReadOnlySpan<T> values) where T : unmanaged => new(stage, slot, MemoryMarshal.AsBytes(values).ToArray());
    }

    private sealed record Drawing(
        nuint Vertices, Seq<Record> Records, Seq<(MTLRenderStages Stage, IMTLTexture Texture)> Textures,
        Lifetime<IMTLRenderPipelineState> Pipeline, Lifetime<IMTLDepthStencilState> Depth) : IDisposable {
        private readonly Stack<IDisposable> _held = new([Depth, Pipeline]);

        internal T Hold<T>(T owner) where T : IDisposable {
            _held.Push(owner);
            return owner;
        }

        public void Dispose() {
            Seq<IDisposable> owners;
            lock (_held) {
                owners = toSeq(_held).Strict();
                _held.Clear();
            }

            _ = owners.Map(static owner => Try.lift(owner.Dispose).Run()).Strict().Traverse(identity).As().ThrowIfFail();
        }
    }

    private readonly PipelineCache _pipelines;
    private readonly TexturePool _textures;

    internal FramePresenter(PipelineCache pipelines, TexturePool textures) => (_pipelines, _textures) = (pipelines, textures);

    public IO<Unit> Prepare(PassAttachments pass, PresentedPicture picture)
        => IO.liftAsync(environment => Task.Run(() => Prepared(_textures.Device, pass, picture).Map(static drawing => fun(drawing.Dispose)()), environment.Token))
            .Bind(static made => IO.lift(made));

    public Fin<Unit> Draw(IMTLRenderCommandEncoder encoder, PassAttachments pass, PresentedPicture picture)
        => Prepared(encoder.Device, pass with { Metal4 = false }, picture).Map(drawing => {
            using (drawing) {
                encoder.SetRenderPipelineState(drawing.Pipeline.Value);
                encoder.SetDepthStencilState(drawing.Depth.Value);
                encoder.SetCullMode(MTLCullMode.None);
                drawing.Records.Iter(record => {
                    using System.Buffers.MemoryHandle pinned = record.Bytes.Pin();
                    unsafe {
                        (record.Stage is MTLRenderStages.Vertex ? encoder.SetVertexBytes : (Action<nint, nuint, nuint>)encoder.SetFragmentBytes)(
                            (nint)pinned.Pointer, (nuint)record.Bytes.Length, record.Slot);
                    }
                });
                drawing.Textures.Iter(row => (row.Stage is MTLRenderStages.Vertex ? encoder.SetVertexTexture : (Action<IMTLTexture, nuint>)encoder.SetFragmentTexture)(row.Texture, 0));
                encoder.DrawPrimitives(MTLPrimitiveType.Triangle, 0, drawing.Vertices);
                return unit;
            }
        });

    public Fin<Unit> Draw(IMTL4RenderCommandEncoder encoder, GpuCommands commands, PassAttachments pass, PresentedPicture picture)
        => from buffer in Optional(encoder.CommandBuffer).ToFin(Fault.Of(MetalReason.Missing, nameof(IMTL4CommandEncoder.CommandBuffer)))
           from drawing in Prepared(buffer.Device, pass with { Metal4 = true }, picture)
           from held in Try.lift(Fin<Unit> () => Encoded(encoder, buffer, drawing).Map(_ => commands.Keep(drawing))).Run().MapFail(error => fun(drawing.Dispose)().Return(error))
           select held;

    // --- [PLACES]

    private Fin<Drawing> Prepared(IMTLDevice device, PassAttachments pass, PresentedPicture picture)
        => from color in Converted(picture.Color, picture.Texture.PixelFormat, pass.Colors.Head.IfNone(MTLPixelFormat.Invalid))
           let view = picture.Place.Match(Left: static _ => Option<PictureView>.None, Right: static held => Some(held))
           let sections = view.Map(static held => held.Sections).IfNone(ReadOnlyMemory<Vector4>.Empty)
           let uniforms = new imaging_present_uniforms {
               opacity = picture.Opacity,
               flipped = picture.BottomUp.Flag,
               software_linear = (!_textures.Device.Supports32BitFloatFiltering
                   && picture.Texture.PixelFormat is MTLPixelFormat.R32Float or MTLPixelFormat.RG32Float or MTLPixelFormat.RGBA32Float).Flag,
               sections = (uint)sections.Length,
               half_plane = picture.Edge.Map(static edge => new imaging_present_half_plane { start = edge.From.Vector, end = edge.To.Vector }).IfNone(default(imaging_present_half_plane)),
               clip = picture.Crop.Map(static area => new Vector4(area.Low.Vector, (float)area.High.X, (float)area.High.Y)).IfNone(new Vector4(0f, 0f, 1f, 1f)),
               color = color.Map(mapping => mapping with { frame = picture.Frame }).IfNone(default(imaging_present_color)),
           }
           from placed in picture.Place.Match(
               Left: static corners => (Vertex: Programs[ShaderFunction.ImagingPresentPlacedVertex].Entry, Vertices: (nuint)6, Depth: Option<IMTLTexture>.None,
                   Record: Record.Of(MTLRenderStages.Vertex, 1, new Vector4(corners.First, corners.Last.X, corners.Last.Y))),
               Right: held => Projected(held, uniforms, picture.Texture))
           let textures = placed.Depth.ToSeq().Map(static depth => (Stage: MTLRenderStages.Vertex, Texture: depth)).Add((MTLRenderStages.Fragment, picture.Texture)).Strict()
           from bounded in Fault.Unless(sections.Length <= InternalMetalTypes.imaging_present_most_sections, ImagingReason.Range, sections.Length)
           from readable in Fault.Unless(device.Handle == _textures.Device.Handle && textures.ForAll(row => row.Texture.Supports(_textures.Device, MTLTextureUsage.ShaderRead)),
               ImagingReason.Unsupported, (picture.Texture.PixelFormat, picture.Texture.Usage))
           let tested = view.Filter(_ => pass.Depth is not MTLPixelFormat.Invalid)
           from depth in _pipelines.DepthTest(tested.Map(static held => held.DepthCompare).IfNone(MTLCompareFunction.Always), tested.Exists(static held => held.WritesDepth))
           let alpha = color.Map(static mapping => mapping.destination.alpha)
           from pipeline in _pipelines.Drawing(new RenderKey(pass, placed.Vertex,
               Programs[sections.IsEmpty ? ShaderFunction.ImagingPresentFragment : ShaderFunction.ImagingPresentSectionedFragment] with {
                   Constants = alpha.ToSeq().Map(static stated => (InternalMetalTypes.imaging_present_constant_alpha, (uint)stated)).Strict(),
               },
               picture.Blends ? Some(alpha == Some(shading_color_alpha.straight) ? MTLBlendFactor.SourceAlpha : MTLBlendFactor.One) : None))
               .MapFail(error => fun(depth.Dispose)().Return(error))
           select new Drawing(placed.Vertices, [
               placed.Record, Record.Of(MTLRenderStages.Fragment, 0, uniforms),
               .. view.Filter(_ => !sections.IsEmpty).Map(static held => Record.Of(MTLRenderStages.Fragment, 1, held.Sections.Span)).ToSeq(),
           ], textures, pipeline, depth);

    private static Fin<(string Vertex, nuint Vertices, Option<IMTLTexture> Depth, Record Record)> Projected(PictureView view, imaging_present_uniforms uniforms, IMTLTexture picture)
        => view.Surface.Match(
            Left: distance => Fault.Unless((float)distance.Meters is > 0f and < float.PositiveInfinity, ImagingReason.Range, distance)
                .Map(_ => (Depth: picture, Grid: new imaging_present_projected_uniforms { columns = 1, rows = 1, sheet_depth = (float)distance.Meters })),
            Right: static scene => Fault.Unless(scene.Columns > 0 && scene.Rows > 0 && (long)scene.Columns * scene.Rows <= uint.MaxValue / 6 && (float)scene.Jump.Meters >= 0f,
                    ImagingReason.Range, (scene.Columns, scene.Rows, scene.Jump))
                .Map(_ => (scene.Depth, Grid: new imaging_present_projected_uniforms {
                    columns = (uint)scene.Columns, rows = (uint)scene.Rows, silhouette_threshold = (float)scene.Jump.Meters, worn = true.Flag,
                })))
            .Map(placed => (Programs[ShaderFunction.ImagingPresentProjectedVertex].Entry, 6 * (nuint)placed.Grid.columns * placed.Grid.rows, Some(placed.Depth), Record.Of(MTLRenderStages.Vertex, 0, placed.Grid with {
                presentation = uniforms,
                world_to_clip = view.WorldToClip,
                camera = view.Camera.Parameters(),
            })));

    // --- [COLORS]

    private static Option<shading_color_pixel> Encoding(PixelContent content, MTLPixelFormat format) {
        ColorEncoding color = content.Encoding.IfNone(ColorEncoding.LinearSrgb);
        bool hardware = NativeMethods.imaging_pixel_format_layout((ulong)format, 0UL).srgb != default;
        bool stored = (color.Transfer is Transfer.Linear || color.Transfer == Transfer.Gamma.Srgb)
            && (color.Gamut == Gamut.StandardRgb || color.Gamut == Gamut.DisplayP3 || color.Gamut == Gamut.Rec2020);
        return content is PixelContent.Colors && stored
            ? Some(new shading_color_pixel { encoding = hardware ? color.Stored with { transfer = shading_color_transfer.linear } : color.Stored, alpha = content.Code() })
            : None;
    }

    private static float Headroom(PixelContent content) => content is PixelContent.Colors colors ? colors.Headroom : 1f;

    internal static Fin<Option<imaging_present_color>> Converted(Option<(PixelContent Source, PixelContent Destination)> color, MTLPixelFormat source, MTLPixelFormat destination)
        => color.Filter(static pair => pair.Source is PixelContent.Colors || pair.Destination is PixelContent.Colors).Match(
            Some: mapping => (from input in Encoding(mapping.Source, source)
                              from output in Encoding(mapping.Destination, destination)
                              let peaks = (Source: Headroom(mapping.Source), Destination: Headroom(mapping.Destination))
                              let compress = peaks.Source > peaks.Destination
                              select !compress && input.encoding.primaries == output.encoding.primaries
                                  && input.encoding.transfer is shading_color_transfer.linear && output.encoding.transfer is shading_color_transfer.linear
                                  && input.alpha is shading_color_alpha.premultiplied && output.alpha is shading_color_alpha.premultiplied
                                  ? Option<imaging_present_color>.None
                                  : Some(new imaging_present_color {
                                      source = input, destination = output,
                                      source_peak = peaks.Source, destination_peak = compress ? peaks.Destination : 0f,
                                      levels = destination switch {
                                          MTLPixelFormat.RGBA8Unorm or MTLPixelFormat.BGRA8Unorm => byte.MaxValue,
                                          MTLPixelFormat.RGB10A2Unorm or MTLPixelFormat.BGR10A2Unorm => (1 << 10) - 1,
                                          _ => 0f,
                                      },
                                  })).ToFin(Fault.Of(ImagingReason.Unsupported, mapping)),
            None: static () => Option<imaging_present_color>.None);

    // --- [METAL_4]

    private Fin<Unit> Encoded(IMTL4RenderCommandEncoder encoder, IMTL4CommandBuffer commands, Drawing drawing) {
        Seq<int> offsets = drawing.Records.Scan(0, static (offset, record) => offset + (record.Bytes.Length + RecordAlignment - 1) / RecordAlignment * RecordAlignment).Strict();
        byte[] packed = new byte[offsets[^1]];
        drawing.Records.Zip(offsets).Iter(row => row.First.Bytes.CopyTo(packed.AsMemory(row.Second)));
        return from values in _textures.Leased(packed).Map(drawing.Hold)
               from tables in drawing.Records.Map(static record => record.Stage).Distinct().TraverseM(stage => Table(stage, values.Buffer)).As()
               from resident in Resident([values.Buffer, .. drawing.Textures.Map(static row => row.Texture)])
               select Drawn(resident, tables);

        Fin<(MTLRenderStages Stage, IMTL4ArgumentTable Table)> Table(MTLRenderStages stage, IMTLBuffer values) {
            Seq<(Record First, int Second)> bound = drawing.Records.Zip(offsets).Filter(row => row.First.Stage == stage).Strict();
            using MTL4ArgumentTableDescriptor descriptor = new() { MaxBufferBindCount = bound.Fold((nuint)0, static (most, row) => nuint.Max(most, row.First.Slot + 1)), MaxTextureBindCount = 1 };
            return PipelineCache.Refused(_textures.Device.CreateArgumentTable(descriptor, out NSError? error), error, stage).Map(drawing.Hold).Map(table => {
                bound.Iter(row => table.SetAddress(values.GpuAddress + (ulong)row.Second, row.First.Slot));
                drawing.Textures.Filter(row => row.Stage == stage).Iter(row => table.SetTexture(row.Texture.GpuResourceId, 0));
                return (stage, table);
            });
        }

        Fin<IMTLResidencySet> Resident(IMTLAllocation[] allocations) {
            using MTLResidencySetDescriptor descriptor = new() { InitialCapacity = (nuint)allocations.Length };
            return PipelineCache.Refused(_textures.Device.CreateResidencySet(descriptor, out NSError error), error, allocations.Length).Map(drawing.Hold).Map(resident => {
                resident.AddAllocations(allocations);
                resident.Commit();
                return resident;
            });
        }

        Unit Drawn(IMTLResidencySet resident, Seq<(MTLRenderStages Stage, IMTL4ArgumentTable Table)> tables) {
            commands.UseResidencySet(resident);
            encoder.SetRenderPipelineState(drawing.Pipeline.Value);
            encoder.SetDepthStencilState(drawing.Depth.Value);
            encoder.SetCullMode(MTLCullMode.None);
            tables.Iter(row => encoder.SetArgumentTable(row.Table, row.Stage));
            encoder.DrawPrimitives(MTLPrimitiveType.Triangle, 0, drawing.Vertices);
            return unit;
        }
    }
}
