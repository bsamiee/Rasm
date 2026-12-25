using System.Drawing;
using System.Runtime.InteropServices;
using System.Text.Json.Nodes;
using Rasm.Imaging;
using Rasm.Imaging.Materials;
using Rasm.Metal.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Guid("5f0b9c52-7a0e-4a36-9d0c-3f6d1b8a24e7")]
public sealed class MetalMaterial : DefinedMaterial<MetalMaterial, MaterialDesign>, IDefined<ContentDefinition<MaterialDesign>> {
    private const string Design = "design";

    private static readonly Atom<Option<TimeProvider>> s_clock = Atom(Option<TimeProvider>.None);

    private readonly Atom<Option<MaterialBake>> _shown = Atom(Option<MaterialBake>.None);

    public MetalMaterial() => DefaultPreviewGeometryType = PreviewGeometryType.Plane;

    public static ContentDefinition<MaterialDesign> Definition { get; } = new(
        "Formed Material", "A surface made in the order it is built and weathered, to scale in every unit",
        new IconResource.Embedded(typeof(MetalMaterial).Assembly, "material.svg"),
        toSeq(MaterialListing.Current.Stages).Find(static stage => stage.Role is material_role.substance && !stage.Presets.IsEmpty)
            .ToFin(Fault.Of(ImagingReason.Missing, material_role.substance)).Bind(static stage => Varied(stage, stage.Presets[0])).ThrowIfFail()) {
        Fields = [ContentField.Whole<MaterialDesign, string>(Design)],
        Form = [static scope => IO.lift(static () => s_clock.Value.ToFin(Fault.Of(RhinoReason.Missing, typeof(TimeProvider))))
            .Bind(clock => Seq(MaterialForm.Steps).In(clock, ContentDefinition.Selected<MaterialDesign>)(scope))],
        Embedded = Some<Func<MaterialDesign, IO<Seq<string>>>>(static design => MaterialBake.Of(design, MaterialDetail.Resting).Map(static bake => bake.Files.Map(static file => file.To()).Strict())),
    };

    public static Registration Registered(TimeProvider clock) => new Registration.Scan(typeof(MetalMaterial), s_clock.SwapIO(_ => Some(clock)).Map(unit), Scanner.Contents);

    // --- [DESIGNS]

    public static Fin<MaterialDesign> Varied(MaterialStage stage, MaterialPreset preset)
        => MaterialDesign.From(new JsonObject {
            ["formed"] = new JsonArray(new JsonObject { ["stage"] = stage.Name["material_".Length..], ["base"] = preset.Name }),
        }.ToJsonString());

    public static string Titled(MaterialDesign design)
        => design.Steps.Head.Map(static step => string.Join(", ", MaterialForm.Titled(step.Stage.Name).Cons(step.Base.Map(MaterialForm.Titled).ToSeq())))
            .IfNone(static () => LocalText.Of(Definition.Caption).Local);

    public static IO<RenderMaterial> Create(RhinoDoc doc, MaterialDesign design, Option<string> name = default)
        => (from content in Contents.Create(doc, new ContentSource.Type(typeof(MetalMaterial).GUID), name || Some(Titled(design)))
            from material in IO.lift(() => Conversions.Cast<MetalMaterial>(content, design))
            from sized in IO.lift(() => ignore(material.DefaultPreviewSize = Quantities.As(MaterialBake.Span(design), doc.ModelUnits)))
            from tagged in IO.lift(() => ignore(material.Tags = string.Join(';', design.Steps.Map(static step => MaterialForm.Titled(step.Stage.Name)).Distinct())))
            from stated in material.Binding.Change(_ => design)
            select (RenderMaterial)material).OnMainThread;

    public static IO<RenderMaterial> Shared(RhinoDoc doc, MaterialDesign design, Option<string> name = default)
        => IO.lift(() => toSeq(doc.RenderMaterials.OfType<MetalMaterial>()).Find(held => held.Binding.State.Equals(design)))
            .Bind(found => found.Map(static held => IO.pure<RenderMaterial>(held)).IfNone(() => Create(doc, design, name))).OnMainThread;

    public static IO<Unit> Ready(RhinoDoc doc)
        => IO.lift(() => toSeq(doc.RenderMaterials.OfType<MetalMaterial>()).Map(static held => held.Binding.State).Strict()).OnMainThread
            .Bind(static designs => designs.IterM(static design => MaterialBake.Of(design, MaterialDetail.Resting).Map(unit)));

    // --- [SIMULATION]

    protected override uint Revision => _shown.Value.Map(static bake => uint.CreateTruncating(bake.GetHashCode())).IfNone(0u);

