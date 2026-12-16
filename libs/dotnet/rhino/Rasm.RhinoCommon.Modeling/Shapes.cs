using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Shapes : IDisposable {
    public abstract Seq<GeometryBase> Geometry { get; }

    public Seq<Finding> Findings { get; init; }
    public virtual Seq<(int Source, Error Error)> Refusals => [];

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) => Release(disposing ? Geometry : []);

    protected static void Release(Seq<GeometryBase> pieces) => toSeq(pieces.Distinct<GeometryBase>(ReferenceEqualityComparer.Instance)).Iter(static piece => piece.Dispose());
}

public record Shapes<T>(params Seq<T> Values) : Shapes where T : GeometryBase {
    public Seq<Seq<int>> Sources { get; init; }

    public override Seq<GeometryBase> Geometry => Values.Map(static GeometryBase (value) => value).Strict();

    public IO<T> Only
        => IO.lift(Fin<T> () => {
            T? retained = Values is [var only] ? only : null;
            Release(retained is null ? Geometry : Geometry.Filter(piece => !ReferenceEquals(piece, retained)));
            return retained is null ? Fault.Of(RhinoReason.Mismatched, Values.Count) : retained;
        });

    internal Seq<Finding> Unused(int inputs)
        => toSeq(Enumerable.Range(0, inputs).Except(Sources.Flatten())).Strict() switch {
            [] => [],
            var unused => [new Finding.Unused(unused)],
        };

    internal static TShapes Sourced<TShapes>(Seq<Seq<T>> pieces, Func<Seq<T>, TShapes> shaped) where TShapes : Shapes<T>
        => shaped(pieces.Flatten().Strict()) with { Sources = pieces.Map(static (made, subject) => made.Map(_ => Seq(subject))).Flatten().Strict() };
}

public sealed record Batch<TShapes>(Seq<(int Source, TShapes Made)> Made, Seq<(int Source, Error Error)> Refused) : Shapes where TShapes : Shapes {
    public override Seq<GeometryBase> Geometry => Made.Bind(static row => row.Made.Geometry).Strict();

    public override Seq<(int Source, Error Error)> Refusals => Refused;
}

public closed record Finding {
    public sealed record Deviation(double Distance) : Finding {
        public Option<Line> Between { get; init; }
    }

    public sealed record Smoothness(Brep.VariationalPatchResult Result) : Finding;

    public sealed record RailFit(Seq<double> Deviations, Seq<double> FaceAngles, double BezierAngle, double BezierCurvature) : Finding;

    public sealed record Catenary(Point3d Apex, double Parameter, double Length) : Finding;

    public sealed record Strain(Seq<(Line Flat, Line Source)> Lengths, Seq<MeshFace> Areas) : Finding;

    public sealed record Located(DefectKind Kind, Seq<Point3d> At) : Finding;

    public sealed record Unused(Seq<int> Inputs) : Finding;

    public sealed record ToleranceRaised : Finding;

    public sealed record Code(Enum Value) : Finding;

    public sealed record Log(string Text) : Finding;
}
