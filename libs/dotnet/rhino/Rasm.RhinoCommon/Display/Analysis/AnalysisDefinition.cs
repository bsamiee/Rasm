using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.UI;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record AnalysisDefinition(LocalizeStringPair Name) {
    public sealed record FalseColor(LocalizeStringPair Name, Func<RhinoObject, Option<MeshMeasure>> Measure) : AnalysisDefinition(Name);

    public sealed record Texture(LocalizeStringPair Name, Func<RhinoObject, Option<MeasuredPlane>> Measure) : AnalysisDefinition(Name);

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

    private sealed record Pictured(MeasuredPlane Plane, Option<string> Texture);

    private readonly AnalysisDefinition _definition = TSelf.Definition;
    private readonly AtomHashMap<(uint Document, Guid Object), Painted> _painted = AtomHashMap<(uint Document, Guid Object), Painted>();
    private readonly AtomHashMap<(uint Document, Guid Object), Pictured> _pictured = AtomHashMap<(uint Document, Guid Object), Pictured>();
    private readonly Atom<uint> _loaded = Atom(0u);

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
                picture.Measure(obj).Iter(plane => Shade(obj, plane, attributes));

            _definition.SetUp.Iter(configure => configure(obj, attributes));
        });

    private void Shade(RhinoObject obj, MeasuredPlane plane, DisplayPipelineAttributes attributes) {
        (uint Document, Guid Object) key = KeyOf(obj);
        Pictured shown = _pictured.Find(key).Filter(held => held.Plane == plane with {
            Channel = held.Plane.Channel,
            FollowsMaterial = held.Plane.FollowsMaterial,
            Placement = held.Plane.Placement,
        }).IfNone(() => {
            Pictured fresh = new(plane, plane.Load(string.Create(CultureInfo.InvariantCulture, $"{Id:N}-{_loaded.Swap(static count => unchecked(count + 1))}")).Match(
                Succ: static name => Some(name),
                Fail: static error => Session.Failed(error, nameof(SetUpDisplayAttributes)).Return(Option<string>.None)));
            return Discard(key).Return(_pictured.AddOrUpdate(key, fresh)).Return(fresh);
        });
        _ = shown.Texture.Iter(name => ignore(plane.Shade(obj, attributes, name).ThrowIfFail()));
    }

    protected sealed override void UpdateVertexColors(RhinoObject obj, Mesh[] meshes)
        => Contain(() => Optional(_definition as AnalysisDefinition.FalseColor).Bind(mode => mode.Measure(obj)).Iter(measure => Paint(obj, toSeq(meshes), measure)));

    private void Paint(RhinoObject obj, Seq<Mesh> meshes, MeshMeasure measure) {
        (uint Document, Guid Object) key = KeyOf(obj);
        Option<Painted> held = _painted.Find(key).Filter(last =>
            last.Samples.Count == meshes.Count && meshes.ForAll(mesh => mesh.VertexColors.Tag.CompareTo(last.Tag) is 0));
        if (held.Exists(last => last.Measure == measure))
            return;

        Seq<double[]> samples = held.Filter(last => last.Measure == measure with { Colors = last.Measure.Colors }).Map(static last => last.Samples)
            .IfNone(() => Session.Run(measure.Read(meshes)).IfFail(error => Session.Failed(error, nameof(UpdateVertexColors))
                .Return(meshes.Map(static mesh => Enumerable.Repeat(double.NaN, mesh.Vertices.Count).ToArray()).Strict())));
        MappingTag tag = new() {
            Id = Id, MappingCRC = unchecked((uint)HashCode.Combine(obj.RuntimeSerialNumber, measure)), MeshTransform = Transform.Identity,
        };
        _ = _painted.AddOrUpdate(key, new Painted(measure, samples, tag));
        _ = measure.Colors.Paint(meshes.Zip(samples, static (mesh, values) => (mesh, values)).Strict()).IfFail(static error => Session.Failed(error, nameof(UpdateVertexColors)));
        _ = meshes.Iter(mesh => { mesh.VertexColors.Tag = tag; });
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
        => Contain(() => (toSeq(_painted.Keys) + toSeq(_pictured.Keys)).Filter(leaves).Strict().Iter(Discard));

    private Unit Discard((uint Document, Guid Object) key) {
        _ = _pictured.Find(key).Bind(static held => held.Texture).Iter(static name => ignore(TextureCache.Remove(name)));
        _ = _pictured.Remove(key);
        return _painted.Remove(key);
    }

    private static void Contain(Action call, [CallerMemberName] string operation = "")
        => _ = Try.lift(call).Run().IfFail(error => Session.Failed(error, operation));
}
