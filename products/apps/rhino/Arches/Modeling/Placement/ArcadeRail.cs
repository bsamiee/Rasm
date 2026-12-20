using MathNet.Numerics.RootFinding;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Arches.Modeling.Placement;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArcadeRail {
    internal Fin<T> Read<T>(Func<Curve, Fin<T>> read) {
        using CommonObject? decoded = CommonObject.FromJSON(_value);
        return decoded is Curve { IsValid: true } curve ? read(curve) : Fault.Of(RhinoReason.Unreadable, nameof(ArcadeRail));
    }

    public Fin<ArcadeRail> Moved(Transform motion)
        => Read(curve => Fault.Unless(curve.Transform(motion), RhinoReason.Declined, motion).Bind(_ => Of(curve)));

    public static Fin<ArcadeRail> Of(Curve curve)
        => Fault.Unless(curve.IsValid, RhinoReason.Invalid, curve.ObjectType).Bind(_ =>
            Conversions.Present(curve.ToJSON(new SerializationOptions())).Map(Create).ToFin(Fault.Of(RhinoReason.Unwritable, curve.ObjectType)));

    // --- [ARCADE]

    private readonly union Shape(Arc, Line, Curve);

    internal static int Capacity(double pier) => 1 + (System.Array.MaxLength - 2) / (pier > 0d ? 2 : 1);

    internal Fin<double> Span(double pier, int count) => Divided(pier, count, static division => division.Span());

    internal Fin<Seq<Line>> Bays(double pier, int count, Option<double> span = default)
        => Divided(pier, count, division => span.Match(division.Bays, () => division.Span().Bind(division.Bays)));

    private Fin<T> Divided<T>(double pier, int count, Func<Division, Fin<T>> use)
        => (count, pier) switch {
            ( < 1, _) => Fault.Of(ArchReason.NoArch, count),
            (_, not (>= 0d and < double.PositiveInfinity)) => Fault.Of(ArchReason.Degenerate, pier),
            _ when count > Capacity(pier) => Fault.Of(ArchReason.CurveShort, count),
            _ => Read(curve => use(new Division(curve, pier, count))),
        };

    private sealed class Division(Curve curve, double pier, int count) {
        private readonly Line _ends = new(curve.PointAtStart, curve.PointAtEnd);
        private readonly Shape _shape = curve.TryGetArc(out Arc arc) ? arc
            : curve.IsLinear() ? new Line(curve.PointAtStart, curve.PointAtEnd) : curve;

        private int Stride => pier > 0d ? 2 : 1;
        private int LastFoot => (count - 1) * Stride;

        public Fin<Seq<Line>> Bays(double span)
            => Fault.Unless(span is > RhinoMath.ZeroTolerance and < double.PositiveInfinity, ArchReason.Degenerate, span)
                .Bind(_ => count is 1
                    ? Fault.Unless(double.Abs(span - _ends.Length) <= span * RhinoMath.SqrtEpsilon, ArchReason.CurveShort, span).Map(_ => Seq(_ends))
                    : _shape switch {
                        Arc circle => from width in Angle(span, circle)
                                      from gap in Angle(pier, circle)
                                      from row in Distributed(width, gap, circle.Angle, at => circle.PointAt(circle.AngleDomain.T0 + at))
                                      select row,
                        Line line => Distributed(span, pier, line.Length, distance => line.PointAt(distance / line.Length)),
                        Curve rail => Walk(rail, span),
                        null => Fault.Of(ArchReason.CurveShort, span),
                    });

        private Fin<Seq<Line>> Walk(Curve curve, double span)
            => from stations in Walked(curve, span, LastFoot + 1, 4d * count * RhinoMath.SqrtEpsilon)
               from whole in Fault.Unless(stations.Count > LastFoot + 1, ArchReason.CurveShort, (span, pier, count))
               select toSeq(Enumerable.Range(0, count)).Map(index => {
                   int foot = Stride * index;
                   return new Line(curve.PointAt(stations[foot]), curve.PointAt(stations[foot + 1]));
               }).Strict();

        private Fin<Seq<Line>> Distributed(double width, double gap, double reach, Func<double, Point3d> point)
            => Fault.Unless(width * count + gap * (count - 1d) <= reach * (1d + RhinoMath.SqrtEpsilon), ArchReason.CurveShort, (width, gap, reach))
                .Map(_ => toSeq(Enumerable.Range(0, count)).Map(index => (width + gap) * index)
                    .Map(start => new Line(point(start), point(double.Min(reach, start + width)))));

        private static Fin<double> Angle(double chord, Arc circle) {
            double ratio = chord / (2d * circle.Radius);
            return Fault.Unless(ratio is >= 0d and <= 1d + RhinoMath.ZeroTolerance, ArchReason.CurveShort, chord)
                .Map(_ => 2d * double.Asin(double.Min(1d, ratio)));
        }

        public Fin<double> Span()
            => (count, _shape) switch {
                (1, _) => Positive(_ends.Length),
                (_, Arc circle) => from gap in Angle(pier, circle)
                                   let opening = Share(circle.Angle, gap)
                                   from room in Fault.Unless(opening > 0d, ArchReason.CurveShort, (pier, count))
                                   from width in Positive(2d * circle.Radius * double.Sin(opening / 2d))
                                   select width,
                (_, Line line) => Positive(Share(line.Length, pier)),
                (_, Curve rail) => Positive(Share(rail.GetLength(), pier)).Bind(widest => Fitted(rail, widest)),
                (_, null) => Fault.Of(ArchReason.CurveShort, (pier, count)),
            };

        private double Share(double length, double gap) => (length - (count - 1d) * gap) / count;
        private Fin<double> Positive(double width) => Fault.Unless(width is > RhinoMath.ZeroTolerance and < double.PositiveInfinity,
            ArchReason.CurveShort, (pier, count)).Map(_ => width);

        private Fin<double> Fitted(Curve curve, double widest) {
            Point3d end = curve.PointAtEnd;
            Fin<double> Overshoot(double span)
                => Walked(curve, span, LastFoot, RhinoMath.SqrtEpsilon).Map(stations =>
                    stations.At(LastFoot).Map(start => end.DistanceTo(curve.PointAt(start)) - span).IfNone(-span));

            double tolerance = widest * RhinoMath.SqrtEpsilon;
            return Overshoot(widest).Bind<double>(last => last >= -tolerance ? widest
                : Try.lift<double>(() => Brent.TryFindRoot(span => Overshoot(span).ThrowIfFail(), tolerance, widest, tolerance, 100, out double root)
                    ? root : Fault.Of(ArchReason.CurveShort, (pier, count))).Run());
        }

        private Fin<Seq<double>> Walked(Curve curve, double span, int last, double share)
            => Tolerances.Validated((pier > 0d ? double.Min(span, pier) : span) * share, RhinoMath.SqrtEpsilon, RhinoMath.DefaultAngleTolerance)
                .Bind(tolerances => new Spacing.Chords(pier > 0d ? [span, pier] : [span]) { Maximum = last }.On(tolerances, curve));
    }
}
