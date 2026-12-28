using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Traversals;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class Reach {
    public static readonly Reach Faces = new("{count, plural, one {# face} other {# faces}}",
        static state => Rows(state, static row => row.Target.Face.IsSet).Map<MaterialTarget>(static rows => new MaterialTarget.Surfaces(rows.Map(static row => row.Target))),
        static state => state.Selected.Count(static row => row.Target.Face.IsSet) is 1 ? "This face" : "These faces");

    public static readonly Reach Block = new("{count, plural, one {# block} other {# blocks}}",
        static state => Rows(state, static row => row.Block.IsSome).Map<MaterialTarget>(static rows => new MaterialTarget.Surfaces(rows.Map(static row => row.Target))),
        static state => state.Selected.Count(static row => row.Block.IsSome) is 1 ? "This block" : "These blocks");

    public static readonly Reach EveryBlock = new(Block.Tally,
        static state => Rows(state, static row => row.Block.IsSome).Map<MaterialTarget>(static rows => new MaterialTarget.Surfaces(rows.Map(static row => row.Target)) {
            Blocks = RenderMaterial.AssignToBlockChoices.Always,
        }),
        static state => string.Join(", ", state.Selected.Choose(static row => row.Block).Distinct().Map(static name => $"Every {Isolated(name)}")));

    public static readonly Reach Objects = new("{count, plural, one {# object} other {# objects}}",
        static state => Rows(state, static row => row.Block.IsNone).Map<MaterialTarget>(rows =>
            new MaterialTarget.Surfaces(rows.Map(static row => SurfaceTarget.Whole(row.Target.Object)).Distinct().Strict()) {
                Faces = state.Bench.ReplacesFaces ? RenderMaterial.AssignToSubFaceChoices.Remove : RenderMaterial.AssignToSubFaceChoices.Keep,
            }),
        static state => state.Selected.Filter(static row => row.Block.IsNone).Map(static row => row.Target.Object).Distinct().Count is 1 ? "This object" : "These objects");

    public static readonly Reach Layers = new(Objects.Tally,
        static state => Rows(state, static _ => true).Map<MaterialTarget>(static rows =>
            new MaterialTarget.ByLayer(rows.Map(static row => row.Layer).Distinct().Map(static id => new ComponentRef<Layer>(id)).Strict())),
        static state => string.Join(", ", state.Selected.Map(static row => row.LayerName).Distinct().Map(static name => $"Layer {Isolated(name)}")));

    public static readonly Reach Uses = new(Objects.Tally,
        static state => state.Worn.Map<MaterialTarget>(static worn => new MaterialTarget.Uses(worn.Id)),
        static state => state.Worn.Map(static worn => $"Everything with {Isolated(worn.Name)}").IfNone(""));

    private static readonly WireframePreview s_outline = new() {
        Edges = new WireframeEdges.Boundary(),
        Wires = new WidgetStyle {
            Stroke = Some<WidgetPaint>(WidgetStyleSheet.Ink), Width = Some<Scalar>(1.5d), HaloWidth = 1.5d, Depth = WidgetDepth.Visible, Reveal = WidgetReveal.Always,
        },
        Silhouette = Some(WidgetStyle.Empty),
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
                (true, _) => (Objects, new MaterialTarget.Surfaces(SurfaceTarget.Whole(hit.Object.Id)) {
                    Faces = state.Bench.ReplacesFaces ? RenderMaterial.AssignToSubFaceChoices.Remove : RenderMaterial.AssignToSubFaceChoices.Keep,
                }),
                (false, false) => (Block, new MaterialTarget.Surfaces(SurfaceTarget.Whole(hit.Object.Id))),
                (false, true) => (EveryBlock, new MaterialTarget.Surfaces(SurfaceTarget.Whole(hit.Object.Id)) { Blocks = RenderMaterial.AssignToBlockChoices.Always }),
            });

    private static Option<Seq<SelectedSurface>> Rows(StudioState state, Func<SelectedSurface, bool> holds)
        => Some(state.Selected.Filter(holds).Strict()).Filter(static rows => !rows.IsEmpty);

    private static string Isolated(string name) => $"\u2068{name}\u2069";

    // --- [REACHED]

    internal int Count(StudioState state)
        => this == Faces ? state.Reached.Sum(static row => row.Faces.Count)
            : state.Reached.Map(static row => row.Placed.Owner.Id).Distinct().Count;

    internal static Widget Outlined(WidgetState<StudioState> state) {
        StudioState studio = state.Value;
        BoundingBox held = (studio.Bench.Carried.IsSome ? studio.Reached.Map(static row => row.Placed.Owner.Geometry.GetBoundingBox(accurate: false)) : studio.Selected.Map(static row => row.Bounds))
            .Fold(BoundingBox.Empty, static (box, bounds) => BoundingBox.Union(box, bounds));
        bool unmarked = state.Held || studio.Bench.Original || studio.Bench.Pointed.IsSome
            || state.Session.ForAll(static session => session.Hidden || session.Stage.Moving);
        return unmarked || studio.Reached.IsEmpty ? Widget.Empty
            : s_outline.Of(new Primitive.Built(studio.Reached, _ => toSeq(studio.Reached.Filter(static row => row.Placed.Shows())
                    .DistinctBy(static row => row.Placed.Owner.Id)).MapM(Marked).Map(static marks => marks.Flatten())) { RequiredForPresentation = false })
                + (held.IsValid ? new WidgetPart(new Primitive.Label(
                    Messages.Of(typeof(Reach).Assembly).Write(LocalText.Culture, studio.Reach.Tally, ("count", studio.Reach.Count(studio))),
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
