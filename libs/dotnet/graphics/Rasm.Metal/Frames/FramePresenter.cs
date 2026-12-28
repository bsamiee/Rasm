using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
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

[Description("Attachments of a render pass, of Metal 3 unless it says otherwise. A picture goes into the first color, and the others keep what they hold")]
public sealed partial record PassAttachments(
    Seq<MTLPixelFormat> Colors, MTLPixelFormat Depth = MTLPixelFormat.Invalid, MTLPixelFormat Stencil = MTLPixelFormat.Invalid, nuint Samples = 1) {
    private const int MostColors = 8;

    public bool Metal4 { get; init; }

    public static PassAttachments Of(MTLRenderPassDescriptor pass) => Of(pass.ColorAttachments, pass.DepthAttachment?.Texture, pass.StencilAttachment?.Texture, pass.DefaultRasterSampleCount);

    public static PassAttachments Of(MTL4RenderPassDescriptor pass) => Of(pass.ColorAttachments, pass.DepthAttachment?.Texture, pass.StencilAttachment?.Texture, pass.DefaultRasterSampleCount) with { Metal4 = true };

    private static PassAttachments Of(MTLRenderPassColorAttachmentDescriptorArray colors, IMTLTexture? depth, IMTLTexture? stencil, nuint samples) {
        Seq<Option<IMTLTexture>> drawn = toSeq(Range(0, MostColors)).Map(slot => Optional(colors[slot].Texture)).Strict();
        return new(drawn.Map(static color => color.Map(static texture => texture.PixelFormat).IfNone(MTLPixelFormat.Invalid)).Strict(),
            depth?.PixelFormat ?? MTLPixelFormat.Invalid, stencil?.PixelFormat ?? MTLPixelFormat.Invalid,
            (drawn.Somes() + Seq(Optional(depth), Optional(stencil)).Somes()).Head.Map(static texture => SampleCount(texture.Handle, Selector.GetHandle("sampleCount"))).IfNone(samples));
    }

    [LibraryImport(Constants.ObjectiveCLibrary, EntryPoint = "objc_msgSend")]
    private static partial nuint SampleCount(nint texture, nint selector);
}

[Description("Camera a picture was taken with, and how the pass sees the world it stood in, with positions in meters. The picture stands upright this far before the camera, or is worn by the scene whose distances in meters a texture holds. A cell of its grid stays open where its corners lie further apart than the jump")]
public sealed record PictureView(Matrix4x4 WorldToClip, Camera Camera, Either<UnitsNet.Length, (IMTLTexture Depth, int Columns, int Rows, UnitsNet.Length Jump)> Surface) {
    [Description("Planes in clip coordinates, each hiding what lies on its positive side")]
    public ReadOnlyMemory<Vector4> Sections { get; init; }

    [Description("Which depths show the picture before what the pass has drawn, such as greater or equal where near is 1")]
    public MTLCompareFunction DepthCompare { get; init; } = MTLCompareFunction.LessEqual;

    [Description("Whether the picture hides what the pass draws behind it later")]
    public bool WritesDepth { get; init; }
}

[Description("A picture flat between its first and last corner in clip coordinates, or in the world of a camera")]
public sealed record PresentedPicture(IMTLTexture Texture, Either<(Vector2 First, Vector2 Last), PictureView> Place) {
    [Description("Corners that cover the whole target")]
    public static (Vector2 First, Vector2 Last) Whole => (new(-1f, 1f), new(1f, -1f));

    [Description("Part of the picture to show")]
    public Option<UnitRect> Crop { get; init; }

    [Description("Line across the picture that shows what lies to its left and hides the rest")]
    public Option<UnitLine> Edge { get; init; }

    public float Opacity { get; init; } = 1f;

    [Description("Whether the first row of the texture is the bottom of the picture")]
    public bool BottomUp { get; init; }

    [Description("Whether the picture blends over what the pass holds, by its alpha")]
    public bool Blends { get; init; } = true;

