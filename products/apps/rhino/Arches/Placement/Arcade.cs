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
