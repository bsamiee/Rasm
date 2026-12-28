using System.Drawing;
using System.Runtime.CompilerServices;
using BitFaster.Caching.Lru;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record AnalysisDefinition(LocalizeStringPair Name) {
    public sealed record FalseColor(
        LocalizeStringPair Name, Func<RhinoObject, int, Mesh, Fin<AnalysisSamples>> Sample, Func<AnalysisPalette> Palette) : AnalysisDefinition(Name) {
        public Option<Func<RhinoObject, string>> CacheKey { get; init; }
        public int CachedObjects { get; init; } = 64;
        public Option<Action<RhinoObject, DisplayPipelineAttributes>> PrepareAttributes { get; init; }
    }

    public sealed record Texture(LocalizeStringPair Name, Action<RhinoObject, DisplayPipelineAttributes> SetUp) : AnalysisDefinition(Name);

    public sealed record Wireframe(LocalizeStringPair Name) : AnalysisDefinition(Name) {
        public Option<Action<RhinoObject, DisplayPipeline>> DrawObject { get; init; }
        public Option<Action<RhinoObject, GeometryBase, DisplayPipeline>> DrawGeometry { get; init; }
    }

    public Option<Func<RhinoObject, bool>> Supports { get; init; }
    public Option<bool> ShowIsoCurves { get; init; }
    public Option<Func<bool, IO<Unit>>> UserInterface { get; init; }

    public VisualAnalysisMode.AnalysisStyle Style
        => this switch {
            FalseColor => VisualAnalysisMode.AnalysisStyle.FalseColor,
            Texture => VisualAnalysisMode.AnalysisStyle.Texture,
            Wireframe => VisualAnalysisMode.AnalysisStyle.Wireframe,
        };
}

public abstract class DefinedAnalysisMode<TSelf> : VisualAnalysisMode where TSelf : DefinedAnalysisMode<TSelf>, IDefined<AnalysisDefinition> {
    private readonly record struct SampleKey(uint Object, uint Geometry, int Parts, int Vertices, LengthUnit Units, string Request);

    private readonly AnalysisDefinition _definition = TSelf.Definition;
    private readonly ClassicLru<SampleKey, ImmutableArray<double[]>> _samples;
    private readonly Atom<Option<(AnalysisPalette Palette, LengthUnit Units, Lazy<Fin<Func<double, Color>>> Colors)>> _colors =
        Atom(Option<(AnalysisPalette Palette, LengthUnit Units, Lazy<Fin<Func<double, Color>>> Colors)>.None);

    protected DefinedAnalysisMode()
        => _samples = new(int.Max(3, _definition is AnalysisDefinition.FalseColor { CachedObjects: var kept } ? kept : 0));

    public sealed override string Name => _definition.Name.Local;
    public sealed override AnalysisStyle Style => _definition.Style;
    public sealed override bool ShowIsoCurves => _definition.ShowIsoCurves.IfNone(base.ShowIsoCurves);

    public sealed override void EnableUserInterface(bool on)
        => Contain(() => _definition.UserInterface.Iter(show => ignore(Session.StartAsync(show(on).OnMainThread, nameof(EnableUserInterface)))));

    public sealed override bool ObjectSupportsAnalysisMode(RhinoObject obj)
        => Try.lift(() => obj is not null && _definition.Supports.Match(Some: accept => accept(obj), None: () => base.ObjectSupportsAnalysisMode(obj)))
            .Run().IfFail(static error => Session.Failed(error, nameof(ObjectSupportsAnalysisMode)).Return(anything: false));

    // --- [APPEARANCE]

    protected sealed override void SetUpDisplayAttributes(RhinoObject obj, DisplayPipelineAttributes attributes)
        => Contain(() => {
            if (_definition is not AnalysisDefinition.Wireframe && obj.UsePreviewMesh)
                attributes.MeshSpecificAttributes.ShowMeshWires = true;

            if (_definition is AnalysisDefinition.FalseColor mode) {
                attributes.ShadeVertexColors = true;
                mode.PrepareAttributes.Iter(configure => configure(obj, attributes));
            } else if (_definition is AnalysisDefinition.Texture texture)
                texture.SetUp(obj, attributes);
        });

    protected sealed override void UpdateVertexColors(RhinoObject obj, Mesh[] meshes) {
        if (_definition is AnalysisDefinition.FalseColor mode)
            _ = Try.lift(Fin<Unit> () => Painted(mode)).Run().IfFail(static error => Session.Failed(error, nameof(UpdateVertexColors)));

        Fin<Unit> Painted(AnalysisDefinition.FalseColor mode) {
            LengthUnit units = obj.Document?.ModelUnits ?? LengthUnit.None;
            Seq<Mesh> parts = toSeq(meshes);
            Fin<ImmutableArray<double[]>> Measured()
                => Calls.Each(parts, (mesh, index) => AnalysisField.Values(mesh, index, (part, at) => mode.Sample(obj, at, part), units))
                    .Map(static samples => samples.ToImmutableArray());

            Fin<ImmutableArray<double[]>> Kept(string request) {
                SampleKey key = new(obj.RuntimeSerialNumber, parts.Fold(obj.Geometry.DataCRC(0u), static (crc, mesh) => mesh.DataCRC(crc)),
                    parts.Count, parts.Sum(static mesh => mesh.Vertices.Count), units, request);
                return _samples.TryGet(key, out ImmutableArray<double[]> held) ? held : Measured().Map(fresh => _samples.GetOrAdd(key, _ => fresh));
            }

            return from colors in Tabulated(mode.Palette(), units)
                   from samples in mode.CacheKey.Match(Some: request => Kept(request(obj)), None: Measured)
                   from painted in AnalysisField.Paint(parts, samples, colors)
                   select painted;
        }
    }

    private Fin<Func<double, Color>> Tabulated(AnalysisPalette palette, LengthUnit units)
        => _colors.Swap(held => held.Exists(row => row.Palette == palette && row.Units == units)
                ? held : Some((palette, units, new Lazy<Fin<Func<double, Color>>>(() => palette.Tabulate(units)))))
            .Match(Some: static row => row.Colors.Value, None: () => palette.Tabulate(units));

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