    [Description("Colors of the texture and of the target, where they differ")]
    public Option<(PixelContent Source, PixelContent Destination)> Color { get; init; }

    [Description("Frames shown so far, which moves the dither of a target that stores codes")]
    public uint Frame { get; init; }
}

// --- [PRESENTER] -----------------------------------------------------------------------

public sealed class FramePresenter {
    private const int RecordAlignment = 16;

    private readonly record struct Record(MTLRenderStages Stage, nuint Slot, ReadOnlyMemory<byte> Bytes) {
        internal static Record Of<T>(MTLRenderStages stage, nuint slot, params ReadOnlySpan<T> values) where T : unmanaged => new(stage, slot, MemoryMarshal.AsBytes(values).ToArray());
    }

    private sealed record Drawing(
        nuint Vertices, Seq<Record> Records, Seq<(MTLRenderStages Stage, IMTLTexture Texture)> Textures,
        Lifetime<IMTLRenderPipelineState> Pipeline, Lifetime<IMTLDepthStencilState> Depth) {
        internal Unit Released() => Seq<IDisposable>(Pipeline, Depth).Iter(static owner => owner.Dispose());
    }

    private readonly PipelineCache _pipelines;
    private readonly TexturePool _textures;

    internal FramePresenter(PipelineCache pipelines, TexturePool textures) => (_pipelines, _textures) = (pipelines, textures);

    [Description("Compiles what drawing this picture into such a pass takes, away from the calling thread. The first draw does it by itself, and waits for it")]
    public IO<Unit> Prepare(PassAttachments pass, PresentedPicture picture)
        => IO.liftAsync(environment => Task.Run(() => Prepared(_textures.Device, pass, picture), environment.Token)).Bind(static made => IO.lift(made.Map(static drawing => drawing.Released())));

    [Description("Draws a picture into an open pass, and changes the pipeline, depth and cull state of the pass")]
    public Fin<Unit> Draw(IMTLRenderCommandEncoder encoder, PassAttachments pass, PresentedPicture picture)
        => Prepared(encoder.Device, pass with { Metal4 = false }, picture).Map(drawing => {
            using Lifetime<IMTLRenderPipelineState> pipeline = drawing.Pipeline;
            using Lifetime<IMTLDepthStencilState> depth = drawing.Depth;
            encoder.SetRenderPipelineState(pipeline.Value);
            encoder.SetDepthStencilState(depth.Value);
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
        });

