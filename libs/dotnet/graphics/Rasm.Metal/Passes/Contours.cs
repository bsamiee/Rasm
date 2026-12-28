using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Contours {
    [Description("Most a line swells, in widths of its own")]
    private const float MostSwell = 8f;

    internal static Fin<PlannedOperation> Stated(ImageFilter.Outlines outlines, Picture input, PixelExtent size, Func<Picture, Fin<IMTLTexture>> textures) {
        Seq<ContourLine> lines = outlines.Lines.Filter(static line => !line.Sources.IsEmpty).Map(line => outlines.Window.Fold(line, (held, window) => Within(held, window.Extent, new Rectangle(window.Origin, new Size(size.Width, size.Height))))).Strict();
        return from deep in Fault.Unless(outlines.Depth.IsSome || lines.ForAll(static line => line.Taper.IsEmpty && line.World.IsNone), ImagingReason.Missing, nameof(outlines.Depth))
               from seen in Fault.Unless(outlines.Lens.IsSome || lines.ForAll(static line => line.World.IsNone), ImagingReason.Missing, nameof(outlines.Lens))
               from chains in lines.IsEmpty ? Bare : lines.Traverse(Followed).As()
               from marks in lines.IsEmpty
                   ? Seq((Mark: new imaging_contour_mark { limit = float.MaxValue }, Guide: input))
                   : lines.Bind(static line => line.Sources).Traverse(source => (source.Marks is ContourMarks.Identity ? textures(source.Guide).Map(static guide => guide.PixelFormat) : default(MTLPixelFormat))
                       .Map(format => (Mark: Marked(source.Marks, format), source.Guide))).As()
               select PlannedOperation.Of(nameof(Planners.imaging_contours_plan), pins => Sheet(outlines, size, lines, chains, marks.Map(static row => row.Mark), pins), imaging_contour_role.drawing, [
                   (imaging_contour_role.depth, outlines.Depth), (imaging_contour_role.under, outlines.Under),
                   .. (marks.Map(static row => row.Guide) + chains.Bind(static chain => chain.Pictures)).Map(static (picture, index) => (imaging_contour_role.guide + (uint)index, new PlannedSource(picture))),
               ]);
    }

    [Description("How far the lines of a sheet read around a pixel. What their guides hold does not change it")]
    internal static Fin<EffectReach> Reach(ImageFilter.Outlines outlines, PixelExtent whole)
        => Stated(outlines with { Lines = outlines.Lines.Map(static line => line with { Sources = line.Sources.Map(static source => (source.Marks is ContourMarks.Identity ? new ContourMarks.Mask(0.5f) : source.Marks, source.Guide)) }) },
            new Picture.Frame(), whole, static guide => Fault.Of(ImagingReason.Unsupported, guide.GetType())).Bind(operation => operation.Reach(whole, outlines.GetType()));

    [Description("A line whose numbers follow pictures of a part, which lie in the whole")]
    private static ContourLine Within(ContourLine line, PixelExtent whole, Rectangle part)
        => line with {
            Width = line.Width.Within(whole, part),
            Shares = line.Shares.Map(share => share.Within(whole, part)),
            Alignment = line.Alignment.Within(whole, part),
            Wobble = line.Wobble.Within(whole, part),
            Breaks = line.Breaks.Within(whole, part),
        };

    [Description("Most pixels a line that follows fields is wide or strays, which bounds what a part of a picture reads")]
    private static float Widest(ContourLine line)
        => float.Max(line.Wobble.Magnitude, float.Min(MostSwell, line.Shares.Fold(line.Unevenness.IsSome ? MostSwell : 1f, static (held, share) => held * share.Magnitude)
            * line.Taper.Map(static place => place.Share).Max(line.Taper.IsEmpty ? 1f : 0f)) * line.Width.Magnitude);

    private static unsafe imaging_contours Sheet(ImageFilter.Outlines outlines, PixelExtent size, Seq<ContourLine> lines, Seq<FieldChain> chains, Seq<imaging_contour_mark> marks, PinnedMemory pins) {
        PixelExtent whole = outlines.Window.Map(static held => held.Extent).IfNone(size);
        imaging_contour_stroke[] strokes = [.. chains.Map((chain, index) => new imaging_contour_stroke {
            line = MemoryMarshal.Read<imaging_contour_line>(chain.Record.Span), marks = (uint)lines.At(index).Map(static line => line.Sources.Count).IfNone(1), fields = pins.Of(chain.Bytes),
        })];
        return new() {
            strokes = pins.Of<imaging_contour_stroke>(strokes), stroke_count = (nuint)strokes.Length, marks = pins.Of<imaging_contour_mark>(marks.ToArray()), mark_count = (nuint)marks.Count,
            sheet = new imaging_contour_sheet {
                lens = outlines.Lens.Map(static lens => lens.Parameters()).IfNone(default(shading_camera_lens)),
                canvas = new imaging_canvas { extent = whole.Point(Vector2.One) / whole.ShortSide }, paper = Associated(outlines.Paper), kept = outlines.Kept,
                widest = lines.Map(Widest).Max(0f), origin = outlines.Window.Corner, whole = outlines.Window.Size,
            },
        };
    }

    private static Vector4 Associated(Vector4 light) => new(light.AsVector3() * light.W, light.W);

    // --- [MARKS]

    private static imaging_contour_mark Marked(ContourMarks marks, MTLPixelFormat format)
        => marks switch {
            ContourMarks.Mask mask => new() { kind = imaging_contour_kind.mask, limit = mask.Level },
            ContourMarks.Identity => new() { kind = Numbered(format) },
            ContourMarks.Crease crease => new() { kind = imaging_contour_kind.crease, limit = (float)crease.Turn.Radians },
            ContourMarks.Silhouette silhouette => new() { kind = imaging_contour_kind.silhouette, limit = silhouette.Bend },
        };

    private static imaging_contour_kind Numbered(MTLPixelFormat format)
        => format switch {
            MTLPixelFormat.R8Uint or MTLPixelFormat.R16Uint or MTLPixelFormat.R32Uint or MTLPixelFormat.RG8Uint or MTLPixelFormat.RG16Uint or MTLPixelFormat.RG32Uint
                or MTLPixelFormat.RGBA8Uint or MTLPixelFormat.RGB10A2Uint or MTLPixelFormat.RGBA16Uint or MTLPixelFormat.RGBA32Uint => imaging_contour_kind.unsigned,
            MTLPixelFormat.R8Sint or MTLPixelFormat.R16Sint or MTLPixelFormat.R32Sint or MTLPixelFormat.RG8Sint or MTLPixelFormat.RG16Sint or MTLPixelFormat.RG32Sint
                or MTLPixelFormat.RGBA8Sint or MTLPixelFormat.RGBA16Sint or MTLPixelFormat.RGBA32Sint => imaging_contour_kind.signed,
            _ => imaging_contour_kind.fraction,
        };

    // --- [LINES]

    [Description("A line nothing follows, for a sheet that shows its paper alone")]
    private static Seq<FieldChain> Bare => [new(MemoryMarshal.AsBytes<imaging_contour_line>([default]).ToArray(), default, [])];

    [Description("The record of a line, with the chain its numbers follow")]
    private static Fin<FieldChain> Followed(ContourLine line) {
        float width = line.World.Exists(static across => across == UnitsNet.Length.Zero) ? 0f
            : line.Shares.Filter(static share => !share.IsVarying).Fold(line.Width.Value, static (held, share) => held * share.Value);
        imaging_contour_line stated = new() {
            color = Associated(line.Color), width = width, meters = (float)line.World.Map(static across => across.Meters).IfNone(0d), alignment = line.Alignment.Value,
            wobble = line.Wobble.Value, breaks = line.Breaks.Value, spacing = line.Spacing, seed = line.Seed,
        };
        return (width is 0f ? new FieldGraph() : Widened(line, stated))
            .Following(line.Alignment, static (ref imaging_contour_line held) => ref held.alignment)
            .Following(line.Wobble, static (ref imaging_contour_line held) => ref held.wobble)
            .Following(line.Breaks, static (ref imaging_contour_line held) => ref held.breaks)
            .Lowered(MemoryMarshal.AsBytes<imaging_contour_line>([stated]).ToArray());
    }

    [Description("Fields both widths of a line follow: its picture, further shares, the depth of the mark and noise along the line, multiplied where there are several")]
    private static FieldGraph Widened(ContourLine line, imaging_contour_line stated) {
        Seq<Field> shares = [
            .. (line.Width with { Value = 1f }).Cons(line.Shares).Choose(static share => share.Followed),
            .. Some(line.Taper).Filter(static taper => !taper.IsEmpty).Map(static taper => Field.Min(Field.Of(new field_ramp { past = field_repeat.continued, end = Vector3.UnitZ }), (float)taper[^1].Depth.Meters)
                .Through([.. taper.Map(static place => ((float)place.Depth.Meters, place.Share))])).ToSeq(),
            .. line.Unevenness.Filter(static held => held.Share > 0f).Map(static held => (Field.Of(held.Noise.Field(1f, held.Seed)) * held.Share + 1f).Through((0f, 0f), (MostSwell, MostSwell))).ToSeq(),
        ];
        return shares switch {
            [] => new(),
            [var only] => Following(only),
            _ => Following(shares.Tail.Fold(shares[0], static (held, share) => held * share).Through((0f, 0f), (MostSwell, MostSwell))),
        };

        FieldGraph Following(Field share)
            => new() {
                Controls = Seq((Whole: stated.width, Control: FieldControl.Of(static (ref imaging_contour_line held) => ref held.width, share * stated.width)),
                    (Whole: stated.meters, Control: FieldControl.Of(static (ref imaging_contour_line held) => ref held.meters, share * stated.meters))).Filter(static row => row.Whole > 0f).Map(static row => row.Control).Strict(),
            };
    }
}
