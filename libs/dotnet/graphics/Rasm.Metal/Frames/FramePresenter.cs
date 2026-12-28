using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using BitFaster.Caching;
using Foundation;
using Metal;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A render pass its owner has open")]
public readonly union RenderEncoder(IMTLRenderCommandEncoder, IMTL4RenderCommandEncoder);

[Description("Attachments of a render pass. A picture goes into the first color, and the others keep what they hold")]
public sealed record PassAttachments(
    Seq<MTLPixelFormat> Colors, MTLPixelFormat Depth = MTLPixelFormat.Invalid, MTLPixelFormat Stencil = MTLPixelFormat.Invalid, nuint Samples = 1) {
    private const int MostColors = 8;

    public static PassAttachments Of(MTLRenderPassDescriptor pass) => Of(pass.ColorAttachments, pass.DepthAttachment?.Texture, pass.StencilAttachment?.Texture);

    public static PassAttachments Of(MTL4RenderPassDescriptor pass) => Of(pass.ColorAttachments, pass.DepthAttachment?.Texture, pass.StencilAttachment?.Texture);

    private static PassAttachments Of(MTLRenderPassColorAttachmentDescriptorArray colors, IMTLTexture? depth, IMTLTexture? stencil) {
        Seq<Option<IMTLTexture>> drawn = toSeq(Range(0, MostColors)).Map(slot => Optional(colors[slot].Texture)).Strict();
        return new(drawn.Map(static color => color.Map(static texture => texture.PixelFormat).IfNone(MTLPixelFormat.Invalid)).Strict(),
            depth?.PixelFormat ?? MTLPixelFormat.Invalid, stencil?.PixelFormat ?? MTLPixelFormat.Invalid,
            (drawn.Somes() + Seq(Optional(depth), Optional(stencil)).Somes()).Head.Map(static texture => texture.SampleCount).IfNone(1));
    }
}

[Description("Camera a picture was taken with, and how the pass sees the world it stood in, with positions in meters")]
public sealed record PictureView(Matrix4x4 WorldToClip, Camera Camera) {
    [Description("Planes in clip coordinates, each hiding what lies on its positive side")]
    public ReadOnlyMemory<Vector4> Sections { get; init; }

    [Description("Which depths show the picture before what the pass has drawn, such as greater or equal where near is 1")]
    public MTLCompareFunction DepthCompare { get; init; } = MTLCompareFunction.LessEqual;

    [Description("Whether the picture hides what the pass draws behind it later")]
    public bool WritesDepth { get; init; }
}

public closed record PicturePlace {
    [Description("Over the whole target")]
    public sealed record Whole : PicturePlace;

    [Description("Between its first and last corner in clip coordinates")]
    public sealed record Sheet(Vector2 First, Vector2 Last) : PicturePlace;

    [Description("Upright across the view of its camera, this far before it")]
    public sealed record Standing(PictureView View, UnitsNet.Length Distance) : PicturePlace;

    [Description("Worn by the scene whose distance from the camera a texture holds in meters. A cell of the grid stays open where its corners lie further apart than the jump")]
    public sealed record Worn(PictureView View, IMTLTexture Depth, int Columns, int Rows, UnitsNet.Length Jump) : PicturePlace;
}

public sealed record PresentedPicture(IMTLTexture Texture, PicturePlace Place) {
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
    public Option<(ColorMetadata Source, ColorMetadata Destination)> Color { get; init; }

    [Description("Frames shown so far, which moves the dither of a target that stores codes")]
    public uint Frame { get; init; }
}

// --- [PRESENTER] -----------------------------------------------------------------------

public sealed class FramePresenter {
    private const int RecordAlignment = 16;

    private readonly record struct Record(MTLRenderStages Stage, nuint Slot, ReadOnlyMemory<byte> Bytes);

    private sealed record Drawing(string Vertex, nuint Vertices, Present_uniforms Uniforms) {
        internal Option<Record> Placed { get; init; }
        internal Option<IMTLTexture> Depth { get; init; }
        internal Option<PictureView> View { get; init; }

        internal ReadOnlyMemory<Vector4> Sections => View.Map(static view => view.Sections).IfNone(ReadOnlyMemory<Vector4>.Empty);

        internal Seq<Record> Records
            => (Placed.ToSeq() + Seq(new Record(MTLRenderStages.Fragment, 0, KernelRecord.Of(Uniforms with { sections = (uint)Sections.Length }).Bytes))
                + (Sections.IsEmpty ? [] : Seq(new Record(MTLRenderStages.Fragment, 1, MemoryMarshal.AsBytes(Sections.Span).ToArray())))).Strict();

