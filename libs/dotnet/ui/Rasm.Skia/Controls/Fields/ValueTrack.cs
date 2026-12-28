using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ValueTrack {
    public sealed record Line(PhysicalAxis Along) : ValueTrack;

    public sealed record Arc(Fraction Sweep) : ValueTrack {
        internal double Start => 0.25d + (float)Sweep / 2d;
    }

    private static readonly AxisRange s_rim = new((float)Fraction.Half, (float)Fraction.MaxValue);

    public static ValueTrack Bar { get; } = new Line(PhysicalAxis.Horizontal);
    public static ValueTrack Dial { get; } = new Arc(Fraction.Create(0.75f));
    public static ValueTrack Ring { get; } = new Arc(Fraction.MaxValue);

    public PlotPlane Plane => this switch { Line { Along: var along } => PlotPlane.Track.Unit(along), Arc => PlotPlane.Polar.Unit };

    public AxisRange Band => this switch { Line => AxisRange.Unit, Arc => s_rim };

    public PhysicalAxis Along => this switch { Line { Along: var along } => along, Arc => PhysicalAxis.Horizontal };

    // --- [PLACES]

    public Vector2 At(double share, float across)
        => this switch {
            Line { Along: var along } => along.With(new Vector2(across), (float)share),
            Arc { Start: var start, Sweep: var sweep } => new Vector2((float)Turned(start - (float)sweep * share), across),
        };

    public double Share(Vector2 at)
        => this switch {
            Line { Along: var along } => along.Of(at),
            Arc { Sweep: var sweep } when sweep == Fraction.MinValue => double.NaN,
            Arc { Start: var start, Sweep: var sweep } => Turned(start - at.X) switch {
                var turn when turn <= (float)sweep => turn / (float)sweep,
                var turn => turn < ((float)sweep + 1d) / 2d ? 1d : 0d,
            },
        };

    private static double Turned(double turn) => turn - double.Floor(turn);

    // --- [FIGURES]

    public Figure.Path Across(double share, AxisRange band) => new([At(share, band.From), At(share, band.To)]);

    public Option<Figure.Region> Between(double from, double to, AxisRange band) {
        (double low, double high) = (double.Min(from, to), double.Max(from, to));
        return this switch {
            Line { Along: var along } => Spanned(low, high).Map(span => Figure.Region.Across(along, span, band)),
            Arc { Start: var start, Sweep: var sweep } => Spanned(start - (float)sweep * high, start - (float)sweep * low)
                .Map(span => new Figure.Region { First = span, Second = band }),
        };

        static Option<AxisRange> Spanned(double from, double to) => AxisRange.Validated((float)from, (float)to).ToOption();
    }

    internal View Filled(Fraction share, StyleRole role, HashSet<StyleState> states = default, Option<ColorValue> tint = default,
        Seq<(Fraction From, Fraction To, ColorValue Color)> ranges = default, Option<View> center = default) {
        Seq<View> marks = (this is Arc ? Mark(Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []) : None).ToSeq()
            + ranges.Choose(range => Mark(range.From, range.To, StyleRole.Series, range.Color, [StyleState.Muted]))
            + Mark(Fraction.MinValue, share, role, tint, states).ToSeq()
            + center.ToSeq();
        View.Plotted drawn = new(Plane, marks.Map(mark => new Pinned(Plane.Center, mark)));
        return this switch {
            Line { Along: var along } => (drawn with { Style = new(StyleRole.Track) { States = states } }).Stretched(along),
            Arc => drawn with { BoxSizing = BoxSizing.Content with { Aspect = Plane.Aspect } },
        };

        Option<View> Mark(Fraction from, Fraction to, StyleRole filled, Option<ColorValue> color, HashSet<StyleState> marked)
            => Between((float)from, (float)to, Band).Map(View (region) => new View.Mark(region) {
                Style = new(filled) { States = marked, Series = new DataSeries(0) { Color = color } },
            });
    }
}
