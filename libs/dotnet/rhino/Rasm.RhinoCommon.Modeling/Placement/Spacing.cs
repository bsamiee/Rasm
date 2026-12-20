using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Spacing {
    public Option<Interval> Within { get; init; }

    public sealed record Count([property: Range(1, int.MaxValue)] int Stations) : Spacing;

    public sealed record Distance([property: Range(double.Epsilon, double.MaxValue)] double Step) : Spacing {
        public bool FromEnd { get; init; }
    }

    public sealed record Equidistant([property: Range(double.Epsilon, double.MaxValue)] double Chord) : Spacing;

    public sealed record Chords(Seq<double> Steps) : Spacing {
        public Option<int> Maximum { get; init; }
    }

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
        public Option<double> Angle { get; init; }

        public Option<double> RadiusRatio { get; init; }
    }

    // --- [STATIONS]

    public Fin<Seq<double>> On(Tolerances tolerances, Curve curve)
        => from span in curve.Subdomain(Within)
           from found in Divided(tolerances, curve, span)
           select toSeq(found.Distinct().Order()).Strict();

    private Fin<Seq<double>> Divided(Tolerances tolerances, Curve curve, Interval span) {
        bool trim = span != curve.Domain && this is not (Parameters or Lengths or Discontinuities or Kinks);
        using Curve? trimmed = trim ? curve.Trim(span) : null;
        return Conversions.Required(trim ? trimmed : curve, subject: span).Bind(piece => this switch {
            Count count when count.Stations < (piece.IsClosed ? 1 : 2) => Fault.Of(RhinoReason.OutOfRange, count.Stations),
            Distance { Step: not (> 0d and < double.PositiveInfinity) } or Equidistant { Chord: not (> 0d and < double.PositiveInfinity) }
                or Contour { Step: not (> 0d and < double.PositiveInfinity) } => Fault.Of(RhinoReason.OutOfRange, this),
            Count count => Conversions.Required(piece.DivideByCount(piece.IsClosed ? count.Stations : count.Stations - 1, includeEnds: true)).Map(static divided => toSeq(divided)),
            Distance distance => Conversions.Required(piece.DivideByLength(distance.Step, includeEnds: true, distance.FromEnd)).Map(static divided => toSeq(divided)),
            Equidistant equal => Conversions.Required(piece.DivideEquidistant(equal.Chord, out double[] parameters)).Map(_ => toSeq(parameters)),
            Chords chords => Walked(tolerances, piece, chords),
            Contour contour => Contoured(tolerances, piece, contour),
            Lengths { Fractions: [] } => Seq<double>(),
            Lengths lengths => Calls.Each(lengths.Fractions, static (fraction, index) => Fault.Ensure(fraction, static value => value is >= 0d and <= 1d, RhinoReason.OutOfRange, index))
                .Bind(fractions => Conversions.Required(piece.NormalizedLengthParameters([.. fractions.Distinct().Order()], tolerances.Absolute, tolerances.Relative, span))
                    .Map(static divided => toSeq(divided))),
            Parameters values => Calls.Each(values.Values, (t, index) => Fault.Ensure(t, span.IncludesParameter, RhinoReason.OutOfRange, index)),
            Spans => Conversions.Required(piece.SpanVector()).Map(static divided => toSeq(divided)),
            Greville => EditPoints(piece),
            Inflections => piece.InflectionPoints(out double[] parameters) is null ? Seq<double>() : toSeq(parameters),
            CurvatureMaxima => piece.MaxCurvaturePoints(out double[] parameters) is null ? Seq<double>() : toSeq(parameters),
            Extremes extremes => toSeq(piece.ExtremeParameters(extremes.Direction)) switch {
                { IsEmpty: true } when !piece.IsPeriodic => Fault.Of(RhinoReason.Missing, extremes.Direction),
                var found => found,
            },
            Discontinuities discontinuities => Conversions.Known(discontinuities.Kind).Map(kind => Scanned(tolerances, piece, kind, span)),
            Kinks kinks => Fault.Unless(kinks.Angle.ForAll(static angle => angle is >= 0d and <= double.Pi) && kinks.RadiusRatio.ForAll(static ratio => ratio is >= 0d and <= 1d),
                    RhinoReason.OutOfRange, kinks)
                .Map(_ => Kinked(tolerances, piece, span, kinks)),
        });
    }

    private static Fin<Seq<double>> Contoured(Tolerances tolerances, Curve curve, Contour contour) {
        Line axis = new(contour.From, contour.To);
        return from valid in Fault.Unless(axis.IsValid && double.IsFinite(axis.Length), RhinoReason.Invalid, contour)
               let plane = new Plane(axis.From, axis.UnitTangent)
               from bounds in Fault.Ensure(curve.GetBoundingBox(plane), static box => box.IsValid, RhinoReason.Invalid)
               let end = double.Floor((axis.Length + double.Min(tolerances.Absolute, contour.Step * 0.5d)) / contour.Step)
               let first = double.Max(0d, double.Ceiling((bounds.Min.Z - tolerances.Absolute) / contour.Step))
               let last = double.Min(end, double.Floor((bounds.Max.Z + tolerances.Absolute) / contour.Step))
               from steps in last < first
                   ? (Start: 0, Count: 0)
                   : Fault.Unless(double.IsFinite(last - first) && first >= 0d && last < int.MaxValue && last - first < int.MaxValue, RhinoReason.OutOfRange, contour)
                       .Map(_ => (Start: (int)first, Count: (int)(last - first) + 1))
               select toSeq(Range(steps.Start, steps.Count)).Bind(step => {
                   using CurveIntersections? hits = Intersection.CurvePlane(curve, plane with { Origin = axis.From + plane.ZAxis * (step * contour.Step) }, tolerances.Absolute);
                   return Conversions.Rows(hits).Bind(static hit => hit.IsOverlap ? Seq(hit.OverlapA.T0, hit.OverlapA.T1) : Seq(hit.ParameterA));
               }).Strict();
    }

    private static Fin<Seq<double>> EditPoints(Curve piece) {
        using NurbsCurve? converted = piece is NurbsCurve ? null : piece.ToNurbsCurve();
        return piece is NurbsCurve nurbs ? toSeq(nurbs.GrevilleParameters())
            : Conversions.Required(converted).Bind(path => Calls.Each(toSeq(path.GrevilleParameters()), (greville, index) =>
                Fault.Unless(piece.GetCurveParameterFromNurbsFormParameter(greville, out double t), RhinoReason.Declined, greville, index).Map(_ => t)));
    }

    public Fin<Seq<(double Parameter, double Normalized)>> Normalized(Tolerances tolerances, Curve curve)
        => Coordinates(tolerances, curve, CurveMeasure.NormalizedLength);

    public Fin<Seq<(double Parameter, double Coordinate)>> Coordinates(Tolerances tolerances, Curve curve, CurveMeasure measure)
        => On(tolerances, curve).Bind(found => measure.Read(curve, Within.IfNone(curve.Domain), found));

    internal static Fin<Seq<(double Parameter, double Normalized)>> Normalized(Curve curve, Interval span, Seq<double> parameters)
        => from reached in Reached(curve, parameters.Add(span.T1), span.T0)
           let length = reached[^1].Length
           from valid in Fault.Unless(length is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, span)
           select reached.Init.Map(station => (station.Parameter, Normalized: station.Length / length)).Strict();

    // --- [CHORDS]

    private static Fin<Seq<double>> Walked(Tolerances tolerances, Curve curve, Chords chords) {
        Interval domain = curve.Domain;

        Option<(Fin<double>, (double At, int Step))> Advance((double At, int Step) held) {
            double chord = chords.Steps[held.Step % chords.Steps.Count];
            Point3d origin = curve.PointAt(held.At);
            double accuracy = double.Min(tolerances.Absolute, chord * tolerances.Relative);
            using RevSurface? sphere = new Sphere(origin, chord).ToRevSurface();
            using CurveIntersections? hits = sphere is null ? null
                : Intersection.CurveSurface(curve, new Interval(held.At, domain.T1), sphere, accuracy, accuracy);
            return hits is null
                ? Some((Fin.Fail<double>(Fault.Of(RhinoReason.Declined, (origin, chord), held.Step)), (domain.T1, held.Step)))
                : (toSeq(hits).Map(static hit => hit.ParameterA).Filter(t => t > held.At && t <= domain.T1).Min<Seq, double>()
                    | Conversions.Present(double.Abs(origin.DistanceTo(curve.PointAtEnd) - chord) <= tolerances.Absolute, domain.T1))
                    .Map(t => (Fin.Succ(t), (t, held.Step + 1)));
        }

        return from valid in Fault.Unless(!chords.Steps.IsEmpty && chords.Maximum.ForAll(static count => count >= 0), RhinoReason.OutOfRange, chords)
               from lengths in Calls.Each(chords.Steps, static (step, index) =>
                   Fault.Unless(step is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, step, index))
               from divisions in toSeq(LanguageExt.List.unfold((At: domain.T0, Step: 0), held =>
                   held.At < domain.T1 && chords.Maximum.ForAll(limit => held.Step < limit) ? Advance(held) : None)).Traverse(identity).As()
               select domain.T0.Cons(divisions).Strict();
    }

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
        return toSeq(LanguageExt.List.unfold(domain.T0, t0 => t0 < domain.T1
            ? next(read, t0, domain.T1, cosAngle, RhinoMath.SqrtEpsilon).Filter(t => t > t0 && t <= domain.T1).Map(static t => (t, t))
            : None)).Strict();
    }

    private static Seq<double> Scanned(Tolerances tolerances, Curve curve, Continuity kind, Interval span)
        => Breaks(tolerances, kind, curve.IsClosed, span, (read, t0, t1, cosAngle, curvature) =>
            Conversions.Present(curve.GetNextDiscontinuity(read, t0, t1, cosAngle, curvature, out double t), t));

    private static Seq<double> Kinked(Tolerances tolerances, Curve curve, Interval span, Kinks kinks) {
        using CurveKinkDefinition definition = new(RhinoMath.ToDegrees(kinks.Angle.IfNone(tolerances.Angle)), kinks.RadiusRatio.IfNone(0d), kinkAtTangentChange: true, kinks.RadiusRatio.IsSome);
        return Scanned(tolerances, curve, kinks.RadiusRatio.IsSome ? Continuity.C2_continuous : Continuity.C1_continuous, span)
            .Filter(t => (Seam: curve.IsClosed && t >= curve.Domain.T1, Curvature: kinks.RadiusRatio.IsSome) switch {
                (Seam: true, Curvature: var curvature) => definition.IsTangentKink(curve.TangentAt(t), curve.TangentAt(curve.Domain.T0))
                    || (curvature && definition.IsCurvatureKink(curve.CurvatureAt(t), curve.CurvatureAt(curve.Domain.T0))),
                _ => definition.IsKink(curve, t),
            }).Strict();
    }

    // --- [LENGTHS]

    internal static Fin<double> Measured(Curve curve, double start, double end)
        => start == end ? 0d : curve.GetLength(new Interval(start, end)) switch {
            > 0d and < double.PositiveInfinity and var length => length,
            0d when curve.PointAt(start) == curve.PointAt(end) => 0d,
            _ => Fault.Of(RhinoReason.Declined, (start, end)),
        };

    internal static Fin<Seq<(double Parameter, double Length)>> Reached(Curve curve, Seq<double> ascending, Option<double> start = default) {
        double origin = start.IfNone(curve.Domain.T0);
        return Calls.Each(origin.Cons(ascending).Zip(ascending), (panel, _) =>
                Measured(curve, panel.First, panel.Second).Map(length => (Parameter: panel.Second, Length: length)))
            .Map(panels => panels.Scan((Parameter: origin, Length: 0d), static (held, panel) => (panel.Parameter, held.Length + panel.Length)).Tail.Strict());
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ArcLengths {
    private readonly Curve _curve;
    private readonly ImmutableArray<double> _parameters;
    private readonly ImmutableArray<double> _lengths;

    private ArcLengths(Curve curve, Seq<(double Parameter, double Length)> reached)
        => (_curve, _parameters, _lengths) = (curve, [.. reached.Map(static anchor => anchor.Parameter)], [.. reached.Map(static anchor => anchor.Length)]);

    internal double Total => _lengths[^1];

    internal static Fin<ArcLengths> Of(Curve curve)
        => from spans in Conversions.Required(curve.SpanVector())
           from valid in Fault.Unless(spans.Length > 1, RhinoReason.Invalid, curve.Domain)
           from reached in Spacing.Reached(curve, toSeq(spans))
           from extended in Fault.Unless(reached[^1].Length > 0d, RhinoReason.Invalid, curve.Domain)
           select new ArcLengths(curve, reached);

    internal Fin<double> At(double t) {
        int panel = Below(_parameters.AsSpan(), t);
        return Conversions.Within(_curve.Domain, t).Bind(at => Spacing.Measured(_curve, _parameters[panel], at)).Map(length => _lengths[panel] + length);
    }

    internal Fin<double> Parameter(double length) {
        int panel = Below(_lengths.AsSpan(), length);
        Interval span = new(_lengths[panel], _lengths[panel + 1]);
        return length switch {
            _ when !(length >= 0d && length <= Total) => Fault.Of(RhinoReason.OutOfRange, length),
            _ when length == span.T0 => _parameters[panel],
            _ when length == span.T1 => _parameters[panel + 1],
            _ => Fault.Unless(_curve.NormalizedLengthParameter(span.NormalizedParameterAt(length), out double t, new Interval(_parameters[panel], _parameters[panel + 1])),
                RhinoReason.Declined, length).Map(_ => t),
        };
    }

    private static int Below(ReadOnlySpan<double> anchors, double value) => int.Clamp(anchors.BinarySearch(value) switch { >= 0 and var found => found, var next => ~next - 1 }, 0, anchors.Length - 2);
}
