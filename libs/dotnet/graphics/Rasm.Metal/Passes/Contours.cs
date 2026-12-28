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

    private static readonly Seq<field_knot> s_whole = [new(), new() { at = MostSwell, value = new Vector4(MostSwell) }];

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
        FieldGraph<Picture> graph = Seq(
                (Number: line.Alignment, Name: nameof(imaging_contour_line.alignment)), (line.Wobble, nameof(imaging_contour_line.wobble)), (line.Breaks, nameof(imaging_contour_line.breaks)))
            .Filter(static row => row.Number.IsVarying).Fold(width is 0f ? new FieldGraph<Picture>() : Widened(line, stated), static (held, row) => held with {
                Fields = held.Fields.Add(FieldNode<Picture>.Over(row.Number.Coverage)),
                Followers = held.Followers.Add(FieldFollower.Of<imaging_contour_line>((uint)held.Fields.Count + 1u, row.Name, knots: Points(row.Number))),
            });
        ReadOnlyMemory<byte> record = MemoryMarshal.AsBytes<imaging_contour_line>([stated]).ToArray();
        return graph.Fields.IsEmpty ? new FieldChain<Picture>(record, default, []) : graph.Lowered(record);
    }

    [Description("Fields both widths of a line follow: its picture, further shares, the depth of the mark and noise along the line, multiplied where there are several")]
    private static FieldGraph<Picture> Widened(ContourLine line, imaging_contour_line stated) {
        Seq<(Func<uint, Seq<FieldNode<Picture>>> Fields, Seq<field_knot> Knots)> shares = [
            .. (line.Width with { Value = 1f }).Cons(line.Shares).Filter(static share => share.IsVarying).Map(static share => (Read(share), Points(share))),
            .. Some(line.Taper).Filter(static taper => !taper.IsEmpty).Map(static taper => (Ahead(taper[^1].Depth),
                taper.Map(static place => new field_knot { at = (float)place.Depth.Meters, value = new Vector4(place.Share) }).Strict())).ToSeq(),
            .. line.Unevenness.Filter(static held => held.Share > 0f).Map(static held => (Swelling(held.Noise.Field(1f, held.Seed), held.Share), s_whole)).ToSeq(),
        ];
        return shares switch {
            [] => new(),
            [var only] => Following(only.Fields(0u), only.Knots),
            _ => Following(shares.Fold(Seq<FieldNode<Picture>>(), static (held, share) => {
                Seq<FieldNode<Picture>> read = held + share.Fields((uint)held.Count);
                Seq<FieldNode<Picture>> answered = read.Add(FieldNode<Picture>.Of(field_kind.value, new field_value()) with {
                    Followers = [FieldFollower.Of<field_value>((uint)read.Count, nameof(field_value.value), knots: share.Knots)],
                });
                return held.IsEmpty ? answered : answered.Add(Selections.Combined(field_operation.product, (uint)held.Count, (uint)answered.Count));
            }), s_whole),
        };

        FieldGraph<Picture> Following(Seq<FieldNode<Picture>> fields, Seq<field_knot> knots)
            => new(fields) {
                Followers = Seq((Name: nameof(imaging_contour_line.width), Whole: stated.width), (nameof(imaging_contour_line.meters), stated.meters)).Filter(static row => row.Whole > 0f)
                    .Map(row => FieldFollower.Of<imaging_contour_line>((uint)fields.Count, row.Name, knots: knots.Map(knot => knot with { value = row.Whole * knot.value }).Strict())),
            };

        static Func<uint, Seq<FieldNode<Picture>>> Read(VaryingNumber share) => _ => [FieldNode<Picture>.Over(share.Coverage)];

        static Func<uint, Seq<FieldNode<Picture>>> Ahead(UnitsNet.Length farthest)
            => first => [
                FieldNode<Picture>.Of(field_kind.ramp, new field_ramp { past = field_repeat.continued, end = Vector3.UnitZ }),
                Selections.Combined(field_operation.least, first + 1u, other: (float)farthest.Meters),
            ];

        static Func<uint, Seq<FieldNode<Picture>>> Swelling(field_noise noise, float share)
            => first => [
                FieldNode<Picture>.Of(field_kind.noise, noise), Selections.Combined(field_operation.product, first + 1u, other: share),
                Selections.Combined(field_operation.sum, first + 2u, other: 1f),
            ];
    }

    [Description("Answer of a number between its least where the picture is 0 and its whole where the picture is 1")]
    private static Seq<field_knot> Points(VaryingNumber number)
        => [new() { value = new Vector4(number.Value * number.Least) }, new() { at = 1f, value = new Vector4(number.Value) }];
}
