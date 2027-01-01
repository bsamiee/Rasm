using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Contours {
    private const float MostSwell = 8f;

    private static Seq<FieldChain> Bare => [new(MemoryMarshal.AsBytes<imaging_contour_line>([default]).ToArray(), default, [])];

    internal static Fin<PlannedOperation> Stated(Outlines outlines, Picture input, PixelExtent size, Func<Picture, Fin<imaging_contour_mark>> identity) {
        Seq<ContourLine> lines = outlines.Lines.Filter(static line => !line.Sources.IsEmpty).Map(line => outlines.Window.Fold(line, (held, window) => Within(held, window.Extent, new Rectangle(window.Origin, new Size(size.Width, size.Height))))).Strict();
        return from deep in Fault.Unless(outlines.Depth.IsSome || lines.ForAll(static line => line.Taper.IsNone && line.World.IsNone), ImagingReason.Missing, nameof(outlines.Depth))
               from seen in Fault.Unless(outlines.Lens.IsSome || lines.ForAll(static line => line.World.IsNone), ImagingReason.Missing, nameof(outlines.Lens))
               from chains in lines.IsEmpty ? Bare : lines.Traverse(Followed).As()
               from marks in lines.IsEmpty
                   ? Seq((Mark: new imaging_contour_mark { limit = float.MaxValue }, Guide: input))
                   : lines.Bind(static line => line.Sources).Traverse(source => Marked(source.Marks, source.Guide).Map(mark => (Mark: mark, source.Guide))).As()
               select PlannedOperation.Of(nameof(Planners.imaging_contours_plan), pins => Sheet(outlines, size, lines, chains, marks.Map(static row => row.Mark), pins), imaging_contour_role.drawing, [
                   (imaging_contour_role.depth, outlines.Depth), (imaging_contour_role.under, outlines.Under),
                   .. (marks.Map(static row => row.Guide) + chains.Bind(static chain => chain.Pictures)).Map(static (picture, index) => (imaging_contour_role.guide + (uint)index, new PlannedSource(picture))),
               ]);

        Fin<imaging_contour_mark> Marked(ContourMarks marks, Picture guide)
            => marks switch {
                ContourMarks.Mask mask => new imaging_contour_mark { kind = imaging_contour_kind.mask, limit = mask.Level },
                ContourMarks.Identity => identity(guide),
                ContourMarks.Crease crease => new imaging_contour_mark { kind = imaging_contour_kind.crease, limit = (float)crease.Turn.Radians },
                ContourMarks.Silhouette silhouette => new imaging_contour_mark { kind = imaging_contour_kind.silhouette, limit = silhouette.Bend },
            };
    }

    private static ContourLine Within(ContourLine line, PixelExtent whole, Rectangle part)
        => line with {
            Width = line.Width.Within(whole, part),
            Shares = line.Shares.Map(share => share.Within(whole, part)),
            Alignment = line.Alignment.Within(whole, part),
            Wobble = line.Wobble.Within(whole, part),
            Breaks = line.Breaks.Within(whole, part),
        };

    private static float Widest(ContourLine line)
        => float.Max(line.Wobble.Magnitude, float.Min(MostSwell, line.Shares.Fold(line.Unevenness.IsSome ? MostSwell : 1f, static (held, share) => held * share.Magnitude)
            * line.Taper.Map(static held => held.Maximum).IfNone(1f)) * line.Width.Magnitude);

    private static unsafe imaging_contours Sheet(Outlines outlines, PixelExtent size, Seq<ContourLine> lines, Seq<FieldChain> chains, Seq<imaging_contour_mark> marks, PinnedMemory pins) {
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

    internal static imaging_contour_mark Identity(IMTLTexture guide)
        => new() {
            kind = (MTLDataType)NativeMethods.imaging_pixel_format_layout((ulong)guide.PixelFormat, (ulong)MTLBlitOption.None).sampled switch {
                MTLDataType.UInt => imaging_contour_kind.unsigned,
                MTLDataType.Int => imaging_contour_kind.signed,
                _ => imaging_contour_kind.fraction,
            },
        };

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
            .Lowered(MemoryMarshal.AsBytes([stated]).ToArray());
    }

    private static FieldGraph Widened(ContourLine line, imaging_contour_line stated) {
        Seq<Field> shares = [
            .. (line.Width with { Value = 1f }).Cons(line.Shares).Choose(static share => share.Followed),
            .. line.Taper.Map(static held => held.Field).ToSeq(),
            .. line.Unevenness.Filter(static held => held.Share > 0f).Map(static held => (Field.Of(held.Noise.Field(1f, held.Seed)) * held.Share + 1f).Through((0f, 0f), (MostSwell, MostSwell))).ToSeq(),
        ];
        return shares switch {
            [] => new(),
            [var only] => Following(only),
            _ => Following(shares.Tail.Fold(shares[0], static (held, share) => held * share).Through((0f, 0f), (MostSwell, MostSwell))),
        };

        FieldGraph Following(Field share)
            => new() {
                Controls = Seq((Whole: stated.width, Control: FieldPart.Following.Of(static (ref imaging_contour_line held) => ref held.width, share * stated.width)),
                    (Whole: stated.meters, Control: FieldPart.Following.Of(static (ref imaging_contour_line held) => ref held.meters, share * stated.meters))).Filter(static row => row.Whole > 0f).Map(static row => row.Control).Strict(),
            };
    }
}
