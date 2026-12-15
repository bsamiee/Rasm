using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public closed record AnalysisDefinition {
    private AnalysisDefinition(LocalizeStringPair name) => Name = name;

    public LocalizeStringPair Name { get; }
    public Option<Func<RhinoObject, bool>> Supports { get; init; }
    public Option<bool> ShowIsoCurves { get; init; }
    public Option<Func<bool, IO<Unit>>> UserInterface { get; init; }

    public VisualAnalysisMode.AnalysisStyle Style
        => this switch {
            FalseColor => VisualAnalysisMode.AnalysisStyle.FalseColor,
            Texture => VisualAnalysisMode.AnalysisStyle.Texture,
            Wireframe => VisualAnalysisMode.AnalysisStyle.Wireframe,
        };

    internal Action<RhinoObject, DisplayPipelineAttributes> Prepared
        => this switch {
            FalseColor => static (_, attributes) => attributes.ShadeVertexColors = true,
            Texture { SetUp: var setUp } => (found, attributes) => setUp(found)(attributes),
            Wireframe => static (_, _) => { },
        };

    public sealed record FalseColor(LocalizeStringPair Name, Action<RhinoObject, int, Mesh, Span<double>> Measure, Func<FalseColorScale> Scale) : AnalysisDefinition(Name);

    public sealed record Texture(LocalizeStringPair Name, Func<RhinoObject, Action<DisplayPipelineAttributes>> SetUp) : AnalysisDefinition(Name);

    public sealed record Wireframe(LocalizeStringPair Name) : AnalysisDefinition(Name) {
        public Option<Action<RhinoObject, DisplayPipeline>> DrawObject { get; init; }
        public Option<Action<RhinoObject, GeometryBase, DisplayPipeline>> DrawGeometry { get; init; }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DefinedAnalysisMode<TSelf> : VisualAnalysisMode where TSelf : DefinedAnalysisMode<TSelf>, IDefined<AnalysisDefinition> {

    // --- [STATE]

    private readonly AnalysisDefinition _definition;
    private readonly Action<CurveObject, DisplayPipeline> _drawCurve;
    private readonly Action<RhinoObject, DisplayPipeline> _drawObject;
    private readonly Action<RhinoObject, GeometryBase, DisplayPipeline> _drawGeometry;
    private readonly Atom<Option<(FalseColorScale Scale, Fin<Func<double, Color>> Table)>> _table = Atom(Option<(FalseColorScale Scale, Fin<Func<double, Color>> Table)>.None);

    protected DefinedAnalysisMode() {
        _definition = TSelf.Definition;
        Option<AnalysisDefinition.Wireframe> wires = _definition switch {
            AnalysisDefinition.Wireframe wireframe => Some(wireframe),
            AnalysisDefinition.FalseColor or AnalysisDefinition.Texture => None,
        };
        Option<Action<RhinoObject, DisplayPipeline>> drawObject = wires.Bind(static held => held.DrawObject);
        _drawCurve = drawObject.Match<Action<CurveObject, DisplayPipeline>>(Some: static draw => draw, None: () => base.DrawCurveObject);
        _drawObject = drawObject.IfNone(static (_, _) => { });
        _drawGeometry = wires.Bind(static held => held.DrawGeometry).IfNone(static (_, _, _) => { });
    }

    // --- [DEFINITIONS]

    public sealed override string Name => _definition.Name.Local;
    public sealed override AnalysisStyle Style => _definition.Style;
    public sealed override bool ShowIsoCurves => _definition.ShowIsoCurves.IfNone(base.ShowIsoCurves);

    public sealed override void EnableUserInterface(bool on) => _definition.UserInterface.Iter(show => Session.Run(show(on), nameof(EnableUserInterface)));

    public sealed override bool ObjectSupportsAnalysisMode(RhinoObject obj) => _definition.Supports.Match(Some: supports => supports(obj), None: () => base.ObjectSupportsAnalysisMode(obj));

    // --- [APPEARANCE]

    protected sealed override void SetUpDisplayAttributes(RhinoObject obj, DisplayPipelineAttributes attributes) => _definition.Prepared(obj, attributes);

    protected sealed override void UpdateVertexColors(RhinoObject obj, Mesh[] meshes)
        => _ = (_definition switch {
            AnalysisDefinition.FalseColor mode => Tabulated(mode.Scale()).Map(color => Colored(mode, obj, meshes, color)),
            AnalysisDefinition.Texture or AnalysisDefinition.Wireframe => Fin.Succ(unit),
        }).IfFail(static error => Session.Failed(error, nameof(UpdateVertexColors)));

    private Fin<Func<double, Color>> Tabulated(FalseColorScale scale)
        => _table.Swap(held => held.Filter(row => row.Scale == scale) || Some((Scale: scale, Table: scale.Tabulate())))
            .Match(Some: static row => row.Table, None: scale.Tabulate);

    private static Unit Colored(AnalysisDefinition.FalseColor mode, RhinoObject obj, Mesh[] meshes, Func<double, Color> color)
        => toSeq(meshes.Index()).Iter(row => Optional(row.Item).Iter(mesh => {
            double[] values = new double[mesh.Vertices.Count];
            mode.Measure(obj, row.Index, mesh, values);
            _ = mesh.VertexColors.SetColors(System.Array.ConvertAll(values, color.Invoke));
        }));

    // --- [DRAWING]

    protected sealed override void DrawCurveObject(CurveObject curve, DisplayPipeline pipeline) => _drawCurve(curve, pipeline);

    protected sealed override void DrawBrepObject(BrepObject brep, DisplayPipeline pipeline) => _drawObject(brep, pipeline);

    protected sealed override void DrawExtrusionObject(ExtrusionObject extrusion, DisplayPipeline pipeline) => _drawObject(extrusion, pipeline);

    protected sealed override void DrawMeshObject(MeshObject mesh, DisplayPipeline pipeline) => _drawObject(mesh, pipeline);

    protected sealed override void DrawSubDObject(SubDObject subd, DisplayPipeline pipeline) => _drawObject(subd, pipeline);

    protected sealed override void DrawPointObject(PointObject point, DisplayPipeline pipeline) => _drawObject(point, pipeline);

    protected sealed override void DrawPointCloudObject(PointCloudObject pointCloud, DisplayPipeline pipeline) => _drawObject(pointCloud, pipeline);

    protected sealed override void DrawMesh(RhinoObject obj, Mesh mesh, DisplayPipeline pipeline) => _drawGeometry(obj, mesh, pipeline);

    protected sealed override void DrawNurbsCurve(RhinoObject obj, NurbsCurve curve, DisplayPipeline pipeline) => _drawGeometry(obj, curve, pipeline);

    protected sealed override void DrawNurbsSurface(RhinoObject obj, NurbsSurface surface, DisplayPipeline pipeline) => _drawGeometry(obj, surface, pipeline);
}
