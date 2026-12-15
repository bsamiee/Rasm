using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Shapes : IDisposable {
    public abstract Seq<GeometryBase> Geometry { get; }

    public Seq<Finding> Findings { get; init; }

    public void Dispose() => Geometry.Iter(static piece => piece.Dispose());
}

public record Shapes<T>(params Seq<T> Values) : Shapes where T : GeometryBase {
    public Seq<Seq<int>> Sources { get; init; }

    public override Seq<GeometryBase> Geometry => Values.Map(static GeometryBase (value) => value).Strict();

    public IO<T> Only
        => IO.lift(() => (Kept: Values is [var only] ? Some(only) : Option<T>.None, Values.Count))
            .Bind(held => IO.lift(() => Geometry.Filter(piece => held.Kept.ForAll(kept => !ReferenceEquals(piece, kept))).Iter(static piece => piece.Dispose()))
                .Bind(_ => IO.lift(held.Kept.ToFin(Fault.Of(RhinoReason.Mismatched, held.Count)))));
}

public sealed record Batch<TShapes>(Seq<(int Source, TShapes Made)> Made, Seq<(int Source, Error Error)> Refused) : Shapes where TShapes : Shapes {
    public override Seq<GeometryBase> Geometry => Made.Bind(static row => row.Made.Geometry).Strict();

    internal static Batch<TShapes> Of(Seq<(int Source, Fin<TShapes> Made)> rows) {
        Seq<(int Source, TShapes Made)> made = rows.Choose(static row => row.Made.ToOption().Map(held => (row.Source, held))).Strict();
        return new(made, rows.Choose(static row => row.Made.Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error)).Map(error => (row.Source, error))).Strict()) {
            Findings = made.Bind(static row => row.Made.Findings).Strict(),
        };
    }
}

public closed record Finding {
    public sealed record Deviation(double Distance) : Finding {
        public Option<Line> Between { get; init; }
    }

    public sealed record Smoothness(Seq<(Continuity Kind, bool Interior, bool Met)> Checks) : Finding;

    public sealed record RailFit(Seq<double> Deviations, Seq<double> FaceAngles, double BezierAngle, double BezierCurvature) : Finding;

    public sealed record Catenary(Point3d Apex, double Parameter, double Length) : Finding;

    public sealed record Strain(Seq<(Line Flat, Line Source)> Lengths, Seq<MeshFace> Areas) : Finding;

    public sealed record Located(DefectKind Kind, Seq<Point3d> At) : Finding;

    public sealed record Unused(Seq<int> Inputs) : Finding;

    public sealed record ToleranceRaised : Finding;

    public sealed record Code(Enum Value) : Finding;

    public sealed record Log(string Text) : Finding;
}
