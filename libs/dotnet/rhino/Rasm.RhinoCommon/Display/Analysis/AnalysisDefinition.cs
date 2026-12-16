using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public closed record AnalysisDefinition(LocalizeStringPair Name) {
    public Option<Func<RhinoObject, bool>> Supports { get; init; }
    public Option<bool> ShowIsoCurves { get; init; }
    public Option<Func<bool, IO<Unit>>> UserInterface { get; init; }

    public VisualAnalysisMode.AnalysisStyle Style
        => this switch {
            FalseColor => VisualAnalysisMode.AnalysisStyle.FalseColor,
            Texture => VisualAnalysisMode.AnalysisStyle.Texture,
            Wireframe => VisualAnalysisMode.AnalysisStyle.Wireframe,
        };

    public sealed record FalseColor(LocalizeStringPair Name, Action<RhinoObject, int, Mesh, Span<double>> Measure, Func<FalseColorScale> Scale) : AnalysisDefinition(Name) {
        internal Fin<Unit> Paint(RhinoObject obj, Mesh mesh, int index, Func<double, Color> color)
            => Try.lift(() => {
                double[] values = new double[mesh.Vertices.Count];
                Measure(obj, index, mesh, values);
                return mesh.VertexColors.SetColors(System.Array.ConvertAll(values, color.Invoke));
            }).Run().Bind(accepted => Fault.Unless(accepted, RhinoReason.Declined, obj.Id, index));
    }

    public sealed record Texture(LocalizeStringPair Name, Action<RhinoObject, DisplayPipelineAttributes> SetUp) : AnalysisDefinition(Name);

    public sealed record Wireframe(LocalizeStringPair Name) : AnalysisDefinition(Name) {
        public Option<Action<RhinoObject, DisplayPipeline>> DrawObject { get; init; }
        public Option<Action<RhinoObject, GeometryBase, DisplayPipeline>> DrawGeometry { get; init; }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DefinedAnalysisMode<TSelf> : VisualAnalysisMode where TSelf : DefinedAnalysisMode<TSelf>, IDefined<AnalysisDefinition> {

    // --- [STATE]

    private readonly AnalysisDefinition _definition;
    private readonly Action<RhinoObject, DisplayPipelineAttributes> _prepare;
    private readonly Action<CurveObject, DisplayPipeline> _curve;
    private readonly Action<RhinoObject, DisplayPipeline> _object;
    private readonly Action<RhinoObject, GeometryBase, DisplayPipeline> _geometry;
    private readonly Atom<Option<(FalseColorScale Scale, Lazy<Fin<Func<double, Color>>> Table)>> _table =
        Atom(Option<(FalseColorScale Scale, Lazy<Fin<Func<double, Color>>> Table)>.None);

    protected DefinedAnalysisMode() {
        _definition = TSelf.Definition;
        _prepare = _definition switch {
            AnalysisDefinition.FalseColor => static (_, attributes) => attributes.ShadeVertexColors = true,
            AnalysisDefinition.Texture texture => texture.SetUp,
            AnalysisDefinition.Wireframe => base.SetUpDisplayAttributes,
        };
        Option<AnalysisDefinition.Wireframe> wires = Optional(_definition as AnalysisDefinition.Wireframe);
        Option<Action<RhinoObject, DisplayPipeline>> draw = wires.Bind(static mode => mode.DrawObject);
        _curve = draw.Match<Action<CurveObject, DisplayPipeline>>(Some: static action => action, None: () => base.DrawCurveObject);
        _object = draw.IfNone(static (_, _) => { });
        _geometry = wires.Bind(static mode => mode.DrawGeometry).IfNone(static (_, _, _) => { });
    }

    // --- [DEFINITIONS]

    public sealed override string Name => _definition.Name.Local;
    public sealed override AnalysisStyle Style => _definition.Style;
    public sealed override bool ShowIsoCurves => _definition.ShowIsoCurves.IfNone(base.ShowIsoCurves);

    public sealed override void EnableUserInterface(bool on) => _definition.UserInterface.Iter(show => Session.Run(show(on), nameof(EnableUserInterface)));

    public sealed override bool ObjectSupportsAnalysisMode(RhinoObject obj)
        => _definition.Supports.Match(Some: supports => supports(obj), None: () => base.ObjectSupportsAnalysisMode(obj));

    // --- [APPEARANCE]

    protected sealed override void SetUpDisplayAttributes(RhinoObject obj, DisplayPipelineAttributes attributes) => _prepare(obj, attributes);

    protected sealed override void UpdateVertexColors(RhinoObject obj, Mesh[] meshes)
        => _ = (_definition switch {
            AnalysisDefinition.FalseColor mode => Try.lift(mode.Scale).Run().Bind(Tabulated)
                .Bind(color => Products.Each(toSeq(meshes), (mesh, index) => mesh is null
                    ? Fin.Fail<Unit>(Fault.Of(RhinoReason.Missing, obj.Id, index))
                    : mode.Paint(obj, mesh, index, color))).Map(static _ => unit),
            AnalysisDefinition.Texture or AnalysisDefinition.Wireframe => Fin.Succ(unit),
        }).IfFail(static error => Session.Failed(error, nameof(UpdateVertexColors)));

    private Fin<Func<double, Color>> Tabulated(FalseColorScale scale)
        => _table.Swap(held => held.Filter(row => row.Scale == scale) || Some((Scale: scale, Table: new Lazy<Fin<Func<double, Color>>>(scale.Tabulate))))
            .Match(Some: static row => row.Table.Value, None: scale.Tabulate);

    // --- [DRAWING]

    protected sealed override void DrawCurveObject(CurveObject curve, DisplayPipeline pipeline) => _curve(curve, pipeline);

    protected sealed override void DrawBrepObject(BrepObject brep, DisplayPipeline pipeline) => _object(brep, pipeline);

    protected sealed override void DrawExtrusionObject(ExtrusionObject extrusion, DisplayPipeline pipeline) => _object(extrusion, pipeline);

    protected sealed override void DrawMeshObject(MeshObject mesh, DisplayPipeline pipeline) => _object(mesh, pipeline);

    protected sealed override void DrawSubDObject(SubDObject subd, DisplayPipeline pipeline) => _object(subd, pipeline);

    protected sealed override void DrawPointObject(PointObject point, DisplayPipeline pipeline) => _object(point, pipeline);

    protected sealed override void DrawPointCloudObject(PointCloudObject pointCloud, DisplayPipeline pipeline) => _object(pointCloud, pipeline);

    protected sealed override void DrawMesh(RhinoObject obj, Mesh mesh, DisplayPipeline pipeline) => _geometry(obj, mesh, pipeline);

    protected sealed override void DrawNurbsCurve(RhinoObject obj, NurbsCurve curve, DisplayPipeline pipeline) => _geometry(obj, curve, pipeline);

    protected sealed override void DrawNurbsSurface(RhinoObject obj, NurbsSurface surface, DisplayPipeline pipeline) => _geometry(obj, surface, pipeline);
}
