using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Contours {
    [Description("Most a line swells, in widths of its own")]
    private const float MostSwell = 8f;

    private static readonly FieldAnswer s_whole = FieldAnswer.Straight((0f, 0f), (MostSwell, MostSwell));

    internal static unsafe IO<Unit> Drawn(Target target, ImageFilter.Outlines outlines) {
        Seq<ContourLine> lines = outlines.Lines.Filter(static line => !line.Sources.IsEmpty).Strict();
        return from deep in IO.lift(Fault.Unless(outlines.Depth.IsSome || lines.ForAll(static line => line.Taper.IsEmpty && line.World.IsNone), ImagingReason.Missing, nameof(outlines.Depth)))
               from seen in IO.lift(Fault.Unless(outlines.Lens.IsSome || lines.ForAll(static line => line.World.IsNone), ImagingReason.Missing, nameof(outlines.Lens)))
               from chains in IO.lift(lines.IsEmpty ? Bare : lines.Traverse(Followed).As())
               from marks in lines.IsEmpty
                   ? IO.pure(Seq((Mark: new imaging_contour_mark { limit = float.MaxValue }, Guide: Some(target.Source.Texture))))
                   : lines.Bind(static line => line.Sources).MapM(source => target.Scope.Texture(source.Guide).Map(guide => (Mark: Marked(source.Marks, guide.PixelFormat), Guide: Some(guide))))
               from drawn in target.Scope.Record(nameof(Planners.imaging_contours_plan), pins => {
                   imaging_contour_stroke[] strokes = [.. chains.Map((chain, index) => new imaging_contour_stroke {
                       line = MemoryMarshal.Read<imaging_contour_line>(chain.Record.Span), marks = (uint)lines.At(index).Map(static line => line.Sources.Count).IfNone(1),
                       fields = chain.Bytes.IsEmpty ? null : pins.Of(chain.Bytes),
                   })];
                   return new imaging_contours {
                       strokes = pins.Of<imaging_contour_stroke>(strokes), stroke_count = (nuint)strokes.Length,
                       marks = pins.Of<imaging_contour_mark>(marks.Map(static row => row.Mark).ToArray()), mark_count = (nuint)marks.Count,
                       sheet = new imaging_contour_sheet {
                           lens = outlines.Lens.Map(static lens => lens.Parameters()).IfNone(default(shading_camera_lens)),
                           canvas = new imaging_canvas { extent = new Vector2(target.Extent.Width, target.Extent.Height) / target.Extent.ShortSide },
                           paper = Associated(outlines.Paper), kept = outlines.Kept,
                       },
                   };
               }, (imaging_contour_role.drawing, target.Destination), [
                   (imaging_contour_role.depth, outlines.Depth), (imaging_contour_role.under, outlines.Under),
                   .. (marks.Map(static row => new PlannedSource(row.Guide)) + chains.Bind(static chain => chain.Pictures).Map(static picture => new PlannedSource(picture)))
                       .Map(static (source, index) => (imaging_contour_role.guide + (uint)index, source)),
               ])
               select drawn;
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
    private static Seq<FieldChain<Picture>> Bare => [new(MemoryMarshal.AsBytes<imaging_contour_line>([default]).ToArray(), default, [])];

    [Description("The record of a line, with the chain its numbers follow")]
    private static Fin<FieldChain<Picture>> Followed(ContourLine line) {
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
        Seq<(Field Field, FieldAnswer Answer)> shares = [
            .. (line.Width with { Value = 1f }).Cons(line.Shares).Choose(static share => share.Followed),
            .. Some(line.Taper).Filter(static taper => !taper.IsEmpty).Map(static taper => (
                Field.Of(new field_ramp { past = field_repeat.continued, end = Vector3.UnitZ }).Combined(field_operation.least, (float)taper[^1].Depth.Meters),
                FieldAnswer.Straight([.. taper.Map(static place => ((float)place.Depth.Meters, place.Share))]))).ToSeq(),
            .. line.Unevenness.Filter(static held => held.Share > 0f).Map(static held => (Field.Of(held.Noise.Field(1f, held.Seed)) * held.Share + 1f, s_whole)).ToSeq(),
        ];
        return shares switch {
            [] => new(),
            [var only] => Following(only.Field, only.Answer),
            _ => Following(shares.Tail.Fold(shares[0].Field.Through(shares[0].Answer), static (held, share) => held * share.Field.Through(share.Answer)), s_whole),
        };

        FieldGraph Following(Field share, FieldAnswer answer)
            => new() {
                Controls = Seq((Whole: stated.width, Control: FieldControl.Of(static (ref imaging_contour_line held) => ref held.width, share)),
                        (Whole: stated.meters, Control: FieldControl.Of(static (ref imaging_contour_line held) => ref held.meters, share))).Filter(static row => row.Whole > 0f)
                    .Map(row => row.Control with { Answer = answer with { Knots = answer.Knots.Map(knot => knot with { value = row.Whole * knot.value }).Strict() } }).Strict(),
            };
    }
}
