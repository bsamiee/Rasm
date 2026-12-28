using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Timelines;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Cue {
    public sealed record Clip(AxisRange Span) : Cue;

    public sealed record Point(float At) : Cue {
        public StyleRole Role { get; init; } = StyleRole.Needle;
    }

    internal Option<SKRect> Bounds
        => this switch {
            Clip clip => Some(new SKRect(clip.Span.Low, 0f, clip.Span.High, 0f)),
            Point { At: > float.NegativeInfinity and < float.PositiveInfinity } point => Some(new SKRect(point.At, 0f, point.At, 0f)),
            Point => None,
        };

    internal Seq<float> Handles(AxisRange display)
        => this switch {
            Clip { Span: var span } => [Pivot(span, display), span.From, span.To],
            Point point => [point.At],
        };

    private static float Pivot(AxisRange span, AxisRange display)
        => !display.Contains(span.Mid) && span.High >= display.Low && span.Low <= display.High
            ? (float)(((double)float.Max(span.Low, display.Low) + float.Min(span.High, display.High)) / 2d) : span.Mid;

    internal Cue Moved(HashMap<int, double> targets, AxisRange display, SequenceDomain domain, Option<AxisRange> bounds, bool snap) {
        float Placed(double at) => domain.Quantize(at, display, bounds, snap);
        return this switch {
            Point point => targets.Find(0).Map(at => point with { At = Placed(at) }).IfNone(point),
            Clip { Span: var span } clip => targets.Find(0).Match(
                    Some: at => {
                        double delta = (double)Placed(span.From + (at - Pivot(span, display))) - span.From;
                        (double low, double high) = domain.EditingLimits(bounds);
                        double least = low - span.Low;
                        double most = high - span.High;
                        double shift = least <= most ? double.Clamp(delta, least, most) : 0d;
                        return AxisRange.Validated((float)(span.From + shift), (float)(span.To + shift)).ToOption();
                    },
                    None: () => AxisRange.Validated(Edge(1, 2, span.From, span.To), Edge(2, 1, span.To, span.From))
                        .ToOption().Filter(range => domain.Fits(range) || double.Abs(range.Span) >= double.Abs(span.Span)))
                .Filter(range => float.Sign(range.Span) == float.Sign(span.Span))
                .Map<Cue>(static range => new Clip(range)).IfNone(clip),
        };

        float Edge(int slot, int opposite, float at, float across) {
            (double low, double high) = domain.EditingLimits(bounds);
            double least = double.Min(domain.MinimumSpan, double.Abs((double)at - across));
            return targets.Find(slot).Map(Placed).Map(to => targets.ContainsKey(opposite) ? to
                : at > across ? float.Max(to, float.Max(float.BitIncrement(across), (float)(across + least)))
                : float.Min(to, float.Min(float.BitDecrement(across), (float)(across - least))))
                .Filter(to => to >= (float)low && to <= (float)high).IfNone(at);
        }
    }
}