    protected override IO<Unit> Simulated(MaterialDesign state, Material simulation, RenderTexture.TextureGeneration generation)
        => from bake in generation is RenderTexture.TextureGeneration.Allow && !RhinoApp.IsOnMainThread
               ? MaterialBake.Of(state, MaterialDetail.Resting).Map(Some)
               : IO.lift(() => MaterialBake.Finished(state, MaterialDetail.Resting) || MaterialBake.Finished(state, MaterialDetail.Moving) || _shown.Value)
           from written in IO.lift(() => bake.Iter(held =>
               held.Written(simulation, DocumentAssoc?.ModelUnits ?? LengthUnit.Meters, generation is not RenderTexture.TextureGeneration.Skip)))
           from followed in when(MaterialBake.Finished(state, MaterialDetail.Resting).IsNone, IO.lift(() => ignore(Session.StartAsync(Followed(state))))).As()
           select unit;

    private IO<Unit> Followed(MaterialDesign design)
        => Seq(MaterialDetail.Moving, MaterialDetail.Resting).IterM(detail =>
            from current in IO.lift(() => Binding.State.Equals(design)).OnMainThread
            from shown in when(current && MaterialBake.Finished(design, detail).IsNone, MaterialBake.Of(design, detail).Bind(bake => MainLoop.Post(Shown(design, bake)))).As()
            select unit);

    private IO<Unit> Shown(MaterialDesign design, MaterialBake bake)
        => when(Binding.State.Equals(design), IO.lift(() => {
            _ = _shown.Swap(_ => Some(bake));
            BeginChange(ChangeContexts.Program);
            EndChange();
            DocumentAssoc?.Views.Redraw(deferred: true);
        })).As();

    // --- [PARAMETERS]

    public override object? GetParameter(string parameterName)
        => (from held in Binding.State.Control(parameterName)
            from lanes in Binding.State.Lanes(held.Step, held.Parameter)
            from shown in Read(held.Parameter, lanes)
            select shown).IfNone(() => base.GetParameter(parameterName)!);

    public override bool SetParameter(string parameterName, object value)
        => Binding.State.Control(parameterName).Match(
            Some: held => Lanes(held.Parameter, value is Variant variant ? variant.AsObject() : value)
                .Bind(lanes => Binding.State.Edit(parameterName, MaterialForm.Stated(held.Parameter, lanes)))
                .Match(Succ: next => base.SetParameter(Design, next.To()), Fail: static _ => false),
            None: () => base.SetParameter(parameterName, value));

    private static Option<object> Read(MaterialParameter parameter, Arr<double> lanes)
        => (parameter, lanes) switch {
            ( { Color: true }, _) => new Unicolour(ColourSpace.RgbLinear, lanes[0], lanes[1], lanes[2]).Rgb is var color
                ? new Color4f((float)color.R, (float)color.G, (float)color.B, lanes.Count > 3 ? (float)lanes[3] : 1f) : default,
            ( { Cases.IsEmpty: false }, _) => toSeq(parameter.Cases).Find(held => held.Value == lanes[0]).Map<object>(held => parameter.Named(held)),
            (_, { Count: 1 }) => lanes[0],
            (_, { Count: 2 }) => new Vector2d(lanes[0], lanes[1]),
            (_, { Count: 3 }) => new Vector3d(lanes[0], lanes[1], lanes[2]),
            _ => new Point4d(lanes[0], lanes[1], lanes[2], lanes[3]),
        };

    private static Fin<Arr<double>> Lanes(MaterialParameter parameter, object? value) {
        Fin<Arr<double>> lanes = value switch {
            string name => toSeq(parameter.Cases).Find(held => string.Equals(parameter.Named(held), name, StringComparison.Ordinal))
                .Map(static held => Array<double>(held.Value)).ToFin(Fault.Of(ImagingReason.Missing, name)),
            Color color => Lanes(parameter, new Color4f(color)),
            Color4f color => new Unicolour(ColourSpace.Rgb, color.R, color.G, color.B).RgbLinear is var linear
                ? toArray<double>([linear.R, linear.G, linear.B, .. parameter.Lanes > 3 ? Seq((double)color.A) : []]) : default,
            Vector2d vector => Array(vector.X, vector.Y),
            Vector3d vector => Array(vector.X, vector.Y, vector.Z),
            Point4d point => Array(point.X, point.Y, point.Z, point.W),
            _ => Conversions.Cast<double>(value, parameter.Path).Map(static number => Array(number)),
        };
        return lanes.Bind(held => Fault.Unless(held.Count == parameter.Lanes && held.ForAll(lane => parameter.Least.ForAll(least => lane >= least) && parameter.Most.ForAll(most => lane <= most)),
            ImagingReason.Range, (parameter.Path, held)).Map(_ => held));
    }
}
