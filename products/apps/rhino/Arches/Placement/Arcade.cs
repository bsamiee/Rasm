using System.Text.Json.Serialization;
using MathNet.Numerics.RootFinding;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Arches.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchSpan {
    public Point3d Start { get; }
    public Point3d End { get; }
    public Vector3d Normal { get; }

    public static Fin<ArchSpan> Validated(Point3d start, Point3d end, Vector3d normal) => TryCreate(start, end, normal, out ArchSpan? span, out Fault<ArchReason>? fault) ? span : fault;

    public double Length => Start.DistanceTo(End);

    [IgnoreMember]
    public Plane Frame => field.IsValid ? field : field = Framed(Start, End, Normal);

    public Option<Plane> Turning
        => Level(Frame.XAxis) switch {
            var level when !level.IsTiny() => Some(new Plane(Frame.Origin, level, Vector3d.CrossProduct(Frame.XAxis, level))),
            _ => None,
        };

    public Option<double> Tilt => Turning.Map(turning => double.Atan2(Frame.YAxis * turning.YAxis, Frame.YAxis * turning.XAxis));

    public double Heading => HeadingIn(Plan(0d));

    public ArchSpan Reversed => Create(End, Start, -Normal);

    private static Vector3d Level(Vector3d along) => Vector3d.CrossProduct(Vector3d.ZAxis, along);

    public Fin<ArchSpan> Tilted(double angle)
        => Turning.ToFin(Fault.Of(ArchReason.Degenerate, angle))
            .Bind(turning => Validated(Start, End, Vector3d.CrossProduct(Frame.XAxis, turning.XAxis * double.Cos(angle) + turning.YAxis * double.Sin(angle))));

    public Point3d At(double share) => new Line(Start, End).PointAt(share);

    public Plane Plan(double still) => new(At(still), Level(Frame.XAxis).IsTiny() ? Normal : Vector3d.ZAxis);

    internal double HeadingIn(Plane plane) => double.Atan2(Frame.XAxis * plane.YAxis, Frame.XAxis * plane.XAxis);

    public Fin<ArchSpan> Reaching(double length, double still = 0.5)
        => Fault.Unless(length > RhinoMath.ZeroTolerance && double.IsFinite(length) && double.IsFinite(still), ArchReason.Degenerate, (length, still))
            .Bind(_ => Across(length, still));

    internal Fin<ArchSpan> Across(double distance, double still) {
        Point3d anchor = At(still);
        Vector3d reach = Frame.XAxis * distance;
        return Validated(anchor - reach * still, anchor + reach * (1d - still), distance < 0d ? -Normal : Normal);
    }

    public Fin<ArchSpan> Headed(double heading, double still) => Headed(heading, still, Plan(still));

    internal Fin<ArchSpan> Headed(double heading, double still, Plane plane) {
        Transform turn = Transform.Rotation(heading - HeadingIn(plane), plane.ZAxis, At(still));
        return Validated(turn * Start, turn * End, turn * Normal);
    }

    internal Fin<ArchSpan> Along(Line bay) {
        Vector3d direction = bay.UnitTangent;
        Vector3d level = Level(direction);
        Vector3d transported = Transform.Rotation(Frame.XAxis, direction, Point3d.Origin) * Normal;
        return Validated(bay.From, bay.To, transported).Bind(span =>
            Tilt.Filter(_ => !level.IsTiny()).Match(span.Tilted, () => span));
    }

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref Point3d start, ref Point3d end, ref Vector3d normal)
        => (validationError, normal) = Framed(start, end, normal) switch {
            { IsValid: true } frame => (null, frame.ZAxis),
            _ => (Fault.Of(ArchReason.Degenerate, (start, end, normal)), normal),
        };

    private static Plane Framed(Point3d start, Point3d end, Vector3d normal) {
        Vector3d span = end - start;
        double length = span.Length;
        double normalLength = normal.Length;
        Vector3d up = Vector3d.CrossProduct(normal, span);
        double upLength = up.Length;
        return start.IsValid && end.IsValid && normal.IsValid
            && length > RhinoMath.ZeroTolerance && double.IsFinite(length)
            && normalLength > RhinoMath.ZeroTolerance && double.IsFinite(normalLength)
            && upLength > RhinoMath.ZeroTolerance * length * normalLength && double.IsFinite(upLength)
                ? new Plane(new Line(start, end).PointAt(0.5), span, up)
                : Plane.Unset;
    }
}

