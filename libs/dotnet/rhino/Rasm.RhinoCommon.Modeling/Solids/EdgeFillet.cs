using System.Collections.Generic;
using MathNet.Numerics;
using Rasm.Editing.Values;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EdgeRadii(Brep Brep, Map<int, Law> Radii);

public sealed record EdgeFillet : IPartialOperation<EdgeRadii, Shapes<Brep>> {
    private sealed record Arris(int Edge, Point3d Middle, double Length, Law Radius, Seq<BrepEdgeFilletDistance> Stations) {
        internal double Reach { get; } = Stations.Map(static station => station.FilletDistance).Max(0d);
    }

    private sealed record Rounding(Seq<Arris> Edges, Seq<Brep> Pieces, Seq<(int Source, Error Error)> Refused);

    public Option<ScalarField> Scale { get; init; }

    public Option<Spacing> Sampling { get; init; }

    public BlendType Blend { get; init; } = BlendType.Fillet;

    public RailType Rail { get; init; } = RailType.RollingBall;

    public bool Setback { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, EdgeRadii subject) => Attempt(conditions, subject).Bind(static tried => tried.Whole);

    public IO<Partial<Shapes<Brep>>> Attempt(Conditions conditions, EdgeRadii subject)
        => IO.lift((Conversions.Known(Blend), Conversions.Known(Rail)).Apply(static (_, _) => unit).As())
            >> Operations.Abandonable(Seq(subject.Brep), held => Rounded(conditions, held[0], subject.Radii));

    private IO<Partial<Shapes<Brep>>> Rounded(Conditions conditions, Brep brep, Map<int, Law> radii)
        => (from read in toSeq(radii.AsIterable()).Map(static row => (Source: row.Key, Item: row))
                .Apart(conditions with { Progress = None }, row => IO.lift(() => Read(conditions.Tolerances, brep, row.Key, row.Value)))
            let worn = toSeq(read.Made.Map(static row => row.Made).Filter(static arris => arris.Reach > 0d).OrderBy(static arris => arris.Reach / arris.Length)).Strict()
            let sharp = new Rounding([], [], read.Refused)
            from rounding in worn.IsEmpty ? IO.pure(sharp) : Fitted(edges => Cut(conditions.Tolerances, brep, edges), sharp, worn)
            from pieces in rounding.Edges.IsEmpty ? Calls.Copied(brep).Map(static copy => Seq(copy)) : IO.pure(rounding.Pieces)
            select new Partial<Shapes<Brep>>(new Shapes<Brep>(pieces), toSeq(rounding.Refused.OrderBy(static row => row.Source)).Strict())).BracketFail();

    private static IO<Rounding> Fitted(Func<Seq<Arris>, IO<Seq<Brep>>> cut, Rounding held, Seq<Arris> more)
        => (Scopes.Acquired(cut(held.Edges + more)).Map(static pieces => Fin.Succ(pieces))
            | @catch(static error => !error.WasCancelled, static error => IO.pure(Fin.Fail<Seq<Brep>>(error))))
            .Bind(outcome => outcome.Match(
                Succ: pieces => IO.lift(() => Calls.Disposed(held.Pieces)).Map(_ => held with { Edges = held.Edges + more, Pieces = pieces }),
                Fail: error => more switch {
                    [var only] => IO.pure(held with {
                        Refused = held.Refused.Add((only.Edge, Fault.Of(only.Reach > only.Length ? RhinoReason.OutOfRange : RhinoReason.Declined,
                            Seq<Finding>(new Finding.Located(DefectKind.UnroundedEdges, [only.Middle])), only.Edge, error))),
                    }),
                    _ => Fitted(cut, held, more.Take(more.Count / 2)).Bind(half => Fitted(cut, half, more.Skip(more.Count / 2))),
                }));

    private IO<Seq<Brep>> Cut(Tolerances tolerances, Brep brep, Seq<Arris> edges)
        => (from pieces in Scopes.Acquired(Calls.Many(() => edges.ForAll(static arris => arris.Radius is double or ValueTuple<double, double>)
                ? Brep.CreateFilletEdges(
                    brep, edges.Map(static arris => arris.Edge), edges.Map(static arris => arris.Radius.At(0d)), edges.Map(static arris => arris.Radius.At(1d)),
                    Blend, Rail, Setback, tolerances.Absolute, tolerances.Angle)
                : Brep.CreateFilletEdgesVariableRadius(
                    brep, edges.Map(static arris => arris.Edge), edges.AsEnumerable().ToDictionary(static arris => arris.Edge, static IList<BrepEdgeFilletDistance> (arris) => [.. arris.Stations]),
                    Blend, Rail, Setback, tolerances.Absolute, tolerances.Angle)))
            from closed in IO.lift(() => !brep.IsSolid || pieces.ForAll(static piece => piece.IsSolid)
                ? Fin.Succ(unit)
                : Fault.Of(RhinoReason.Declined, Diagnosis.Located(tolerances.Absolute, pieces, DefectKind.NakedEdges)))
            select pieces).BracketFail();

    // --- [STATIONS]

    private Fin<Arris> Read(Tolerances tolerances, Brep brep, int index, Law law)
        => from bounded in Conversions.Within(index, brep.Edges.Count)
           let edge = brep.Edges[index]
           let radius = Scale.Map(field => new Law(along => law.At(along) * field.Distance(edge.PointAtNormalizedLength(along).ToVector3D()))).IfNone(law)
           let length = edge.GetLength()
           from sampled in radius.Sampled(tolerances, edge, Sampling.IfNone(() => new Spacing.Stations(CurveMeasure.NormalizedLength, Followed(tolerances.Absolute, length, radius))))
           from present in Fault.Unless(!sampled.IsEmpty, RhinoReason.Missing, Sampling, index)
           from stations in Calls.Each(sampled, (station, _) => station.Value is >= 0d and < double.PositiveInfinity
               ? Fin.Succ(new BrepEdgeFilletDistance(station.Parameter, station.Value))
               : Fault.Of(RhinoReason.OutOfRange, station, index))
           select new Arris(index, edge.PointAt(edge.Domain.Mid), length, radius, stations);

    private static Seq<double> Followed(double tolerance, double length, Law radius) {
        Seq<double> keys = radius is Response<double> response ? [0d, .. response.Knots.Map(static knot => knot.At).Filter(static at => at is > 0d and < 1d), 1d] : [0d, 1d];
        return radius is double or ValueTuple<double, double> ? keys : keys[0].Cons(keys.Zip(keys.Tail).Bind(span => Between(span.First, span.Second))).Strict();

        Seq<double> Between(double from, double to) {
            double later = double.Lerp(from, to, 1d / Constants.GoldenRatio);
            double earlier = double.Lerp(to, from, 1d / Constants.GoldenRatio);
            return (to - from) * length > double.Max(tolerance, double.Abs(radius.At(later))) && double.Max(Departure(earlier), Departure(later)) > tolerance
                ? Between(from, later) + Between(later, to)
                : [to];

            double Departure(double at) => double.Abs(radius.At(at) - double.Lerp(radius.At(from), radius.At(to), (at - from) / (to - from)));
        }
    }
}
