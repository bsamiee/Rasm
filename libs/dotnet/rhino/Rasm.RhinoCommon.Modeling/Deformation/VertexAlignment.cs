using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AlignedShapes(params Seq<GeometryBase> Values) : Shapes<GeometryBase>(Values) {
    public int Moved { get; init; }
}

public sealed record VertexAlignment : IOperation<Seq<GeometryBase>, AlignedShapes> {
    public Option<double> Distance { get; init; }

    public bool OnlyNaked { get; init; }

    public bool Average { get; init; }

    public Seq<Seq<bool>> Vertices { get; init; }

    public static Option<double> Suggested(Seq<GeometryBase> subjects)
        => VertexAligner.SuggestDistance(subjects) switch {
            > 0d and var distance => Some(distance),
            _ => None,
        };

    public IO<AlignedShapes> Run(Conditions conditions, Seq<GeometryBase> subjects)
        => Calls.OnGeometry(subjects,
            (from distance in IO.lift(Fault.Unless(Distance.ForAll(static value => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Distance))
             from count in IO.lift(Fault.Unless(Vertices.IsEmpty || Vertices.Count == subjects.Count, RhinoReason.Mismatched, (Vertices.Count, subjects.Count)))
             from accepted in IO.lift(() => Calls.Each(subjects, Validated))
             from copies in Scopes.Acquired(Scopes.Transfer(subjects.Map(static subject => Calls.Copied(subject))))
             from moved in IO.lift(() => (Distance || Suggested(copies)).Match(
                 Some: limit => Vertices.IsEmpty
                     ? VertexAligner.Align(copies, limit, OnlyNaked, Average)
                     : VertexAligner.Align(copies, limit, OnlyNaked, Average, Vertices.Map(static row => row.ToArray())),
                 None: static () => 0))
             from aligned in IO.lift(Fault.Unless(moved >= 0, RhinoReason.Declined, moved))
             select new AlignedShapes(copies) { Moved = moved, Sources = copies.Map(static (_, index) => Seq(index)).Strict() }).BracketFail());

    private Fin<Unit> Validated(GeometryBase subject, int index)
        => Fault.Unless(VertexAligner.SupportsGeometry(subject), RhinoReason.Mismatched, subject.ObjectType, index)
            .Bind(_ => (Vertices.IsEmpty, subject) switch {
                (true, _) => unit,
                (_, SubD subd) => Sized(subd.Vertices.Count, index)
                    .Bind(_ => Fault.Unless(Vertices[index].ForAll(static chosen => chosen), RhinoReason.Unsupported, subd.ObjectType, index)),
                (_, Mesh mesh) => Sized(mesh.Vertices.Count, index),
                (_, PointCloud cloud) => Sized(cloud.Count, index),
                (_, Point) => Sized(1, index),
                (_, NurbsCurve curve) => Sized(curve.Points.Count, index),
                (_, Curve curve) when curve.TryGetPolyline(out Polyline line) => Sized(line.Count, index),
                _ => unit,
            });

    private Fin<Unit> Sized(int count, int index) => Fault.Unless(Vertices[index].Count == count, RhinoReason.Mismatched, (Vertices[index].Count, count), index);
}
