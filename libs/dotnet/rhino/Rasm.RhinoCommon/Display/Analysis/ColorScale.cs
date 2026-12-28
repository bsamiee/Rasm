using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rhino;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ColorScale {
    public sealed record Continuous(Scale Values, ColorRamp Ramp) : ColorScale {
        internal (double Low, double High) Ends => Values.Usual.IfNone(Values.Ends);
    }

    public sealed record Categorical(params Seq<(int Code, string Label, Color Color)> Rows) : ColorScale {
        public Color Unmatched { get; init; } = Color.Transparent;

        internal Fin<Seq<(int Code, string Label, Color Color)>> Distinct
            => Fault.Unless(!Rows.IsEmpty, RhinoReason.Missing, this).Bind(_ => Conversions.Unique(Rows, static row => row.Code));
    }

    private const int Steps = 1_024;
    private static readonly ConditionalWeakTable<ColorRamp, int[]> s_tables = [];

    public Color Missing { get; init; } = Color.Transparent;

    // --- [RANGE]

    public ColorScale Fitted(params Seq<Interval> domains)
        => this is Continuous { Values: { Endless: true } scale } held && !domains.IsEmpty
            ? held with { Values = Around(scale, domains.Aggregate(Interval.FromUnion)) }
            : this;

    private static Scale Around(Scale scale, Interval span) {
        (double least, double most) = scale.Signed ? (0d, double.Max(double.Abs(span.Min), double.Abs(span.Max))) : (span.Min, span.Max);
        (bool below, bool above) = (!double.IsFinite(scale.Low.At), !double.IsFinite(scale.High.At));
        double low = below ? double.Min(least, scale.High.At) : scale.Low.At;
        double high = above ? double.Max(most, low) : scale.High.At;
        double room = high > low ? 0d : double.Max(double.Abs(low) / 2d, 0.5d);
        return scale.Within(below ? low - room : low, above ? high + room : high);
    }

    internal static Option<Interval> Spanned<T>(Option<Interval> held, ReadOnlySpan<T> values) where T : unmanaged, IFloatingPointIeee754<T> {
        (double low, double high) = held.Map(static span => (span.Min, span.Max)).IfNone((double.PositiveInfinity, double.NegativeInfinity));
        foreach (T value in values)
            if (T.IsFinite(value))
                (low, high) = (double.Min(low, double.CreateTruncating(value)), double.Max(high, double.CreateTruncating(value)));
        return Conversions.Present(low <= high, new Interval(low, high));
    }

    // --- [COLORS]

    public Fin<Func<double, Color>> Colors => Argb.Map<Func<double, Color>>(static read => value => Color.FromArgb(read(value)));

    internal Fin<Func<double, int>> Argb
        => this switch {
            Continuous graded => Graded(graded),
            Categorical { Distinct: var distinct, Unmatched: var unmatched } => distinct.Map<Func<double, int>>(rows => {
                (int missing, int other) = (Missing.ToArgb(), unmatched.ToArgb());
                FrozenDictionary<int, int> colors = rows.ToFrozenDictionary(static row => row.Code, static row => row.Color.ToArgb());
                return value => !RhinoMath.IsValidDouble(value) ? missing
                    : value is >= int.MinValue and <= int.MaxValue && double.IsInteger(value) && colors.TryGetValue((int)value, out int color) ? color : other;
            }),
        };

    private Fin<Func<double, int>> Graded(Continuous graded) {
        (Scale scale, ColorRamp ramp) = graded;
        double start = scale.Curve.Warped(graded.Ends.Low);
        double span = scale.Curve.Warped(graded.Ends.High) - start;
        return from filled in Fault.Unless(!ramp.Stops.IsEmpty, RhinoReason.Missing, ramp)
               from bounded in Fault.Unless(double.IsFinite(start) && double.IsFinite(span) && span is not 0d, RhinoReason.OutOfRange, scale)
               select Read();

        Func<double, int> Read() {
            int[] colors = s_tables.GetValue(ramp, static held => [.. Enumerable.Range(0, Steps).Select(step => At(held, step / (Steps - 1d)))]);
            (int missing, int below, int above) = (Missing.ToArgb(), At(ramp, double.NegativeInfinity), At(ramp, double.PositiveInfinity));
            bool turns = scale.Curve is ScaleCurve.Periodic;
            return value => (RhinoMath.IsValidDouble(value) ? (scale.Curve.Warped(turns ? scale.Nearest(value).At : value) - start) / span : double.NaN) switch {
                double.NaN => missing,
                < 0d => below,
                > 1d => above,
                var share => colors[(int)double.Round(share * (Steps - 1), MidpointRounding.ToEven)],
            };
        }

        static int At(ColorRamp ramp, double share) => ramp.At(share).Map(static color => RhinoTheme.ToColor(color).ToArgb()).IfNone(0);
    }

    internal Fin<Unit> Paint(Seq<(Mesh Mesh, double[] Values)> parts)
        => Colors.Bind(color => Calls.Each(parts, (part, index) => Fault.Unless(
            part.Values.Length is 0 || part.Mesh.VertexColors.SetColors([.. part.Values.Select(color)]), RhinoReason.Declined, part.Mesh.ObjectType, index)))
            .Map(static _ => unit);

    // --- [LEGEND]

    public Fin<Legend> Legend
        => this switch {
            Continuous graded => Graded(graded).Bind(_ => Axis.Over(graded.Values with { Origin = graded.Ends.Low })(Reach.Empty))
                .Map<Legend>(axis => new Legend.Ramp(new ColorAxis(axis, graded.Ramp))),
            Categorical { Distinct: var distinct } => distinct.Map<Legend>(static rows => new Legend.Swatches(rows.Map(static row =>
                new LegendEntry(new Key.Ordinal(unchecked((uint)row.Code)), row.Label) {
                    Color = new ColorValue.Fixed(RhinoTheme.ToUnicolour(row.Color)),
                }).Strict())),
        };
}
