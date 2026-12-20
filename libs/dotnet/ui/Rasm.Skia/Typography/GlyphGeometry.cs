using System.Runtime.InteropServices;
using SkiaSharp;

namespace Rasm.Skia.Typography;

internal static class GlyphGeometry {

    // --- [OUTLINES]

    internal static SKRect Bounds(Seq<(Typeset.Run Run, SKPoint Origin)> glyphs)
        => glyphs.AsEnumerable().SelectMany(static held => {
            using SKFont font = TextRuns.FontAt(held.Run.Typeface, held.Run.FontSize);
            SKRect[] bounds = new SKRect[held.Run.Glyphs.Length];
            font.GetGlyphWidths(held.Run.Glyphs.Span, [], bounds);
            return bounds.Zip(MemoryMarshal.ToEnumerable(held.Run.Positions))
                .Where(static glyph => !glyph.First.IsEmpty)
                .Select(glyph => SKRect.Create(glyph.First.Location + glyph.Second + held.Origin, glyph.First.Size));
        })
            .DefaultIfEmpty(SKRect.Empty)
            .Aggregate(SKRect.Union);

    internal static SKPath Outline(Typeset set) {
        using SKPathBuilder builder = new();
        set.Glyphs.Iter(held => {
            (Typeset.Run run, SKPoint origin) = held;
            using SKFont font = TextRuns.FontAt(run.Typeface, run.FontSize);
            using SKPath glyphs = font.GetTextPath(MemoryMarshal.AsBytes(run.Glyphs.Span), SKTextEncoding.GlyphId, run.Positions.Span);
            builder.AddPath(glyphs, origin.X, origin.Y);
        });
        return builder.Detach();
    }

    internal static Option<SKTextBlob> Along(Typeset set, SKPath path, float offset) {
        using SKTextBlobBuilder builder = new();
        using SKPathMeasure measure = new(path);
        float length = measure.Length;
        set.PathRuns.Iter(held => {
            (ushort Glyph, SKRotationScaleMatrix Transform)[] placed = [.. toSeq(
                MemoryMarshal.ToEnumerable(held.Run.Glyphs).Zip(held.Offsets, MemoryMarshal.ToEnumerable(held.Run.Advances))
                    .Select(static glyph => (Glyph: glyph.First, At: glyph.Second, Half: glyph.Third / 2f)))
                .Choose(at => offset + at.At.X + at.Half is var center && center >= 0f && center < length
                    && measure.GetPositionAndTangent(center, out SKPoint point, out SKPoint tangent)
                    ? Some((at.Glyph, new SKRotationScaleMatrix(tangent.X, tangent.Y,
                        point.X - tangent.X * at.Half - tangent.Y * at.At.Y, point.Y - tangent.Y * at.Half + tangent.X * at.At.Y)))
                    : None)];
            _ = when(placed.Length > 0, IO.lift(() => {
                using SKFont font = TextRuns.FontAt(held.Run.Typeface, held.Run.FontSize);
                builder.AddRotationScaleRun(System.Array.ConvertAll(placed, static glyph => glyph.Glyph),
                    font, System.Array.ConvertAll(placed, static glyph => glyph.Transform));
            })).As().Run();
        });
        return Optional(builder.Build());
    }

    internal static Seq<(Typeset.Run Run, SKPoint[] Offsets, float Outset)> PathRuns(Seq<(Typeset.Run Run, SKPoint Origin)> glyphs, Seq<Typeset.Line> lines) {
        float baseline = lines.Head.Map(static line => line.Y + line.Metrics.Baseline).IfNone(0f);
        return glyphs.Map(held => {
            (Typeset.Run run, SKPoint origin) = held;
            SKPoint[] offsets = [.. MemoryMarshal.ToEnumerable(run.Positions).Select(at => new SKPoint(at.X + origin.X, at.Y + origin.Y - baseline))];
            float outset = MemoryMarshal.ToEnumerable(run.Advances).Zip(offsets, (advance, at) => float.Hypot(
                float.Max(float.Abs(run.Metrics.XMin - advance / 2f), float.Abs(run.Metrics.XMax - advance / 2f)),
                float.Max(float.Abs(run.Metrics.Top + at.Y), float.Abs(run.Metrics.Bottom + at.Y)))).Max();
            return (run, offsets, outset);
        }).Strict();
    }

    internal static Seq<(Typeset.Run Run, SKPoint Origin)> GlyphRuns(Seq<Typeset.Line> lines)
        => lines.Bind(line => line.Runs
            .Filter(static held => held.Run.Kind is not RunKind.TrailingWhitespace && held.Run.Glyphs.Length > 0)
            .Map(held => (held.Run, new SKPoint(held.X - held.Run.Origin, line.Y + line.Metrics.Baseline))));
}
