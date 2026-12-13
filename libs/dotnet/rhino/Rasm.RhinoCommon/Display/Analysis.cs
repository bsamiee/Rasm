using System.Drawing;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.UI;
using Wacton.Unicolour;
using SuperLinq;

namespace Rasm.RhinoCommon.Display;

// --- [TYPES] ---------------------------------------------------------------------------

public delegate double VertexMeasure(RhinoObject obj, int meshIndex, Mesh mesh, int vertex);

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FalseColorScale(Interval Range, Seq<ColorStop> Stops) {

    // --- [TABLES]

    public Option<Func<double, Color>> Tabulate()
        => from ordered in Conversions.Present(!Stops.IsEmpty && Range.IsValid, Stops).Map(static stops => stops.OrderBy(static stop => stop.Position).ToArray())
           let positions = ordered.Select(static stop => stop.Position).ToArray()
           let table = Enumerable.Range(0, byte.MaxValue + 1).Select(texel => Sampled(ordered, positions, texel / (double)byte.MaxValue)).ToArray()
           select fun((double value) => {
               double fraction = Range.NormalizedParameterAt(value);
               return double.IsNaN(fraction) ? Color.Transparent : table[(int)Math.Round(double.Clamp(fraction, 0d, 1d) * byte.MaxValue, MidpointRounding.ToEven)];
           });

    // --- [LEGEND]

    public IO<Unit> Legend(string heading, int rows, Func<double, string> label)
        => from color in IO.lift(Tabulate().ToFin(Fault.Of(RhinoReason.Missing, Stops)))
           let fractions = toSeq(Enumerable.Range(0, int.Max(rows, 2))).Map(row => row / (double)(int.Max(rows, 2) - 1)).Strict()
           from shown in OperatingSystem.IsMacOSVersionAtLeast(27)
               ? Hosts.Show(new WidgetBinding<Unit>(IO.pure(unit), static _ => IO.pure(unit)), _ => Overlay(heading, fractions, label), new WidgetHost.Overlay()).Map(static _ => unit)
               : use(IO.lift(() => Grid(heading, fractions.Rev().Map(Range.ParameterAt).Map(value => (Label: label(value), Color: color(value))))),
                   static grid => IO.lift(grid.Unregister)).Map(static _ => unit)
           select shown;

    private Widget Overlay(string heading, Seq<double> fractions, Func<double, string> label)
        => new Panel(
            new PanelRow { Caption = heading, Role = WidgetRole.Title },
            new PanelRow(Fields.Gradient(Stops.Map(static stop => new GradientStop(stop.Position, new ColorBinding.Set(RhinoTheme.ToUnicolour(stop.Color)))))),
            new PanelRow(new PanelField.Drawn(cell => new Part(fractions.Map((fraction, index) =>
                (Primitive)new Primitive.Label(label(Range.ParameterAt(fraction)), new Place(cell.Width * fraction, cell.Height * 0.5d, 0d)) {
                    Horizontal = index is 0 ? TextHorizontalAlignment.Left : index == fractions.Count - 1 ? TextHorizontalAlignment.Right : TextHorizontalAlignment.Center,
                })) { Role = WidgetRole.Caption })));

    private static Fin<UserInterfaceGrid> Grid(string heading, Seq<(string Label, Color Color)> rows) {
        UserInterfaceGrid grid = new(columnCount: 2);
        grid.SetColumnAutoWidth(0);
        grid.AddHeading(heading);
        rows.Iter(row => {
            grid.AddLabel(row.Label);
            grid.AddChild(Swatch(row.Color));
        });
        return Fault.Unless(grid.RegisterForAllDocuments(), RhinoReason.Declined, grid).Map(_ => grid);
    }

    private static UserInterfaceIcon Swatch(Color color) {
        UserInterfaceIcon swatch = new();
        swatch.SetSvg($$"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1 1"><rect width="1" height="1" fill="#{{color.R:X2}}{{color.G:X2}}{{color.B:X2}}"/></svg>""");
        return swatch;
    }

    private static Color Sampled(ColorStop[] ordered, double[] positions, double at) {
        int found = System.Array.BinarySearch(positions, at);
        int high = found >= 0 ? found : ~found;
        ColorStop low = ordered[int.Clamp(high - 1, 0, ordered.Length - 1)];
        ColorStop upper = ordered[int.Min(high, ordered.Length - 1)];
        double fraction = upper.Position > low.Position ? double.Clamp((at - low.Position) / (upper.Position - low.Position), 0d, 1d) : 0d;
        return RhinoTheme.ToColor(RhinoTheme.ToUnicolour(low.Color).Mix(RhinoTheme.ToUnicolour(upper.Color), ColourSpace.Oklab, fraction));
    }
}

[RegularUnion]
public abstract partial record AnalysisDefinition {

    // --- [DEFINITIONS]

    private AnalysisDefinition(LocalizeStringPair name) => Name = name;

    public LocalizeStringPair Name { get; }
    public VisualAnalysisMode.AnalysisStyle Style
        => Map(falseColor: VisualAnalysisMode.AnalysisStyle.FalseColor, texture: VisualAnalysisMode.AnalysisStyle.Texture, wireframe: VisualAnalysisMode.AnalysisStyle.Wireframe);
    public Option<Func<RhinoObject, bool>> Supports { get; init; }
    public Option<bool> ShowIsoCurves { get; init; }
    public Option<Func<bool, IO<Unit>>> UserInterface { get; init; }

    // --- [STYLES]

    public sealed record FalseColor(LocalizeStringPair Name, VertexMeasure Measure, Func<FalseColorScale> Scale) : AnalysisDefinition(Name);

    public sealed record Texture(LocalizeStringPair Name, Func<RhinoObject, Action<DisplayPipelineAttributes>> SetUp) : AnalysisDefinition(Name);

    public sealed record Wireframe(LocalizeStringPair Name) : AnalysisDefinition(Name) {
        public Option<Action<RhinoObject, DisplayPipeline>> DrawObject { get; init; }
        public Option<Action<RhinoObject, GeometryBase, DisplayPipeline>> DrawGeometry { get; init; }
    }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class CurvatureFit {

    // --- [FITS]

    public static readonly CurvatureFit Auto = new(
        IO.lift(static () => VisualAnalysisMode.CurvatureColorAutoRange()),
        static (meshes, state) => Fault.Unless(CurvatureAnalysisSettings.CalculateCurvatureAutoRange(meshes, ref state), RhinoReason.Declined, meshes.Count).Map(_ => state));

    public static readonly CurvatureFit Max = new(
        IO.lift(static () => VisualAnalysisMode.CurvatureColorMaxRange()),
        static (meshes, state) => Fault.Unless(CurvatureAnalysisSettings.CalculateCurvatureMaxRange(meshes, state), RhinoReason.Declined, meshes.Count).Map(_ => state));

    // --- [RANGES]

    public IO<Unit> Adjust { get; }

    public IO<CurvatureAnalysisSettingsState> Fit(Seq<Mesh> meshes, Option<CurvatureAnalysisSettings.CurvatureStyle> style = default)
        => from state in IO.lift(CurvatureAnalysisSettings.GetCurrentState)
           from selected in IO.lift(() => style.Iter(value => state.Style = value))
           from fitted in IO.lift(Calculate(meshes, state))
           select fitted;

    [UseDelegateFromConstructor]
    private partial Fin<CurvatureAnalysisSettingsState> Calculate(Seq<Mesh> meshes, CurvatureAnalysisSettingsState state);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AnalysisModes {

    // --- [PREVIEWS]

    [SupportedOSPlatform("macos")]
    public static unsafe Fin<Unit> Preview(DisplayPipeline pipeline, GeometryBase geometry, Color color, ZebraAnalysisSettingsState settings)
        => DrawPreview(pipeline, geometry, color, new rasm_rhino_zebra_preview {
            thickness = settings.StripeThickness,
            stripe = Argb(settings.StripeColor),
            vertical = settings.VerticalStripes,
            isocurves = settings.ShowIsoCurves,
        }, &NativeMethods.rasm_rhino_zebra_preview_draw);

    [SupportedOSPlatform("macos")]
    public static unsafe Fin<Unit> Preview(DisplayPipeline pipeline, GeometryBase geometry, Color color, CurvatureAnalysisSettingsState settings)
        => DrawPreview(pipeline, geometry, color, new rasm_rhino_curvature_preview {
            style = (int)settings.Style,
            gaussian = settings.GaussRange,
            mean = settings.MeanRange,
            minimum_radius = settings.MinRadiusRange,
            maximum_radius = settings.MaxRadiusRange,
            isocurves = settings.ShowIsoCurves,
        }, &NativeMethods.rasm_rhino_curvature_preview_draw);

    [SupportedOSPlatform("macos")]
    public static unsafe Fin<Unit> Preview(DisplayPipeline pipeline, GeometryBase geometry, Color color, DraftAngleAnalysisSettingsState settings)
        => DrawPreview(pipeline, geometry, color, new rasm_rhino_draft_angle_preview {
            degrees = settings.AngleRange,
            up = settings.UpDirection,
            isocurves = settings.ShowIsoCurves,
        }, &NativeMethods.rasm_rhino_draft_angle_preview_draw);

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Unit> DrawPreview<T>(DisplayPipeline pipeline, GeometryBase geometry, Color color, T settings,
                                                   delegate* managed<void*, void*, T, rasm_rhino_color, rasm_rhino_status> draw) where T : unmanaged
        => Native.Invoke<Unit>((geometry.GetType(), typeof(T)), (_, _) => {
            rasm_rhino_status status = draw((void*)Interop.NativeNonConstPointer(pipeline), (void*)Interop.NativeGeometryConstPointer(geometry), settings, Argb(color));
            GC.KeepAlive(geometry);
            GC.KeepAlive(pipeline);
            return status;
        });

    private static rasm_rhino_color Argb(Color color) => new() { argb = unchecked((uint)color.ToArgb()) };

    // --- [REGISTRATION]

    public static IO<Guid> Register<TMode>() where TMode : DefinedAnalysisMode<TMode>, IDefined<AnalysisDefinition>, new()
        => Products.Of(static () => VisualAnalysisMode.Register(typeof(TMode))).Map(static mode => mode.Id);

    // --- [OBJECTS]

    public static IO<Unit> Enable(RhinoDoc doc, Seq<RhinoObject> objects, Guid mode, bool enabled, RedrawPolicy redraw)
        => from found in Products.Of(() => VisualAnalysisMode.Find(mode))
           from shown in Commits.WithinRedraw(doc, redraw, IO.lift(() => Products.Each(objects, (obj, index) =>
               Fault.Unless(obj.EnableVisualAnalysisMode(found, enabled), RhinoReason.Declined, obj.Id, index))))
           select unit;

    public static IO<Seq<Guid>> Refresh(RhinoDoc doc, Guid mode, RedrawPolicy redraw)
        => Products.Of(() => VisualAnalysisMode.Find(mode)).Bind(found => Commits.WithinRedraw(doc, redraw, IO.lift(() => {
            Seq<RhinoObject> shown = Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true })).Filter(obj => obj.InVisualAnalysisMode(found)).Strict();
            return Products.Each(shown, (obj, index) => Fault.Unless(obj.EnableVisualAnalysisMode(found, enable: false) && obj.EnableVisualAnalysisMode(found, enable: true),
                RhinoReason.Declined, obj.Id, index)).Map(_ => shown.Map(static obj => obj.Id).Strict());
        })));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DefinedAnalysisMode<TSelf> : VisualAnalysisMode where TSelf : DefinedAnalysisMode<TSelf>, IDefined<AnalysisDefinition> {

    // --- [STATE]

    private readonly AnalysisDefinition _definition;
    private readonly Option<Action<RhinoObject, DisplayPipeline>> _drawObject;
    private readonly Option<Action<RhinoObject, GeometryBase, DisplayPipeline>> _drawGeometry;
    private readonly Atom<Option<(FalseColorScale Scale, Func<double, Color> Color)>> _table = Atom(Option<(FalseColorScale, Func<double, Color>)>.None);

    protected DefinedAnalysisMode() {
        _definition = TSelf.Definition;
        Option<AnalysisDefinition.Wireframe> wires = Optional(_definition as AnalysisDefinition.Wireframe);
        (_drawObject, _drawGeometry) = (wires.Bind(static held => held.DrawObject), wires.Bind(static held => held.DrawGeometry));
    }

    // --- [DEFINITIONS]

    public sealed override string Name => _definition.Name.Local;
    public sealed override AnalysisStyle Style => _definition.Style;
    public sealed override bool ShowIsoCurves => _definition.ShowIsoCurves.IfNone(base.ShowIsoCurves);

    public sealed override void EnableUserInterface(bool on) => _definition.UserInterface.Iter(show => Session.Run(show(on)));

    public sealed override bool ObjectSupportsAnalysisMode(RhinoObject obj) => _definition.Supports.Match(Some: supports => supports(obj), None: () => base.ObjectSupportsAnalysisMode(obj));

    // --- [APPEARANCE]

    protected sealed override void SetUpDisplayAttributes(RhinoObject obj, DisplayPipelineAttributes attributes)
        => _definition.Switch(
            (Object: obj, Attributes: attributes),
            falseColor: static (input, _) => input.Attributes.ShadeVertexColors = true,
            texture: static (input, texture) => texture.SetUp(input.Object)(input.Attributes),
            wireframe: static (_, _) => { });

    protected sealed override void UpdateVertexColors(RhinoObject obj, Mesh[] meshes)
        => Optional(_definition as AnalysisDefinition.FalseColor).Bind(Colored).Iter(painted => Painted(painted.Color, painted.Measure, obj, meshes));

    private Option<(VertexMeasure Measure, Func<double, Color> Color)> Colored(AnalysisDefinition.FalseColor falseColor) {
        FalseColorScale scale = falseColor.Scale();
        return _table.Value.Filter(held => held.Scale == scale).Match(
                Some: static held => Some(held.Color),
                None: () => scale.Tabulate().Do(color => _table.Swap(_ => Some((scale, color)))))
            .Map(color => (falseColor.Measure, color));
    }

    private static void Painted(Func<double, Color> color, VertexMeasure measure, RhinoObject obj, Mesh[] meshes)
        => meshes.ForEach((held, index) => Optional(held).Iter(mesh =>
            mesh.VertexColors.SetColors([.. Enumerable.Range(0, mesh.Vertices.Count).Select(vertex => color(measure(obj, index, mesh, vertex)))])));

    // --- [DRAWING]

    protected sealed override void DrawCurveObject(CurveObject curve, DisplayPipeline pipeline)
        => _drawObject.Match(Some: draw => draw(curve, pipeline), None: () => base.DrawCurveObject(curve, pipeline));

    protected sealed override void DrawBrepObject(BrepObject brep, DisplayPipeline pipeline) => Drawn(brep, pipeline);

    protected sealed override void DrawExtrusionObject(ExtrusionObject extrusion, DisplayPipeline pipeline) => Drawn(extrusion, pipeline);

    protected sealed override void DrawMeshObject(MeshObject mesh, DisplayPipeline pipeline) => Drawn(mesh, pipeline);

    protected sealed override void DrawSubDObject(SubDObject subd, DisplayPipeline pipeline) => Drawn(subd, pipeline);

    protected sealed override void DrawPointObject(PointObject point, DisplayPipeline pipeline) => Drawn(point, pipeline);

    protected sealed override void DrawPointCloudObject(PointCloudObject pointCloud, DisplayPipeline pipeline) => Drawn(pointCloud, pipeline);

    protected sealed override void DrawMesh(RhinoObject obj, Mesh mesh, DisplayPipeline pipeline) => Drawn(obj, mesh, pipeline);

    protected sealed override void DrawNurbsCurve(RhinoObject obj, NurbsCurve curve, DisplayPipeline pipeline) => Drawn(obj, curve, pipeline);

    protected sealed override void DrawNurbsSurface(RhinoObject obj, NurbsSurface surface, DisplayPipeline pipeline) => Drawn(obj, surface, pipeline);

    private void Drawn(RhinoObject obj, DisplayPipeline pipeline) => _drawObject.Iter(draw => draw(obj, pipeline));

    private void Drawn(RhinoObject obj, GeometryBase geometry, DisplayPipeline pipeline) => _drawGeometry.Iter(draw => draw(obj, geometry, pipeline));
}