    [Description("Draws a picture into an open pass of Metal 4, and keeps what the pass reads until these commands end, as Metal 4 does not")]
    public Fin<Unit> Draw(IMTL4RenderCommandEncoder encoder, GpuCommands commands, PassAttachments pass, PresentedPicture picture)
        => from buffer in Optional(encoder.CommandBuffer).ToFin(Fault.Of(MetalReason.Missing, nameof(IMTL4CommandEncoder.CommandBuffer)))
           from drawing in Prepared(buffer.Device, pass with { Metal4 = true }, picture)
           from held in Encoded(encoder, buffer, drawing).MapFail(error => drawing.Released().Return(error))
           select held.Iter(owner => commands.Keep(owner));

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
               Left: static corners => (Vertex: KernelRecord.Kernel(ShaderFunction.ImagingPresentPlacedVertex).Entry, Vertices: (nuint)6, Depth: Option<IMTLTexture>.None,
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
               new ProgramKey(KernelRecord.Shaders, KernelRecord.Kernel(sections.IsEmpty ? ShaderFunction.ImagingPresentFragment : ShaderFunction.ImagingPresentSectionedFragment).Entry,
                   alpha.ToSeq().Map(static stated => (InternalMetalTypes.imaging_present_constant_alpha, (uint)stated)).Strict()),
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
            .Map(placed => (KernelRecord.Kernel(ShaderFunction.ImagingPresentProjectedVertex).Entry, 6 * (nuint)placed.Grid.columns * placed.Grid.rows, Some(placed.Depth), Record.Of(MTLRenderStages.Vertex, 0, placed.Grid with {
                presentation = uniforms,
                world_to_clip = view.WorldToClip,
                camera = view.Camera.Parameters(),
            })));

    // --- [COLORS]

    private static Option<shading_color_pixel> Encoding(PixelContent content, MTLPixelFormat format) {
        ColorEncoding color = content.Encoding.IfNone(ColorEncoding.LinearSrgb);
        bool hardware = format is MTLPixelFormat.BGRA8Unorm_sRGB or MTLPixelFormat.RGBA8Unorm_sRGB or MTLPixelFormat.RG8Unorm_sRGB
            or MTLPixelFormat.R8Unorm_sRGB or MTLPixelFormat.BGR10_XR_sRGB or MTLPixelFormat.BGRA10_XR_sRGB;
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

    private Fin<Seq<IDisposable>> Encoded(IMTL4RenderCommandEncoder encoder, IMTL4CommandBuffer commands, Drawing drawing) {
        Seq<int> offsets = drawing.Records.Scan(0, static (offset, record) => offset + (record.Bytes.Length + RecordAlignment - 1) / RecordAlignment * RecordAlignment).Strict();
        byte[] packed = new byte[offsets[^1]];
        drawing.Records.Zip(offsets).Iter(row => row.First.Bytes.CopyTo(packed.AsMemory(row.Second)));
        return _textures.Leased(packed).Bind(values =>
            (from tables in drawing.Records.Map(static record => record.Stage).Distinct().Traverse(stage => Table(stage, values.Buffer)).As()
             from resident in Resident([values.Buffer, .. drawing.Textures.Map(static row => row.Texture)])
             select Drawn(values, resident, tables)).MapFail(error => fun(values.Dispose)().Return(error)));

        Fin<(MTLRenderStages Stage, IMTL4ArgumentTable Table)> Table(MTLRenderStages stage, IMTLBuffer values) {
            Seq<(Record First, int Second)> bound = drawing.Records.Zip(offsets).Filter(row => row.First.Stage == stage).Strict();
            using MTL4ArgumentTableDescriptor descriptor = new() { MaxBufferBindCount = bound.Fold((nuint)0, static (most, row) => nuint.Max(most, row.First.Slot + 1)), MaxTextureBindCount = 1 };
            return PipelineCache.Refused(_textures.Device.CreateArgumentTable(descriptor, out NSError? error), error, stage).Map(table => {
                bound.Iter(row => table.SetAddress(values.GpuAddress + (ulong)row.Second, row.First.Slot));
                drawing.Textures.Filter(row => row.Stage == stage).Iter(row => table.SetTexture(row.Texture.GpuResourceId, 0));
                return (stage, table);
            });
        }

        Seq<IDisposable> Drawn(BufferLease values, IMTLResidencySet resident, Seq<(MTLRenderStages Stage, IMTL4ArgumentTable Table)> tables) {
            commands.UseResidencySet(resident);
            encoder.SetRenderPipelineState(drawing.Pipeline.Value);
            encoder.SetDepthStencilState(drawing.Depth.Value);
            encoder.SetCullMode(MTLCullMode.None);
            tables.Iter(row => encoder.SetArgumentTable(row.Table, row.Stage));
            encoder.DrawPrimitives(MTLPrimitiveType.Triangle, 0, drawing.Vertices);
            return [drawing.Pipeline, drawing.Depth, values, resident, .. tables.Map(static row => row.Table)];
        }
    }

    private Fin<IMTLResidencySet> Resident(IMTLAllocation[] allocations) {
        using MTLResidencySetDescriptor descriptor = new() { InitialCapacity = (nuint)allocations.Length };
        return PipelineCache.Refused(_textures.Device.CreateResidencySet(descriptor, out NSError error), error, allocations.Length).Map(resident => {
            resident.AddAllocations(allocations);
            resident.Commit();
            return resident;
        });
    }
}
