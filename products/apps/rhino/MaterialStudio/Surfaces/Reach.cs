using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Traversals;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class Reach {
    public static readonly Reach Faces = new("{count, plural, one {{count, number} face} other {{count, number} faces}}",
        static state => On(state, static row => row.Target.Face.IsSet, static rows => new MaterialTarget.Surfaces(rows.Map(static row => row.Target))),
        static state => state.Selected.Count(static row => row.Target.Face.IsSet) is 1 ? "This face" : "These faces");

    public static readonly Reach Block = new("{count, plural, one {{count, number} block} other {{count, number} blocks}}",
        static state => On(state, static row => row.Block.IsSome, static rows => new MaterialTarget.Surfaces(rows.Map(static row => row.Target))),
        static state => state.Selected.Count(static row => row.Block.IsSome) is 1 ? "This block" : "These blocks");

    public static readonly Reach EveryBlock = new(Block.Tally,
        static state => On(state, static row => row.Block.IsSome, static rows => new MaterialTarget.Surfaces(rows.Map(static row => row.Target)) { Blocks = RenderMaterial.AssignToBlockChoices.Always }),
        static state => Named(state.Selected.Choose(static row => row.Block), "Every", "Every block like these"));

    public static readonly Reach Objects = new("{count, plural, one {{count, number} object} other {{count, number} objects}}",
        static state => On(state, static row => row.Block.IsNone, rows =>
            new MaterialTarget.Surfaces(rows.Map(static row => SurfaceTarget.Whole(row.Target.Object)).Distinct().Strict()) { Faces = state.Bench.Faces }),
        static state => state.Selected.Filter(static row => row.Block.IsNone).Map(static row => row.Target.Object).Distinct().Count is 1 ? "This object" : "These objects");

    public static readonly Reach Layers = new(Objects.Tally,
        static state => On(state, static _ => true, static rows =>
            new MaterialTarget.ByLayer(rows.Map(static row => row.Layer).Distinct().Map(static id => new ComponentRef<Layer>(id)).Strict())),
        static state => Named(state.Selected.Map(static row => row.LayerName), "Layer", "Every layer of these"));

    public static readonly Reach Uses = new(Objects.Tally,
        static state => state.Worn.Map<MaterialTarget>(static worn => new MaterialTarget.Uses(worn.Id)),
        static state => state.Worn.Match(Some: static worn => $"Everything with {LocalText.Isolated(worn.Name)}", None: static () => "Everything with this material"));

    private const int Told = 2;

    private static readonly WireframePreview s_outline = new() {
        Edges = WireframeEdges.Boundary,
        Wires = new WidgetStyle {
            Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.5d), HaloWidth = 1.5d, Depth = WidgetDepth.Visible, Reveal = WidgetReveal.Always,
        },
        SilhouetteStyle = Some(WidgetStyle.Empty),
    };

    private string Tally { get; }

    [UseDelegateFromConstructor]
    internal partial Option<MaterialTarget> Target(StudioState state);

    [UseDelegateFromConstructor]
    internal partial string Caption(StudioState state);

    internal static Seq<Reach> Offered(StudioState state) => toSeq(Items).Filter(reach => reach.Target(state).IsSome).Strict();

    internal static (Reach Reach, MaterialTarget Target) Under(StudioState state, FaceHit hit, HeldKey keys)
        => hit.Layer.Filter(_ => keys.HasFlag(HeldKey.Option | HeldKey.Shift)).Map(static layer => (Layers, (MaterialTarget)new MaterialTarget.ByLayer(new ComponentRef<Layer>(layer.Id))))
            .IfNone(() => (hit.Piece.Within.IsEmpty, keys.HasFlag(HeldKey.Option)) switch {
                (true, false) when SurfaceTarget.IsFace(hit.Face) && hit.Object.Geometry is not Brep { Faces.Count: 1 } => (Faces, new MaterialTarget.Surfaces(new SurfaceTarget(hit.Object.Id, hit.Face))),
                (true, _) => (Objects, new MaterialTarget.Surfaces(SurfaceTarget.Whole(hit.Object.Id)) { Faces = state.Bench.Faces }),
                (false, false) => (Block, new MaterialTarget.Surfaces(SurfaceTarget.Whole(hit.Object.Id))),
                (false, true) => (EveryBlock, new MaterialTarget.Surfaces(SurfaceTarget.Whole(hit.Object.Id)) { Blocks = RenderMaterial.AssignToBlockChoices.Always }),
            });

    private static Option<MaterialTarget> On(StudioState state, Func<SelectedSurface, bool> holds, Func<Seq<SelectedSurface>, MaterialTarget> made)
        => Some(state.Selected.Filter(holds).Strict()).Filter(static rows => !rows.IsEmpty).Map(made);

    private static string Named(Seq<string> names, string each, string all)
        => names.Distinct().Strict() switch {
            { Count: > Told } => all,
            var few => string.Join(", ", few.Map(name => $"{each} {LocalText.Isolated(name)}")),
        };

    // --- [REACHED]

    internal int Count(StudioState state)
        => this == Faces ? state.Reached.Sum(static row => row.Faces.Count)
            : state.Reached.Map(static row => row.Placed.Owner.Id).Distinct().Count;

    internal static Widget Outlined(WidgetState<StudioState> state) {
        StudioState studio = state.Value;
        BoundingBox held = (studio.Bench.Aimed.IsSome ? studio.Reached.Map(static row => row.Placed.Owner.Geometry.GetBoundingBox(accurate: false)) : studio.Selected.Map(static row => row.Bounds))
            .Fold(BoundingBox.Empty, static (box, bounds) => BoundingBox.Union(box, bounds));
        bool unmarked = state.Held || studio.Bench.Original || studio.Reached.IsEmpty || state.Session.ForAll(static session => session.Hidden || session.Stage.Moving);
        return unmarked ? Widget.Empty
            : s_outline.Of(new Primitive.Built(studio.Reached, _ => toSeq(studio.Reached.Filter(static row => row.Placed.Shows())
                    .DistinctBy(static row => row.Placed.Owner.Id)).MapM(Marked).Map(static marks => marks.Flatten())) { RequiredForPresentation = false })
                + (held.IsValid ? new WidgetPart(new Primitive.Label(
                    LocalText.Write(studio.Reach.Tally, ("count", studio.Reach.Count(studio))),
                    held.PointAt(0.5d, 0.5d, 1d)) { Places = LabelPlace.Beside }) { Role = WidgetRole.Readout } : Widget.Empty);
    }

    private static IO<Seq<GeometryBase>> Marked(ReachedSurface row)
        => row.Placed.Within.Head.Match(
            Some: static block => IO.lift(() => {
                Plane frame = block.ObjectFrame();
                return RhinoObject.GetTightBoundingBox([block], frame, out BoundingBox box) ? Optional<GeometryBase>(new Box(frame, box).ToBrep()).ToSeq() : [];
            }).OnMainThread,
            None: () => row.Shape.Map(static shape => Seq(shape)));
}
