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
            (from supported in IO.lift(() => Products.Each(subjects, static (subject, index) =>
                 Fault.Unless(VertexAligner.SupportsGeometry(subject), RhinoReason.Mismatched, subject.ObjectType, index)))
             from listed in IO.lift(() => Fault.Unless(Vertices.IsEmpty || Vertices.Count == subjects.Count, RhinoReason.Mismatched, (Vertices.Count, subjects.Count)))
             from copies in Products.Transfer(subjects.Map(static subject => Products.Copied(subject)))
             from moved in (Distance || Suggested(copies)).Match(
                 Some: distance => IO.lift(() => Vertices.IsEmpty
                     ? VertexAligner.Align(copies, distance, OnlyNaked, Average)
                     : VertexAligner.Align(copies, distance, OnlyNaked, Average, Vertices.Map(static row => row.ToArray()))).Bind(static count => count switch {
                         >= 0 => IO.pure(count),
                         _ => IO.fail<int>(Fault.Of(RhinoReason.Declined, count)),
                     }),
                 None: static () => IO.pure(0))
             select new AlignedShapes(copies) { Moved = moved, Sources = copies.Map(static (_, index) => Seq(index)).Strict() }).BracketFail());
}
