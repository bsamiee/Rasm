using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Collections;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AnalysisSamples(params Seq<(ComponentIndexType Component, ReadOnlyMemory<double> Values)> Layers) {
    public Option<LengthUnit> Unit { get; init; }

    public static AnalysisSamples Of(Mesh mesh, Func<Point3d, Vector3d, double> read) {
        Vector3f[] normals = [.. mesh.Normals];
        ReadOnlyMemory<double> values = mesh.Vertices.ToPoint3dArray()
            .Select((point, index) => read(point, index < normals.Length ? normals[index] : Vector3d.Unset)).ToArray();
        return new((ComponentIndexType.MeshVertex, values));
    }

    public static AnalysisSamples Of(Mesh mesh, int part, HashMap<ComponentIndex, double> values)
        => new(toSeq(values.Keys).Map(static key => key.ComponentIndexType).Distinct().Map(component => (component, (ReadOnlyMemory<double>)Enumerable
            .Range(0, Rows(component, mesh, part).IfFail(0)).Select(index => values.Find(new ComponentIndex(component, index)).IfNone(double.NaN)).ToArray())).Strict());

    private static Fin<int> Rows(ComponentIndexType component, Mesh mesh, int part)
        => component switch {
            ComponentIndexType.MeshVertex => mesh.Vertices.Count,
            ComponentIndexType.MeshTopologyVertex => mesh.TopologyVertices.Count,
            ComponentIndexType.MeshTopologyEdge => mesh.TopologyEdges.Count,
            ComponentIndexType.MeshFace => mesh.Faces.Count,
            ComponentIndexType.MeshNgon => mesh.Ngons.Count,
            ComponentIndexType.BrepFace => part + 1,
            _ => Fault.Of(RhinoReason.Unsupported, component),
        };

    // --- [VERTICES]

    internal Fin<double[]> On(Mesh mesh, int part)
        => Calls.Each(Layers, (layer, index) => Rows(layer.Component, mesh, part).Bind(rows => Fault.Unless(
                layer.Values.Length == rows || (layer.Component is ComponentIndexType.BrepFace && layer.Values.Length > rows),
                RhinoReason.Mismatched, (layer.Component, rows, layer.Values.Length), index)))
            .Map(_ => Projected(mesh, part));

    private double[] Projected(Mesh mesh, int part) {
        ReadOnlySpan<double> vertices = Layer(ComponentIndexType.MeshVertex);
        ReadOnlySpan<double> shared = Layer(ComponentIndexType.MeshTopologyVertex);
        ReadOnlySpan<double> edges = Layer(ComponentIndexType.MeshTopologyEdge);
        double whole = At(Layer(ComponentIndexType.BrepFace), part);
        double factor = Unit.Filter(static unit => !LengthUnit.IsNone(in unit)).Map(static unit => LengthUnit.Scale(in unit, in LengthUnit.Meters)).IfNone(1d);
        MeshTopologyVertexList points = mesh.TopologyVertices;
        double[] values = AroundFaces(mesh);
        for (int index = 0; index < values.Length; index++) {
            int point = shared.IsEmpty && edges.IsEmpty ? -1 : points.TopologyVertexIndex(index);
            values[index] = factor * First(At(vertices, index), At(shared, point), AroundEdges(points, point, edges), values[index], whole);
        }

        return values;
    }

    private double[] AroundFaces(Mesh mesh) {
        ReadOnlySpan<double> faces = Layer(ComponentIndexType.MeshFace);
        ReadOnlySpan<double> ngons = Layer(ComponentIndexType.MeshNgon);
        int[] corners = faces.IsEmpty && ngons.IsEmpty ? [] : mesh.Faces.ToIntArray(asTriangles: false);
        double[] sums = new double[mesh.Vertices.Count];
        int[] counts = new int[sums.Length];
        for (int face = 0; face < corners.Length / 4; face++) {
            double value = First(At(faces, face), ngons.IsEmpty ? double.NaN : At(ngons, mesh.Ngons.NgonIndexFromFaceIndex(face)));
            ReadOnlySpan<int> around = corners.AsSpan(4 * face, 4);
            foreach (int vertex in !RhinoMath.IsValidDouble(value) ? [] : around[2] == around[3] ? around[..3] : around) {
                sums[vertex] += value;
                counts[vertex]++;
            }
        }

        return [.. sums.Zip(counts, static (sum, count) => sum / count)];
    }

    private static double AroundEdges(MeshTopologyVertexList points, int point, ReadOnlySpan<double> edges) {
        int around = edges.IsEmpty || point < 0 ? 0 : points.ConnectedEdgesCount(point);
        (double sum, int count) = (0d, 0);
        for (int position = 0; position < around; position++)
            if (At(edges, points.ConnectedEdge(point, position)) is var value && RhinoMath.IsValidDouble(value))
                (sum, count) = (sum + value, count + 1);
        return sum / count;
    }

    private ReadOnlySpan<double> Layer(ComponentIndexType component) => Layers.Find(layer => layer.Component == component).Map(static layer => layer.Values).IfNone(ReadOnlyMemory<double>.Empty).Span;

    private static double At(ReadOnlySpan<double> layer, int index) => index >= 0 && index < layer.Length ? layer[index] : double.NaN;

    private static double First(params ReadOnlySpan<double> candidates) {
        foreach (double value in candidates)
            if (RhinoMath.IsValidDouble(value))
                return value;
        return double.NaN;
    }
}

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
