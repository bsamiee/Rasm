using Rasm.RhinoCommon.Documents;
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

    public sealed record FalseColor(LocalizeStringPair Name, Action<RhinoObject, int, Mesh, Span<double>> Measure, Func<FalseColorScale> Scale) : AnalysisDefinition(Name) {
        public Option<Func<AnalysisPalette>> Palette { get; init; }
        public Option<Func<RhinoObject, int, Mesh, Fin<AnalysisSamples>>> Sample { get; init; }
        public Option<AnalysisMeshCache> Cache { get; init; }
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

    // --- [STATE]

    private readonly AnalysisDefinition _definition;
    private readonly Action<RhinoObject, DisplayPipelineAttributes> _prepare;
    private readonly Action<CurveObject, DisplayPipeline> _curve;
    private readonly Action<RhinoObject, DisplayPipeline> _object;
    private readonly Action<RhinoObject, GeometryBase, DisplayPipeline> _geometry;
    private readonly Atom<Option<(AnalysisPalette Palette, Lazy<Fin<ColorLookup>> Lookup)>> _lookup =
        Atom(Option<(AnalysisPalette Palette, Lazy<Fin<ColorLookup>> Lookup)>.None);

    protected DefinedAnalysisMode() {
        _definition = TSelf.Definition;
        _prepare = _definition switch {
            AnalysisDefinition.FalseColor mode => (obj, attributes) => {
                attributes.ShadeVertexColors = true;
                if (obj.UsePreviewMesh)
                    attributes.MeshSpecificAttributes.ShowMeshWires = true;
                mode.PrepareAttributes.Iter(configure => configure(obj, attributes));
            },
            AnalysisDefinition.Texture texture => (obj, attributes) => {
                if (obj.UsePreviewMesh)
                    attributes.MeshSpecificAttributes.ShowMeshWires = true;
                texture.SetUp(obj, attributes);
            },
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

    public sealed override void EnableUserInterface(bool on)
        => _definition.UserInterface.Iter(show => Contain(() => ignore(Session.StartAsync(show(on).OnMainThread, nameof(EnableUserInterface))), nameof(EnableUserInterface)));

    public sealed override bool ObjectSupportsAnalysisMode(RhinoObject obj)
        => Try.lift(() => obj is not null && _definition.SupportedTypes.Match(
                Some: kinds => (obj.ObjectType & kinds) is not ObjectType.None && _definition.Supports.ForAll(accept => accept(obj)),
                None: () => _definition.Supports.Match(Some: accept => accept(obj), None: () => base.ObjectSupportsAnalysisMode(obj))))
            .Run()
            .IfFail(static error => Session.Failed(error, nameof(ObjectSupportsAnalysisMode)).Return(anything: false));

    // --- [APPEARANCE]

    protected sealed override void SetUpDisplayAttributes(RhinoObject obj, DisplayPipelineAttributes attributes)
        => Contain(() => _prepare(obj, attributes), nameof(SetUpDisplayAttributes));

    protected sealed override void UpdateVertexColors(RhinoObject obj, Mesh[] meshes) {
        _ = Try.lift(Fin<Unit> () => _definition switch {
            AnalysisDefinition.FalseColor mode => Painted(mode),
            AnalysisDefinition.Texture or AnalysisDefinition.Wireframe => unit,
        }).Run().IfFail(static error => Session.Failed(error, nameof(UpdateVertexColors)));

        Fin<Unit> Painted(AnalysisDefinition.FalseColor mode) {
            AnalysisPalette palette = mode.Palette.Match(Some: static read => read(), None: () => new AnalysisPalette.Continuous(mode.Scale()));
            Func<Mesh, int, Fin<AnalysisSamples>> sample = mode.Sample.Match<Func<Mesh, int, Fin<AnalysisSamples>>>(
                Some: read => (mesh, index) => read(obj, index, mesh),
                None: () => (_, _) => new AnalysisSamples.Computed((mesh, index, destination) => mode.Measure(obj, index, mesh, destination)));
            LengthUnit units = obj.Document?.ModelUnits ?? LengthUnit.None;
            return _lookup.Swap(held => held.Filter(row => row.Palette == palette) || Some((Palette: palette, Lookup: new Lazy<Fin<ColorLookup>>(palette.Compile))))
                .Match<Fin<ColorLookup>>(Some: static row => row.Lookup.Value, None: palette.Compile)
                .Bind<Unit>(lookup => mode.Cache.Match(
                    Some: cache => cache.PaintExisting(obj, meshes, mode.Name.English, sample, lookup),
                    None: () => Calls.Each(toSeq(meshes), (mesh, index) => PaintPart(mesh, index, lookup)).Map(static _ => unit)));

            Fin<Unit> PaintPart(Mesh? mesh, int index, ColorLookup lookup) => mesh switch {
                null => Fault.Of(RhinoReason.Missing, obj.Id, index),
                { Vertices.Count: 0 } => unit,
                _ => sample(mesh, index).Bind(field => field.ValuesFor(mesh, index, units))
                    .Bind(values => AnalysisMeshOps.Paint(mesh, values, lookup, (obj.Id, index))),
            };
        }
    }

    // --- [DRAWING]

    protected sealed override void DrawCurveObject(CurveObject curve, DisplayPipeline pipeline) => Contain(() => _curve(curve, pipeline), nameof(DrawCurveObject));

    protected sealed override void DrawBrepObject(BrepObject brep, DisplayPipeline pipeline) => Contain(() => _object(brep, pipeline), nameof(DrawBrepObject));

    protected sealed override void DrawExtrusionObject(ExtrusionObject extrusion, DisplayPipeline pipeline) => Contain(() => _object(extrusion, pipeline), nameof(DrawExtrusionObject));

    protected sealed override void DrawMeshObject(MeshObject mesh, DisplayPipeline pipeline) => Contain(() => _object(mesh, pipeline), nameof(DrawMeshObject));

    protected sealed override void DrawSubDObject(SubDObject subd, DisplayPipeline pipeline) => Contain(() => _object(subd, pipeline), nameof(DrawSubDObject));

    protected sealed override void DrawPointObject(PointObject point, DisplayPipeline pipeline) => Contain(() => _object(point, pipeline), nameof(DrawPointObject));

    protected sealed override void DrawPointCloudObject(PointCloudObject pointCloud, DisplayPipeline pipeline) => Contain(() => _object(pointCloud, pipeline), nameof(DrawPointCloudObject));

    protected sealed override void DrawMesh(RhinoObject obj, Mesh mesh, DisplayPipeline pipeline) => Contain(() => _geometry(obj, mesh, pipeline), nameof(DrawMesh));

    protected sealed override void DrawNurbsCurve(RhinoObject obj, NurbsCurve curve, DisplayPipeline pipeline) => Contain(() => _geometry(obj, curve, pipeline), nameof(DrawNurbsCurve));

    protected sealed override void DrawNurbsSurface(RhinoObject obj, NurbsSurface surface, DisplayPipeline pipeline) => Contain(() => _geometry(obj, surface, pipeline), nameof(DrawNurbsSurface));

    private static void Contain(Action call, string operation)
        => _ = Try.lift(call).Run().IfFail(error => Session.Failed(error, operation));
}
