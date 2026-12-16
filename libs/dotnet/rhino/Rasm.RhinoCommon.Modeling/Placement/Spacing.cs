using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Spacing {
    public Option<Interval> Within { get; init; }

    public sealed record Count([property: Range(1, int.MaxValue)] int Stations) : Spacing;

    public sealed record Distance([property: Range(double.Epsilon, double.MaxValue)] double Step) : Spacing {
        public bool FromEnd { get; init; }
    }

    public sealed record Equidistant([property: Range(double.Epsilon, double.MaxValue)] double Chord) : Spacing;

    public sealed record Contour(Point3d From, Point3d To, [property: Range(double.Epsilon, double.MaxValue)] double Step) : Spacing;

    public sealed record Lengths(Seq<double> Fractions) : Spacing;

    public sealed record Parameters(Seq<double> Values) : Spacing;

    public sealed record Spans : Spacing;

    public sealed record Greville : Spacing;

    public sealed record Inflections : Spacing;

    public sealed record CurvatureMaxima : Spacing;

    public sealed record Extremes(Vector3d Direction) : Spacing;

    public sealed record Discontinuities(Continuity Kind) : Spacing;

    public sealed record Kinks : Spacing {
        [Range(double.Epsilon, double.Pi)] public double Angle { get; init; } = RhinoMath.DefaultAngleTolerance;

        public Option<double> RadiusRatio { get; init; }
    }

    // --- [STATIONS]

    public Fin<Seq<double>> On(Tolerances tolerances, Curve curve)
        => from limited in Fault.Unless(Validator.TryValidateObject(this, new(this), validationResults: null, validateAllProperties: true), RhinoReason.OutOfRange, this)
           from span in Within.Match(
               Some: within => Fault.Unless(within.IsIncreasing && curve.Domain.IncludesInterval(within), RhinoReason.OutOfRange, (within, curve.Domain)).Map(_ => within),
               None: () => curve.Domain)
           from found in this switch {
               Count { Stations: var stations } => Cut(curve, piece => Fault.Unless(piece.IsClosed || stations > 1, RhinoReason.OutOfRange, stations)
                   .Bind(_ => Conversions.Required(piece.DivideByCount(piece.IsClosed ? stations : stations - 1, includeEnds: true)))
                   .Map(static divided => toSeq(divided))),
               Distance { Step: var step, FromEnd: var fromEnd } => Cut(curve, piece =>
                   Conversions.Required(piece.DivideByLength(step, includeEnds: true, fromEnd)).Map(static divided => toSeq(divided))),
               Equidistant { Chord: var chord } => Cut(curve, piece =>
                   Conversions.Required(piece.DivideEquidistant(chord, out double[] parameters)).Map(_ => toSeq(parameters))),
               Contour { From: var start, To: var end, Step: var step } => Cut(curve, piece => Conversions.Required(piece.DivideAsContour(start, end, step))
                   .Bind(points => Products.Each(toSeq(points), (point, index) => Fault.Unless(piece.ClosestPoint(point, out double t), RhinoReason.Declined, point, index).Map(_ => t)))),
               Lengths { Fractions: var fractions } =>
                   Conversions.Required(curve.NormalizedLengthParameters([.. fractions], tolerances.Absolute, tolerances.Relative, span)).Map(static divided => toSeq(divided)),
               Parameters { Values: var values } => Products.Each(values, (t, index) => Fault.Unless(span.IncludesParameter(t), RhinoReason.OutOfRange, t, index).Map(_ => t)),
               Spans => Cut(curve, static piece => toSeq(Range(0, piece.SpanCount)).Map(at => piece.SpanDomain(at).T0).Add(piece.Domain.T1)),
               Greville => Cut(curve, static piece => {
                   using NurbsCurve? converted = piece.ToNurbsCurve();
                   return Conversions.Required(converted).Bind(nurbs => Products.Each(toSeq(nurbs.GrevilleParameters()), (greville, index) =>
                       Fault.Unless(piece.GetCurveParameterFromNurbsFormParameter(greville, out double t), RhinoReason.Declined, greville, index).Map(_ => t)));
               }),
               Inflections => Cut(curve, static piece => piece.InflectionPoints(out double[] parameters) is null ? Seq<double>() : toSeq(parameters)),
               CurvatureMaxima => Cut(curve, static piece => piece.MaxCurvaturePoints(out double[] parameters) is null ? Seq<double>() : toSeq(parameters)),
               Extremes { Direction: var direction } => Cut(curve, piece => toSeq(piece.ExtremeParameters(direction)) switch {
                   { IsEmpty: true } when !piece.IsPeriodic => Fault.Of(RhinoReason.Missing, direction),
                   var extremes => extremes,
               }),
               Discontinuities { Kind: var kind } => Scanned(tolerances, curve, kind, span),
               Kinks kinks => Kinked(tolerances, curve, span, kinks),
           }
           select toSeq(found.Distinct().Order());

    public Fin<Seq<(double Parameter, double Normalized)>> Normalized(Tolerances tolerances, Curve curve)
        => from found in On(tolerances, curve)
           let span = Within.IfNone(curve.Domain)
           from reached in Reached(curve, span.T0.Cons(found).Add(span.T1))
           let start = reached[0].Length
           let length = reached[^1].Length - start
           select reached.Tail.Init.Map(station => (station.Parameter, Normalized: length switch {
               > 0d => (station.Length - start) / length,
               _ => 0d,
           })).Strict();

    private Fin<Seq<double>> Cut(Curve curve, Func<Curve, Fin<Seq<double>>> read)
        => Within.Match(
            Some: within => {
                using Curve? trimmed = curve.Trim(within);
                return Conversions.Required(trimmed, subject: within).Bind(read);
            },
            None: () => read(curve));

    // --- [SCANS]

    internal static Seq<double> Breaks(Tolerances tolerances, Continuity kind, bool closed, Interval domain, Func<Continuity, double, double, double, double, Option<double>> next) {
        Continuity read = (closed, kind) switch {
            (true, Continuity.C0_continuous) => Continuity.C0_locus_continuous,
            (true, Continuity.C1_continuous) => Continuity.C1_locus_continuous,
            (true, Continuity.C2_continuous) => Continuity.C2_locus_continuous,
            (true, Continuity.G1_continuous) => Continuity.G1_locus_continuous,
            (true, Continuity.G2_continuous) => Continuity.G2_locus_continuous,
            _ => kind,
        };
        double cosAngle = Math.Cos(tolerances.Angle);
        return toSeq(LanguageExt.List.unfold(domain.T0, t0 => t0 < domain.T1 ? next(read, t0, domain.T1, cosAngle, RhinoMath.SqrtEpsilon).Map(static t => (t, t)) : None)).Strict();
    }

    private static Seq<double> Scanned(Tolerances tolerances, Curve curve, Continuity kind, Interval span)
        => Breaks(tolerances, kind, curve.IsClosed, span, (read, t0, t1, cosAngle, curvature) =>
            Conversions.Present(curve.GetNextDiscontinuity(read, t0, t1, cosAngle, curvature, out double t), t));

    private static Seq<double> Kinked(Tolerances tolerances, Curve curve, Interval span, Kinks kinks) {
        using CurveKinkDefinition definition = new(RhinoMath.ToDegrees(kinks.Angle), kinks.RadiusRatio.IfNone(0d), kinkAtTangentChange: true, kinkAtCurvatureChange: kinks.RadiusRatio.IsSome);
        return Scanned(tolerances, curve, kinks.RadiusRatio.IsSome ? Continuity.C2_continuous : Continuity.C1_continuous, span).Filter(t => (Seam: curve.IsClosed && t >= curve.Domain.T1, Curvature: kinks.RadiusRatio.IsSome) switch {
            (Seam: true, Curvature: var curvature) => definition.IsTangentKink(curve.TangentAt(t), curve.TangentAt(curve.Domain.T0))
                || (curvature && definition.IsCurvatureKink(curve.CurvatureAt(t), curve.CurvatureAt(curve.Domain.T0))),
            _ => definition.IsKink(curve, t),
        }).Strict();
    }

    // --- [LENGTHS]

    internal static Fin<double> Measured(Curve curve, double start, double end)
        => curve.GetLength(new Interval(start, end)) is > 0d and var length
            ? length
            : Fault.Unless(curve.PointAt(start) == curve.PointAt(end), RhinoReason.Declined, (start, end)).Map(static _ => 0d);

    internal static Fin<Seq<(double Parameter, double Length)>> Reached(Curve curve, Seq<double> ascending)
        => Products.Each(curve.Domain.T0.Cons(ascending).Zip(ascending), (panel, _) => Measured(curve, panel.First, panel.Second).Map(length => (Parameter: panel.Second, Length: length)))
            .Map(panels => panels.Scan((Parameter: curve.Domain.T0, Length: 0d), static (held, panel) => (panel.Parameter, held.Length + panel.Length)).Tail.Strict());
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ArcLengths {
    private readonly Curve _curve;
    private readonly ImmutableArray<double> _parameters;
    private readonly ImmutableArray<double> _lengths;

    private ArcLengths(Curve curve, Seq<(double Parameter, double Length)> reached)
        => (_curve, _parameters, _lengths) = (curve, [.. reached.Map(static anchor => anchor.Parameter)], [.. reached.Map(static anchor => anchor.Length)]);

    internal double Total => _lengths[^1];

    internal static Fin<ArcLengths> Of(Curve curve) {
        int panels = int.Max(64 / curve.SpanCount, 1);
        return from reached in Spacing.Reached(curve, toSeq(Enumerable.Range(0, curve.SpanCount).Select(curve.SpanDomain)
                   .SelectMany(span => Enumerable.Range(0, panels).Select(panel => span.ParameterAt((double)panel / panels)))).Add(curve.Domain.T1))
               from extended in Fault.Unless(reached[^1].Length > 0d, RhinoReason.Invalid, curve.Domain)
               select new ArcLengths(curve, reached);
    }

    internal Fin<double> At(double t) {
        int panel = Below(_parameters.AsSpan(), t);
        return Spacing.Measured(_curve, _parameters[panel], t).Map(length => _lengths[panel] + length);
    }

    internal Fin<double> Parameter(double length) {
        int panel = Below(_lengths.AsSpan(), length);
        (double start, double end) = (_lengths[panel], _lengths[panel + 1]);
        return (end - start) switch {
            > 0d => Fault.Unless(
                    _curve.NormalizedLengthParameter(double.Clamp((length - start) / (end - start), 0d, 1d), out double t, new Interval(_parameters[panel], _parameters[panel + 1])),
                    RhinoReason.Declined, length)
                .Map(_ => t),
            _ => _parameters[panel],
        };
    }

    private static int Below(ReadOnlySpan<double> anchors, double value)
        => int.Clamp(anchors.BinarySearch(value) switch { >= 0 and var found => found, var next => ~next - 1 }, 0, anchors.Length - 2);
}
