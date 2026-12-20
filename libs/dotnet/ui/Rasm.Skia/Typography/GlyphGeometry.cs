using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using SkiaSharp;

namespace Rasm.Skia.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GlyphGeometry {
    internal static SKRect Bounds(Seq<(Typeset.Run Run, SKPoint Origin)> glyphs) {
        Span<SKRect> scratch = stackalloc SKRect[64];
        SKRect ink = SKRect.Empty;
        foreach ((Typeset.Run run, SKPoint origin) in glyphs) {
            int count = run.Glyphs.Length;
            using MemoryOwner<SKRect>? rented = count > scratch.Length ? MemoryOwner<SKRect>.Allocate(count) : null;
            Span<SKRect> bounds = rented is null ? scratch[..count] : rented.Span;
            using SKFont font = run.OpenFont();
            font.GetGlyphWidths(run.Glyphs.Span, [], bounds);
            for (int index = 0; index < count; index++)
                if (bounds[index] is { IsEmpty: false } rect) {
                    rect.Offset(run.Positions.Span[index] + origin);
                    ink = ink.IsEmpty ? rect : SKRect.Union(ink, rect);
                }
        }

        return ink;
    }

    internal static Action<SKCanvas, Func<int, SKPaint>> Drawing(Seq<(Typeset.Run Run, SKPoint Origin)> glyphs)
        => (canvas, paintFor) => {
            using SKTextBlobBuilder builder = new();
            foreach ((Typeset.Run run, SKPoint origin) in glyphs) {
                using SKFont font = run.OpenFont();
                builder.AddPositionedRun(run.Glyphs.Span, font, run.Positions.Span);
                using SKTextBlob? blob = builder.Build();
                if (blob is not null)
                    canvas.DrawText(blob, origin.X, origin.Y, paintFor(run.Style.Ordinal.IfNone(0)));
            }
        };

    internal static SKPath Outline(Typeset set) {
        using SKPathBuilder builder = new();
        foreach ((Typeset.Run run, SKPoint origin) in set.Glyphs) {
            using SKFont font = TextRuns.FontAt(run.Typeface, run.FontSize);
            using SKPath glyphs = font.GetTextPath(MemoryMarshal.AsBytes(run.Glyphs.Span), SKTextEncoding.GlyphId, run.Positions.Span);
            builder.AddPath(glyphs, origin.X, origin.Y);
        }

        return builder.Detach();
    }

    internal static Option<SKTextBlob> Along(Typeset set, SKPath path, float offset) {
        using SKTextBlobBuilder builder = new();
        using SKPathMeasure measure = new(path);
        float length = measure.Length;
        foreach ((Typeset.Run run, SKPoint origin) in PathOrigins(set)) {
            using MemoryOwner<ushort> glyphs = MemoryOwner<ushort>.Allocate(run.Glyphs.Length);
            using MemoryOwner<SKRotationScaleMatrix> transforms = MemoryOwner<SKRotationScaleMatrix>.Allocate(run.Glyphs.Length);
            int count = 0;
            for (int index = 0; index < run.Glyphs.Length; index++) {
                SKPoint at = run.Positions.Span[index] + origin;
                float half = run.Advances.Span[index] / 2f;
                float center = offset + at.X + half;
                if (center >= 0f && center < length && measure.GetPositionAndTangent(center, out SKPoint point, out SKPoint tangent)) {
                    glyphs.Span[count] = run.Glyphs.Span[index];
                    transforms.Span[count++] = new SKRotationScaleMatrix(tangent.X, tangent.Y,
                        point.X - tangent.X * half - tangent.Y * at.Y, point.Y - tangent.Y * half + tangent.X * at.Y);
                }
            }

            if (count > 0) {
                using SKFont font = run.OpenFont();
                builder.AddRotationScaleRun(glyphs.Span[..count], font, transforms.Span[..count]);
            }
        }

        return Optional(builder.Build());
    }

    internal static float PathOutset(Typeset set) {
        float outset = 0f;
        foreach ((Typeset.Run run, SKPoint origin) in PathOrigins(set))
            for (int index = 0; index < run.Positions.Length; index++) {
                float y = run.Positions.Span[index].Y + origin.Y;
                float half = run.Advances.Span[index] / 2f;
                outset = float.Max(outset, float.Hypot(
                    float.Max(float.Abs(run.Metrics.XMin - half), float.Abs(run.Metrics.XMax - half)),
                    float.Max(float.Abs(run.Metrics.Top + y), float.Abs(run.Metrics.Bottom + y))));
            }

        return outset;
    }

    private static Seq<(Typeset.Run Run, SKPoint Origin)> PathOrigins(Typeset set) {
        float baseline = set.Lines.Head.Map(static line => line.Baseline).IfNone(0f);
        return set.Glyphs.Map(held => (held.Run, new SKPoint(held.Origin.X, held.Origin.Y - baseline)));
    }
}