        internal Seq<(MTLRenderStages Stage, IMTLTexture Texture)> Textures(IMTLTexture source)
            => Depth.ToSeq().Map(static depth => (Stage: MTLRenderStages.Vertex, Texture: depth)).Add((MTLRenderStages.Fragment, source)).Strict();
    }

    private readonly PipelineCache _pipelines;
    private readonly TexturePool _textures;

    internal FramePresenter(PipelineCache pipelines, TexturePool textures) => (_pipelines, _textures) = (pipelines, textures);

    [Description("Draws a picture into an open pass, and changes the pipeline, depth and cull state of the pass. Commands of Metal 4 need what this returns until they end")]
    public Fin<FrameResources> Draw(RenderEncoder encoder, PassAttachments pass, PresentedPicture picture)
        => from color in Converted(picture.Color, picture.Texture.PixelFormat, pass.Colors.Head.IfNone(MTLPixelFormat.Invalid))
           from drawing in Placed(picture, Stated(picture, color))
           from bounded in Fault.Unless(drawing.Sections.Length <= InternalMetalTypes.present_most_sections, ImagingReason.Range, drawing.Sections.Length)
           from readable in Fault.Unless(encoder switch {
               IMTLRenderCommandEncoder metal3 => metal3.Device.Handle == _textures.Device.Handle,
               IMTL4RenderCommandEncoder metal4 => metal4.CommandBuffer?.Device.Handle == _textures.Device.Handle,
           } && drawing.Textures(picture.Texture).ForAll(row => row.Texture.Supports(_textures.Device, MTLTextureUsage.ShaderRead)),
               ImagingReason.Unsupported, (picture.Texture.PixelFormat, picture.Texture.Usage))
           let tested = drawing.View.Filter(_ => pass.Depth is not MTLPixelFormat.Invalid)
           from depth in _pipelines.DepthTest(tested.Map(static view => view.DepthCompare).IfNone(MTLCompareFunction.Always), tested.Exists(static view => view.WritesDepth))
           from pipeline in _pipelines.Presenting(new PresentKey(pass, drawing.Vertex, drawing.Sections.IsEmpty ? "present_fragment" : "present_sectioned_fragment",
               color.Map(static mapping => mapping.destination.alpha), picture.Blends, encoder is IMTL4RenderCommandEncoder)).MapFail(error => fun(depth.Dispose)().Return(error))
           from drawn in encoder switch {
               IMTLRenderCommandEncoder metal3 => Encoded(metal3, drawing, picture.Texture, pipeline, depth),
               IMTL4RenderCommandEncoder metal4 => Encoded(metal4, drawing, picture.Texture, pipeline, depth),
           }
           select drawn;

    // --- [PLACES]

    private Present_uniforms Stated(PresentedPicture picture, Option<Present_color> color)
        => new() {
            opacity = picture.Opacity,
            flipped = picture.BottomUp.Flag,
            software_linear = (!_textures.Device.Supports32BitFloatFiltering
                && picture.Texture.PixelFormat is MTLPixelFormat.R32Float or MTLPixelFormat.RG32Float or MTLPixelFormat.RGBA32Float).Flag,
            half_plane = picture.Edge.Map(static edge => new Present_half_plane { start = edge.From.Vector, end = edge.To.Vector }).IfNone(default(Present_half_plane)),
            clip = picture.Crop.Map(static area => new Vector4(area.Low.Vector, (float)area.High.X, (float)area.High.Y)).IfNone(new Vector4(0f, 0f, 1f, 1f)),
            color = color.Map(mapping => mapping with { frame = picture.Frame }).IfNone(default(Present_color)),
        };

    private static Fin<Drawing> Placed(PresentedPicture picture, Present_uniforms uniforms)
        => picture.Place switch {
            PicturePlace.Whole => new Drawing("present_vertex", 3, uniforms),
            PicturePlace.Sheet sheet => new Drawing("present_placed_vertex", 6, uniforms) {
                Placed = new Record(MTLRenderStages.Vertex, 1, KernelRecord.Of(new Vector4(sheet.First, sheet.Last.X, sheet.Last.Y)).Bytes),
            },
            PicturePlace.Standing { Distance: var distance } standing => Fault.Unless((float)distance.Meters is > 0f and < float.PositiveInfinity, ImagingReason.Range, distance)
                .Map(_ => Projected(standing.View, uniforms, new Present_projected_uniforms { columns = 1, rows = 1, sheet_depth = (float)distance.Meters }, picture.Texture)),
            PicturePlace.Worn { Columns: var columns, Rows: var rows, Jump: var jump } worn => Fault.Unless(
                    columns > 0 && rows > 0 && (long)columns * rows <= uint.MaxValue / 6 && (float)jump.Meters >= 0f, ImagingReason.Range, (columns, rows, jump))
                .Map(_ => Projected(worn.View, uniforms, new Present_projected_uniforms {
                    columns = (uint)columns, rows = (uint)rows, silhouette_threshold = (float)jump.Meters, worn = true.Flag,
                }, worn.Depth)),
        };

