using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Collections;
using Rhino.Render;
using Rhino.UI;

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
        (double[] values, int[] counts) = AroundFaces(mesh);
        for (int index = 0; index < values.Length; index++) {
            int point = shared.IsEmpty && edges.IsEmpty ? -1 : points.TopologyVertexIndex(index);
            double face = counts.Length is 0 ? double.NaN : values[index] / counts[index];
            values[index] = factor * First(At(vertices, index), At(shared, point), AroundEdges(points, point, edges), face, whole);
        }

        return values;
    }

    private (double[] Sums, int[] Counts) AroundFaces(Mesh mesh) {
        ReadOnlySpan<double> faces = Layer(ComponentIndexType.MeshFace);
        ReadOnlySpan<double> ngons = Layer(ComponentIndexType.MeshNgon);
        int[] corners = faces.IsEmpty && ngons.IsEmpty ? [] : mesh.Faces.ToIntArray(asTriangles: false);
        double[] sums = new double[mesh.Vertices.Count];
        int[] counts = corners.Length is 0 ? [] : new int[sums.Length];
        for (int face = 0; face < corners.Length / 4; face++) {
            double value = First(At(faces, face), ngons.IsEmpty ? double.NaN : At(ngons, mesh.Ngons.NgonIndexFromFaceIndex(face)));
            ReadOnlySpan<int> around = corners.AsSpan(4 * face, 4);
            foreach (int vertex in !RhinoMath.IsValidDouble(value) ? [] : around[2] == around[3] ? around[..3] : around) {
                sums[vertex] += value;
                counts[vertex]++;
            }
        }

        return (sums, counts);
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
        => Calls.OnGeometry([shape], MeshRequest.Tessellate(shape, MeshType.Analysis, meshing).Bind(Field));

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

public closed record AnalysisDefinition(LocalizeStringPair Name) {
    public sealed record FalseColor(LocalizeStringPair Name, Func<RhinoObject, Option<MeshMeasure>> Measure) : AnalysisDefinition(Name);

    public sealed record Texture(LocalizeStringPair Name, Func<RhinoObject, Option<MeasuredTexture>> Measure) : AnalysisDefinition(Name);

    public sealed record Wireframe(LocalizeStringPair Name) : AnalysisDefinition(Name) {
        public Option<Action<RhinoObject, DisplayPipeline>> DrawObject { get; init; }
        public Option<Action<RhinoObject, GeometryBase, DisplayPipeline>> DrawGeometry { get; init; }
    }

    public Option<Func<RhinoObject, bool>> Supports { get; init; }
    public Option<Action<RhinoObject, DisplayPipelineAttributes>> SetUp { get; init; }
    public Option<bool> ShowIsoCurves { get; init; }
    public Option<Func<bool, IO<Unit>>> UserInterface { get; init; }
}

public abstract class DefinedAnalysisMode<TSelf> : VisualAnalysisMode where TSelf : DefinedAnalysisMode<TSelf>, IDefined<AnalysisDefinition> {
    private sealed record Painted(MeshMeasure Measure, Seq<double[]> Samples, MappingTag Tag);

    private sealed record Pictured(MeasuredTexture Measured, string Name);

    private readonly AnalysisDefinition _definition = TSelf.Definition;
    private readonly AtomHashMap<(uint Document, Guid Object), Painted> _painted = AtomHashMap<(uint Document, Guid Object), Painted>();
    private readonly AtomHashMap<(uint Document, Guid Object), Pictured> _pictured = AtomHashMap<(uint Document, Guid Object), Pictured>();

    protected DefinedAnalysisMode() {
        RhinoObject.AnalysisModeChanged += (_, change) => Forget(key => !change.Enabled && change.AnalysisModeId == Id && key == (change.DocumentSerialNumber, change.ObjectId));
        RhinoDoc.CloseDocument += (_, closed) => Forget(key => key.Document == closed.DocumentSerialNumber);
    }

    public sealed override string Name => _definition.Name.Local;

    public sealed override AnalysisStyle Style
        => _definition switch {
            AnalysisDefinition.FalseColor => AnalysisStyle.FalseColor,
            AnalysisDefinition.Texture => AnalysisStyle.Texture,
            AnalysisDefinition.Wireframe => AnalysisStyle.Wireframe,
        };

    public sealed override bool ShowIsoCurves => _definition.ShowIsoCurves.IfNone(base.ShowIsoCurves);

    public sealed override void EnableUserInterface(bool on)
        => Contain(() => _definition.UserInterface.Iter(show => ignore(Session.StartAsync(show(on).OnMainThread, nameof(EnableUserInterface)))));

    public sealed override bool ObjectSupportsAnalysisMode(RhinoObject obj)
        => Try.lift(() => obj is not null && _definition.Supports.Match(
                Some: accept => accept(obj),
                None: () => obj is SubDObject || base.ObjectSupportsAnalysisMode(obj)))
            .Run().IfFail(static error => Session.Failed(error, nameof(ObjectSupportsAnalysisMode)).Return(anything: false));

    // --- [APPEARANCE]

    protected sealed override void SetUpDisplayAttributes(RhinoObject obj, DisplayPipelineAttributes attributes)
        => Contain(() => {
            if (_definition is not AnalysisDefinition.Wireframe && obj.UsePreviewMesh)
                attributes.MeshSpecificAttributes.ShowMeshWires = true;

            if (_definition is AnalysisDefinition.FalseColor numbers)
                attributes.ShadeVertexColors = numbers.Measure(obj).IsSome;
            else if (_definition is AnalysisDefinition.Texture picture)
                picture.Measure(obj).Iter(measured => Shade(obj, measured, attributes));

            _definition.SetUp.Iter(configure => configure(obj, attributes));
        });

    private void Shade(RhinoObject obj, MeasuredTexture measured, DisplayPipelineAttributes attributes) {
        (uint Document, Guid Object) key = KeyOf(obj);
        _ = _pictured.Find(key).Filter(held => held.Measured == measured with {
            Channel = held.Measured.Channel,
            FollowsMaterial = held.Measured.FollowsMaterial,
            Placement = held.Measured.Placement,
        }).Match(
            Some: static held => Fin.Succ(held.Name),
            None: () => measured.Load().Map(name => Discard(key).Return(_pictured.AddOrUpdate(key, new Pictured(measured, name))).Return(name)))
            .Bind(name => measured.Shade(obj, attributes, name))
            .IfFail(static error => Session.Failed(error, nameof(SetUpDisplayAttributes)));
    }

    protected sealed override void UpdateVertexColors(RhinoObject obj, Mesh[] meshes)
        => Contain(() => Optional(_definition as AnalysisDefinition.FalseColor).Bind(mode => mode.Measure(obj)).Iter(measure => Paint(obj, toSeq(meshes), measure)));

    private void Paint(RhinoObject obj, Seq<Mesh> meshes, MeshMeasure measure) {
        (uint Document, Guid Object) key = KeyOf(obj);
        Option<Painted> previous = _painted.Find(key);
        Option<Painted> held = previous.Filter(last =>
            last.Samples.Count == meshes.Count && meshes.ForAll(mesh => mesh.VertexColors.Tag.CompareTo(last.Tag) is 0));
        if (held.Exists(last => last.Measure == measure))
            return;

        Fin<Seq<double[]>> sampled = held.Filter(last => last.Measure == measure with { Colors = last.Measure.Colors })
            .Match(Some: static last => Fin.Succ(last.Samples), None: () => Session.Run(measure.Read(meshes)));
        _ = sampled.Match(
            Succ: samples => measure.Colors.Paint(meshes.Zip(samples, static (mesh, values) => (mesh, values)).Strict()).Map(_ => {
                MappingTag tag = new() {
                    Id = Id, MappingCRC = unchecked((uint)HashCode.Combine(obj.RuntimeSerialNumber, measure)), MeshTransform = Transform.Identity,
                };
                Painted next = new(measure, samples, tag);
                return meshes.Iter(mesh => { mesh.VertexColors.Tag = tag; })
                    .Return(ignore(_painted.SwapKey(key, current => current == previous ? Some(next) : current)));
            }),
            Fail: error => {
                _ = Session.Failed(error, nameof(UpdateVertexColors));
                _ = _painted.SwapKey(key, current => current == previous ? None : current);
                return measure.Colors.Paint(meshes.Map(static mesh => (mesh, Enumerable.Repeat(double.NaN, mesh.Vertices.Count).ToArray())).Strict());
            }).IfFail(static error => Session.Failed(error, nameof(UpdateVertexColors)));
    }

    // --- [DRAWING]

    protected sealed override void DrawCurveObject(CurveObject curve, DisplayPipeline pipeline) => Draw(curve, pipeline);
    protected sealed override void DrawBrepObject(BrepObject brep, DisplayPipeline pipeline) => Draw(brep, pipeline);
    protected sealed override void DrawExtrusionObject(ExtrusionObject extrusion, DisplayPipeline pipeline) => Draw(extrusion, pipeline);
    protected sealed override void DrawMeshObject(MeshObject mesh, DisplayPipeline pipeline) => Draw(mesh, pipeline);
    protected sealed override void DrawSubDObject(SubDObject subd, DisplayPipeline pipeline) => Draw(subd, pipeline);
    protected sealed override void DrawPointObject(PointObject point, DisplayPipeline pipeline) => Draw(point, pipeline);
    protected sealed override void DrawPointCloudObject(PointCloudObject pointCloud, DisplayPipeline pipeline) => Draw(pointCloud, pipeline);
    protected sealed override void DrawMesh(RhinoObject obj, Mesh mesh, DisplayPipeline pipeline) => Draw(obj, pipeline, mesh);
    protected sealed override void DrawNurbsCurve(RhinoObject obj, NurbsCurve curve, DisplayPipeline pipeline) => Draw(obj, pipeline, curve);
    protected sealed override void DrawNurbsSurface(RhinoObject obj, NurbsSurface surface, DisplayPipeline pipeline) => Draw(obj, pipeline, surface);

    private void Draw(RhinoObject obj, DisplayPipeline pipeline, GeometryBase? geometry = null, [CallerMemberName] string operation = "")
        => Contain(() => {
            if (_definition is AnalysisDefinition.Wireframe mode) {
                if (geometry is not null)
                    mode.DrawGeometry.Iter(draw => draw(obj, geometry, pipeline));
                else if (mode.DrawObject.IsSome)
                    mode.DrawObject.Iter(draw => draw(obj, pipeline));
                else if (obj is CurveObject curve)
                    base.DrawCurveObject(curve, pipeline);
            }
        }, operation);

    // --- [RELEASE]

    private static (uint Document, Guid Object) KeyOf(RhinoObject obj) => (Conversions.Unset(Conversions.Serial(obj.Document)), obj.Id);

    private void Forget(Func<(uint Document, Guid Object), bool> leaves)
        => Contain(() => (toSeq(_painted.Keys) + toSeq(_pictured.Keys)).Filter(leaves).Distinct().Strict().Iter(key => Discard(key)));

    private Unit Discard((uint Document, Guid Object) key) {
        _ = _pictured.Find(key).Iter(static held => ignore(TextureCache.Remove(held.Name)));
        _ = _pictured.Remove(key);
        return _painted.Remove(key);
    }

    private static void Contain(Action call, [CallerMemberName] string operation = "")
        => _ = Try.lift(call).Run().IfFail(error => Session.Failed(error, operation));
}
