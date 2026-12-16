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
        => Products.OnGeometry(subjects,
            (from distance in IO.lift(Fault.Unless(Distance.ForAll(static value => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Distance))
             from count in IO.lift(Fault.Unless(Vertices.IsEmpty || Vertices.Count == subjects.Count, RhinoReason.Mismatched, (Vertices.Count, subjects.Count)))
             from accepted in IO.lift(() => Products.Each(subjects, Validated))
             from copies in Products.Acquired(Products.Transfer(subjects.Map(static subject => Products.Copied(subject))))
             from moved in IO.lift(() => (Distance || Suggested(copies)).Match(
                 Some: limit => Vertices.IsEmpty
                     ? VertexAligner.Align(copies, limit, OnlyNaked, Average)
                     : VertexAligner.Align(copies, limit, OnlyNaked, Average, Vertices.Map(static row => row.ToArray())),
                 None: static () => 0))
             from aligned in IO.lift(Fault.Unless(moved >= 0, RhinoReason.Declined, moved))
             select new AlignedShapes(copies) { Moved = moved, Sources = copies.Map(static (_, index) => Seq(index)).Strict() }).BracketFail());

    private Fin<Unit> Validated(GeometryBase subject, int index)
        => Fault.Unless(VertexAligner.SupportsGeometry(subject), RhinoReason.Mismatched, subject.ObjectType, index)
            .Bind(_ => Vertices.IsEmpty || subject is SubD ? Fin.Succ(unit) : subject switch {
                Mesh mesh => Sized(mesh.Vertices.Count, index),
                PointCloud cloud => Sized(cloud.Count, index),
                Point => Sized(1, index),
                NurbsCurve curve => Sized(curve.Points.Count, index),
                Curve curve when curve.TryGetPolyline(out Polyline line) => Sized(line.Count, index),
                _ => Fin.Succ(unit),
            });

    private Fin<Unit> Sized(int count, int index) => Fault.Unless(Vertices[index].Count == count, RhinoReason.Mismatched, (Vertices[index].Count, count), index);
}