    private static Drawing Projected(PictureView view, Present_uniforms uniforms, Present_projected_uniforms grid, IMTLTexture depth)
        => new("present_projected_vertex", 6 * (nuint)grid.columns * grid.rows, uniforms) {
            Placed = new Record(MTLRenderStages.Vertex, 0, KernelRecord.Of(grid with {
                presentation = uniforms,
                world_to_clip = view.WorldToClip,
                camera = view.Camera.Parameters(),
            }).Bytes),
            Depth = Some(depth), View = view,
        };

    // --- [COLORS]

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

    // --- [ENCODING]

    private static Fin<FrameResources> Encoded(
        IMTLRenderCommandEncoder encoder, Drawing drawing, IMTLTexture source, Lifetime<IMTLRenderPipelineState> pipeline, Lifetime<IMTLDepthStencilState> depth) {
        using FrameResources states = new(pipeline, depth);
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
        drawing.Textures(source).Iter(row => (row.Stage is MTLRenderStages.Vertex ? encoder.SetVertexTexture : (Action<IMTLTexture, nuint>)encoder.SetFragmentTexture)(row.Texture, 0));
        encoder.DrawPrimitives(MTLPrimitiveType.Triangle, 0, drawing.Vertices);
        return new FrameResources();
    }

    private Fin<FrameResources> Encoded(
        IMTL4RenderCommandEncoder encoder, Drawing drawing, IMTLTexture source, Lifetime<IMTLRenderPipelineState> pipeline, Lifetime<IMTLDepthStencilState> depth) {
        Seq<Record> records = drawing.Records;
        Seq<int> offsets = records.Scan(0, static (offset, record) => offset + (record.Bytes.Length + RecordAlignment - 1) / RecordAlignment * RecordAlignment).Strict();
        Seq<(MTLRenderStages Stage, IMTLTexture Texture)> textures = drawing.Textures(source);
        byte[] packed = new byte[offsets[^1]];
        records.Zip(offsets).Iter(row => row.First.Bytes.CopyTo(packed.AsMemory(row.Second)));
        FrameResources states = new(pipeline, depth);
        return (from commands in Optional(encoder.CommandBuffer).ToFin(Fault.Of(MetalReason.Missing, nameof(IMTL4CommandEncoder.CommandBuffer)))
                from values in _textures.Leased<byte>(packed)
                from bound in (from tables in records.Map(static record => record.Stage).Distinct().Traverse(stage => Table(stage, values.Buffer)).As()
                               from resident in Resident([values.Buffer, .. textures.Map(static row => row.Texture)])
                               select Drawn(commands, new FrameResources([states, values, resident, .. tables.Map(static row => row.Table)]), resident, tables))
                    .MapFail(error => fun(values.Dispose)().Return(error))
                select bound).MapFail(error => fun(states.Dispose)().Return(error));

        Fin<(MTLRenderStages Stage, IMTL4ArgumentTable Table)> Table(MTLRenderStages stage, IMTLBuffer values) {
            Seq<(Record First, int Second)> bound = records.Zip(offsets).Filter(row => row.First.Stage == stage).Strict();
            using MTL4ArgumentTableDescriptor descriptor = new() { MaxBufferBindCount = bound.Fold((nuint)0, static (most, row) => nuint.Max(most, row.First.Slot + 1)), MaxTextureBindCount = 1 };
            return PipelineCache.Refused(_textures.Device.CreateArgumentTable(descriptor, out NSError? error), error, stage).Map(table => {
                bound.Iter(row => table.SetAddress(values.GpuAddress + (ulong)row.Second, row.First.Slot));
                textures.Filter(row => row.Stage == stage).Iter(row => table.SetTexture(row.Texture.GpuResourceId, 0));
                return (stage, table);
            });
        }

        FrameResources Drawn(IMTL4CommandBuffer commands, FrameResources held, IMTLResidencySet resident, Seq<(MTLRenderStages Stage, IMTL4ArgumentTable Table)> tables) {
            commands.UseResidencySet(resident);
            encoder.SetRenderPipelineState(pipeline.Value);
            encoder.SetDepthStencilState(depth.Value);
            encoder.SetCullMode(MTLCullMode.None);
            tables.Iter(row => encoder.SetArgumentTable(row.Table, row.Stage));
            encoder.DrawPrimitives(MTLPrimitiveType.Triangle, 0, drawing.Vertices);
            return held;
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