internal sealed record Arcade(int Bays = 1) {
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<double> Piers { get; init; }
    public Option<ArcadeRail> Rail { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<Option<Arch>> Own { get; init; }

    [JsonIgnore]
    public int Lead => toSeq(Range(0, Bays)).Find(bay => OwnAt(bay).IsNone).IfNone(0);

    internal Seq<Option<double>> Widths => toSeq(Range(0, Bays)).Map(bay => OwnAt(bay).Map(static own => own.Length)).Strict();

    public Option<Arch> OwnAt(int bay) => Own.At(bay).Flatten();

    public Fin<Seq<ArchSpan>> Spans(Arch arch)
        => from valid in Fault.Unless(Bays > 0, ArchReason.NoArch, Bays)
           from bounded in Fault.Unless(Bays <= arch.RowCapacity, ArchReason.TooManyBays, Bays)
           let piers = arch.Piers
           from finite in Fault.Unless(piers.ForAll(static pier => pier is >= 0d and < double.PositiveInfinity), ArchReason.Degenerate, piers)
           from spans in Rail.Match(
               Some: rail => rail.Bays(Widths, piers, arch.Length).Bind(bays => bays.Traverse(arch.Span.Along).As()),
               None: () => Straight(arch, Widths.Map(width => width.IfNone(arch.Length)).Strict(), piers))
           select spans;

    private Fin<Seq<ArchSpan>> Straight(Arch arch, Seq<double> widths, Seq<double> piers) {
        Seq<double> starts = widths.Init.Zip(piers, static (width, pier) => width + pier).Scan(0d, static (at, pitch) => at + pitch).Strict();
        double origin = starts[Lead];
        return widths.Zip(starts).Traverse(bay => {
            Point3d start = arch.Span.Start + arch.Span.Frame.XAxis * (bay.Second - origin);
            return ArchSpan.Validated(start, start + arch.Span.Frame.XAxis * bay.First, arch.Span.Normal);
        }).As();
    }
}

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArcadeRail {
    private readonly union Shape(Arc, Line, Curve);

    private sealed class Division(Curve curve, Seq<Option<double>> widths, Seq<double> piers) {
        private readonly Line _ends = new(curve.PointAtStart, curve.PointAtEnd);
        private readonly Shape _shape = curve.TryGetArc(out Arc arc) ? arc
            : curve.IsLinear() ? new Line(curve.PointAtStart, curve.PointAtEnd) : curve;

        private Seq<(double Length, bool Opening)> Steps(double span)
            => widths.Map((width, bay) => Seq((width.IfNone(span), true), (piers.At(bay).IfNone(0d), false))).Flatten()
                .Filter(static step => step.Item1 > 0d).Strict();

        public Fin<Seq<Line>> Bays(double span)
            => Fault.Unless(span is > RhinoMath.ZeroTolerance and < double.PositiveInfinity, ArchReason.Degenerate, span)
                .Bind(_ => widths is [_]
                    ? Fault.Unless(double.Abs(span - _ends.Length) <= span * RhinoMath.SqrtEpsilon, ArchReason.CurveShort, span).Map(_ => Seq(_ends))
                    : _shape switch {
                        Arc circle => Steps(span).Traverse(step => Angle(step.Length, circle).Map(turn => (turn, step.Opening))).As()
                            .Bind(turns => Laid(turns, circle.Angle, at => circle.PointAt(circle.AngleDomain.T0 + at))),
                        Line line => Laid(Steps(span), line.Length, distance => line.PointAt(distance / line.Length)),
                        Curve rail => Walk(rail, Steps(span)),
                        null => Fault.Of(ArchReason.CurveShort, span),
                    });

        private static Fin<Seq<Line>> Walk(Curve curve, Seq<(double Length, bool Opening)> steps)
            => from stations in Walked(curve, steps, 4d * steps.Count * RhinoMath.SqrtEpsilon)
               from whole in Fault.Unless(stations.Count > steps.Count, ArchReason.CurveShort, steps.Count)
               select steps.Map(static (step, index) => (step.Opening, Index: index)).Filter(static row => row.Opening)
                   .Map(row => new Line(curve.PointAt(stations[row.Index]), curve.PointAt(stations[row.Index + 1]))).Strict();

        private static Fin<Seq<Line>> Laid(Seq<(double Length, bool Opening)> steps, double reach, Func<double, Point3d> point) {
            Seq<double> starts = steps.Scan(0d, static (at, step) => at + step.Length).Strict();
            return Fault.Unless(starts[^1] <= reach * (1d + RhinoMath.SqrtEpsilon), ArchReason.CurveShort, (starts[^1], reach))
                .Map(_ => steps.Zip(starts).Filter(static row => row.First.Opening)
                    .Map(row => new Line(point(row.Second), point(double.Min(reach, row.Second + row.First.Length)))).Strict());
        }

        private static Fin<double> Angle(double chord, Arc circle) {
            double ratio = chord / (2d * circle.Radius);
            return Fault.Unless(ratio is >= 0d and <= 1d + RhinoMath.ZeroTolerance, ArchReason.CurveShort, chord)
                .Map(_ => 2d * double.Asin(double.Min(1d, ratio)));
        }

        public Fin<double> Span() {
            Seq<double> held = (piers + widths.Somes()).Strict();
            int sharing = widths.Count(static width => width.IsNone);
            return (widths, _shape) switch {
                ([_], _) => Positive(_ends.Length),
                (_, Arc circle) => from turns in held.Traverse(length => Angle(length, circle)).As()
                                   let opening = (circle.Angle - turns.Sum(static turn => turn)) / sharing
                                   from room in Fault.Unless(opening > 0d, ArchReason.CurveShort, held)
                                   from width in Positive(2d * circle.Radius * double.Sin(opening / 2d))
                                   select width,
                (_, Line line) => Positive((line.Length - held.Sum(static length => length)) / sharing),
                (_, Curve rail) => Positive((rail.GetLength() - held.Sum(static length => length)) / sharing).Bind(widest => Fitted(rail, widest)),
                (_, null) => Fault.Of(ArchReason.CurveShort, held),
            };
        }

        private static Fin<double> Positive(double width)
            => Fault.Unless(width is > RhinoMath.ZeroTolerance and < double.PositiveInfinity, ArchReason.CurveShort, width).Map(_ => width);

        private Fin<double> Fitted(Curve curve, double widest) {
            Point3d end = curve.PointAtEnd;
            Fin<double> Overshoot(double span) {
                Seq<(double Length, bool Opening)> steps = Steps(span);
                return Walked(curve, steps.Init, RhinoMath.SqrtEpsilon).Map(stations =>
                    stations.At(steps.Count - 1).Map(start => end.DistanceTo(curve.PointAt(start)) - steps[^1].Length).IfNone(-span));
            }

            double tolerance = widest * RhinoMath.SqrtEpsilon;
            return Overshoot(widest).Bind(last => last >= -tolerance ? widest
                : Try.lift<double>(() => Brent.TryFindRoot(span => Overshoot(span).ThrowIfFail(), tolerance, widest, tolerance, 100, out double root)
                    ? root : Fault.Of(ArchReason.CurveShort, widest)).Run());
        }

        private static Fin<Seq<double>> Walked(Curve curve, Seq<(double Length, bool Opening)> steps, double share)
            => Tolerances.Validated(steps.Min(static step => step.Length) * share, RhinoMath.SqrtEpsilon, RhinoMath.DefaultAngleTolerance)
                .Bind(tolerances => new Spacing.Chords(steps.Map(static step => step.Length).Strict()) { Maximum = steps.Count }.On(tolerances, curve));
    }

    public static Fin<ArcadeRail> Of(Curve curve)
        => Fault.Unless(curve.IsValid, RhinoReason.Invalid, curve.ObjectType).Bind(_ =>
            Conversions.Present(curve.ToJSON(new SerializationOptions())).Map(Create).ToFin(Fault.Of(RhinoReason.Unwritable, curve.ObjectType)));

    internal Fin<T> Read<T>(Func<Curve, Fin<T>> read) {
        using CommonObject? decoded = CommonObject.FromJSON(_value);
        return decoded is Curve { IsValid: true } curve ? read(curve) : Fault.Of(RhinoReason.Unreadable, nameof(ArcadeRail));
    }

    public Fin<ArcadeRail> Moved(Transform motion)
        => Read(curve => Fault.Unless(curve.Transform(motion), RhinoReason.Declined, motion).Bind(_ => Of(curve)));

    internal Fin<double> Span(Seq<Option<double>> widths, Seq<double> piers) => Read(curve => new Division(curve, widths, piers).Span());

    internal Fin<Seq<Line>> Bays(Seq<Option<double>> widths, Seq<double> piers, Option<double> span = default)
        => Read(curve => {
            Division division = new(curve, widths, piers);
            return span.Match(division.Bays, () => division.Span().Bind(division.Bays));
        });
}
