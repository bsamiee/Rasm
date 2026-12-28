using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record MeshMeasure(ColorScale Colors) {
    public abstract IO<AnalysisSamples> Sample(Mesh mesh, int part);

    internal IO<Seq<double[]>> Read(Seq<Mesh> meshes)
        => meshes.Map(static (mesh, part) => (Mesh: mesh, Part: part)).MapM(row => row.Mesh.Vertices.Count is 0
            ? IO.pure(System.Array.Empty<double>())
            : Sample(row.Mesh, row.Part).Bind(samples => IO.lift(() => samples.On(row.Mesh, row.Part))));

    // --- [SHAPES]

    public IO<AnalysisField> Of(GeometryBase shape, Option<MeshingParameters> meshing = default)
        => Calls.OnGeometry([shape], Scopes.Acquired(IO.lift(() => MeshRequest.Tessellate(shape, MeshType.Analysis, meshing).Map(static parts => toSeq(parts)))).Bind(Field));

    public IO<AnalysisField> Of(RhinoObject shape, Option<MeshingParameters> meshing = default)
        => (from held in IO.lift(() => meshing.IsSome ? [] : Conversions.Rows(shape.GetMeshes(MeshType.Analysis)))
            from parameters in meshing.IsNone && held.IsEmpty && shape.Document is { } doc
                ? Scopes.Acquired(Calls.Maybe(doc.GetAnalysisMeshingParameters)) : IO.pure(meshing)
            from field in held.IsEmpty ? Of(shape.Geometry, parameters) : held.MapM(static mesh => Scopes.Acquired(Calls.Copied(mesh))).Bind(Field)
            select field).OnMainThread;

    private IO<AnalysisField> Field(Seq<Mesh> meshes)
        => Read(meshes).Map(samples => new AnalysisField(meshes.Zip(samples, static (mesh, values) => (mesh, values)).Strict(), Colors));
}

public sealed class AnalysisField {
    private readonly Seq<(Mesh Mesh, double[] Values)> _parts;

    internal AnalysisField(Seq<(Mesh Mesh, double[] Values)> parts, ColorScale colors) {
        (_parts, Colors) = (parts, colors);
        Domain = parts.Fold(Option<Interval>.None, static (held, part) => ColorScale.Spanned<double>(held, part.Values));
    }

    public ColorScale Colors { get; }

    public Option<Interval> Domain { get; }

    public Seq<(Mesh Mesh, ReadOnlyMemory<double> Values)> Parts => _parts.Map(static part => (part.Mesh, (ReadOnlyMemory<double>)part.Values)).Strict();

    public IO<Seq<Mesh>> Painted(Option<ColorScale> colors = default)
        => from copies in _parts.MapM(static part => Scopes.Acquired(Calls.Copied(part.Mesh)).Map(copy => (Mesh: copy, part.Values)))
           from painted in IO.lift(() => colors.IfNone(Colors).Paint(copies))
           select copies.Map(static part => part.Mesh).Strict();
}
