using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public closed record AnalysisDefinition(LocalizeStringPair Name) {
    public Option<ObjectType> SupportedTypes { get; init; }
    public Option<Func<RhinoObject, bool>> Supports { get; init; }
    public Option<bool> ShowIsoCurves { get; init; }
    public Option<Func<bool, IO<Unit>>> UserInterface { get; init; }

    public VisualAnalysisMode.AnalysisStyle Style
        => this switch {
            FalseColor => VisualAnalysisMode.AnalysisStyle.FalseColor,
            Texture => VisualAnalysisMode.AnalysisStyle.Texture,
            Wireframe => VisualAnalysisMode.AnalysisStyle.Wireframe,
        };

    public sealed record FalseColor(
        LocalizeStringPair Name, Func<RhinoObject, int, Mesh, Fin<AnalysisSamples>> Sample, Func<AnalysisPalette> Palette) : AnalysisDefinition(Name) {
        public Option<(AnalysisMeshCache Cache, Func<RhinoObject, string> Request)> Cache { get; init; }
        public Option<Action<RhinoObject, DisplayPipelineAttributes>> PrepareAttributes { get; init; }
    }

    public sealed record Texture(LocalizeStringPair Name, Action<RhinoObject, DisplayPipelineAttributes> SetUp) : AnalysisDefinition(Name);

    public sealed record Wireframe(LocalizeStringPair Name) : AnalysisDefinition(Name) {
        public Option<Action<RhinoObject, DisplayPipeline>> DrawObject { get; init; }
        public Option<Action<RhinoObject, GeometryBase, DisplayPipeline>> DrawGeometry { get; init; }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DefinedAnalysisMode<TSelf> : VisualAnalysisMode where TSelf : DefinedAnalysisMode<TSelf>, IDefined<AnalysisDefinition> {

    private readonly AnalysisDefinition _definition = TSelf.Definition;
    private readonly Atom<Option<(AnalysisPalette Palette, LengthUnit Units, Lazy<Fin<ColorLookup>> Lookup)>> _lookup =
        Atom(Option<(AnalysisPalette Palette, LengthUnit Units, Lazy<Fin<ColorLookup>> Lookup)>.None);

    public sealed override string Name => _definition.Name.Local;
    public sealed override AnalysisStyle Style => _definition.Style;
    public sealed override bool ShowIsoCurves => _definition.ShowIsoCurves.IfNone(base.ShowIsoCurves);

    public sealed override void EnableUserInterface(bool on)
        => Contain(() => _definition.UserInterface.Iter(show => ignore(Session.StartAsync(show(on).OnMainThread, nameof(EnableUserInterface)))));

    public sealed override bool ObjectSupportsAnalysisMode(RhinoObject obj)
        => Try.lift(() => obj is not null && _definition.SupportedTypes.Match(
                Some: kinds => (obj.ObjectType & kinds) is not ObjectType.None && _definition.Supports.ForAll(accept => accept(obj)),
                None: () => _definition.Supports.Match(Some: accept => accept(obj), None: () => base.ObjectSupportsAnalysisMode(obj))))
            .Run().IfFail(static error => Session.Failed(error, nameof(ObjectSupportsAnalysisMode)).Return(anything: false));

    // --- [APPEARANCE]

    protected sealed override void SetUpDisplayAttributes(RhinoObject obj, DisplayPipelineAttributes attributes)
        => Contain(() => {
            if (_definition is not AnalysisDefinition.Wireframe && obj.UsePreviewMesh)
                attributes.MeshSpecificAttributes.ShowMeshWires = true;
            switch (_definition) {
                case AnalysisDefinition.FalseColor mode:
                    attributes.ShadeVertexColors = true;
                    mode.PrepareAttributes.Iter(configure => configure(obj, attributes));
                    break;
                case AnalysisDefinition.Texture texture:
                    texture.SetUp(obj, attributes);
                    break;
            }
        });

    protected sealed override void UpdateVertexColors(RhinoObject obj, Mesh[] meshes) {
        if (_definition is AnalysisDefinition.FalseColor mode)
            _ = Try.lift(Fin<Unit> () => Painted(mode)).Run().IfFail(static error => Session.Failed(error, nameof(UpdateVertexColors)));

        Fin<Unit> Painted(AnalysisDefinition.FalseColor mode) {
            LengthUnit units = obj.Document?.ModelUnits ?? LengthUnit.None;
            AnalysisPalette palette = mode.Palette();
            Fin<AnalysisSamples> Sample(Mesh mesh, int index) => mode.Sample(obj, index, mesh);
            Fin<ColorLookup> Compile() => palette.Compile(units);

            return _lookup.Swap(held => held.Filter(row => row.Palette == palette && row.Units == units) || Some((palette, units, new Lazy<Fin<ColorLookup>>(Compile))))
                .Match(Some: static row => row.Lookup.Value, None: Compile)
                .Bind(lookup => mode.Cache.Match(
                    Some: row => row.Cache.PaintExisting(obj, meshes, row.Request(obj), Sample, lookup),
                    None: () => Calls.Each(toSeq(meshes), (mesh, index) => AnalysisField.Values(mesh, index, Sample, units)
                        .Bind(values => AnalysisMesh.Paint(mesh, values, lookup, index))).Map(static _ => unit)));
        }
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

    private static void Contain(Action call, [CallerMemberName] string operation = "")
        => _ = Try.lift(call).Run().IfFail(error => Session.Failed(error, operation));
}
