using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Shapes : IDisposable {
    public abstract Seq<GeometryBase> Geometry { get; }

    public Seq<Finding> Findings { get; init; }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) => (disposing ? Geometry : []).Iter(static piece => piece.Dispose());
}

public record Shapes<T>(params Seq<T> Values) : Shapes where T : GeometryBase {
    public Seq<Seq<int>> Sources { get; init; }

    public override Seq<GeometryBase> Geometry => Values.Map(static GeometryBase (value) => value).Strict();

    public IO<T> Only
        => IO.lift(() => Geometry.Filter(piece => Values is not [var only] || !ReferenceEquals(piece, only)).Iter(static piece => piece.Dispose()))
            .Bind(_ => Values is [var only] ? IO.pure(only) : IO.fail<T>(Fault.Of(RhinoReason.Mismatched, Values.Count)));

    internal Seq<Finding> Unused(int inputs)
        => toSeq(Range(0, inputs)).Filter(input => !Sources.Exists(row => row.Exists(source => source == input))).Strict() switch {
            [] => [],
            var unused => [new Finding.Unused(unused)],
        };

    internal static TShapes Sourced<TShapes>(Seq<Seq<T>> pieces, Func<Seq<T>, TShapes> shaped) where TShapes : Shapes<T>
        => shaped(pieces.Flatten().Strict()) with { Sources = pieces.Map(static (made, subject) => made.Map(_ => Seq(subject))).Flatten().Strict() };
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

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Finding {
    public sealed record Deviation(double Distance) : Finding {
        public Option<Line> Between { get; init; }
    }

    [TypeShape(InferClosedTypePolymorphism = true)]
    public closed record Smoothness : Finding {
        public sealed record EdgeMet(Continuity Kind) : Smoothness;

        public sealed record EdgeMissed(Continuity Kind) : Smoothness;

        public sealed record InteriorMet : Smoothness;

        public sealed record InteriorMissed : Smoothness;
    }

    public sealed record RailFit(Seq<double> Deviations, Seq<double> FaceAngles, double BezierAngle, double BezierCurvature) : Finding;

    public sealed record Catenary(Point3d Apex, double Parameter, double Length) : Finding;

    public sealed record Strain(Seq<(Line Flat, Line Source)> Lengths, Seq<MeshFace> Areas) : Finding;

    public sealed record Located(DefectKind Kind, Seq<Point3d> At) : Finding;

    public sealed record Unused(Seq<int> Inputs) : Finding;

    public sealed record ToleranceRaised : Finding;

    public sealed record Code(Enum Value) : Finding;

    public sealed record Log(string Text) : Finding;
}
