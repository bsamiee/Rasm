using System.Globalization;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class Reach {
    public static readonly Reach Faces = new(
        static state => Rows(state, static row => row.Target.Face.IsSet).Map<MaterialTarget>(static rows => new MaterialTarget.Surfaces(rows.Map(static row => row.Target))),
        static state => Counted(state.Selected.Count(static row => row.Target.Face.IsSet), "This face", "faces"));

    public static readonly Reach Block = new(
        static state => Rows(state, static row => row.Block.IsSome).Map<MaterialTarget>(static rows => new MaterialTarget.Surfaces(rows.Map(static row => row.Target))),
        static state => Counted(state.Selected.Count(static row => row.Block.IsSome), "This block", "blocks"));

    public static readonly Reach EveryBlock = new(
        static state => Rows(state, static row => row.Block.IsSome).Map<MaterialTarget>(static rows => new MaterialTarget.Surfaces(rows.Map(static row => row.Target)) {
            Blocks = RenderMaterial.AssignToBlockChoices.Always,
        }),
        static state => string.Join(", ", state.Selected.Choose(static row => row.Block).Distinct().Map(static name => $"Every {name}")));

    public static readonly Reach Objects = new(
        static state => Rows(state, static row => row.Block.IsNone).Map<MaterialTarget>(rows =>
            new MaterialTarget.Surfaces(rows.Map(static row => SurfaceTarget.Whole(row.Target.Object)).Distinct().Strict()) {
                Faces = state.Bench.ReplacesFaces ? RenderMaterial.AssignToSubFaceChoices.Remove : RenderMaterial.AssignToSubFaceChoices.Keep,
            }),
        static state => Counted(state.Selected.Filter(static row => row.Block.IsNone).Map(static row => row.Target.Object).Distinct().Count, "This object", "objects"));

    public static readonly Reach Layers = new(
        static state => Rows(state, static _ => true).Map<MaterialTarget>(static rows =>
            new MaterialTarget.ByLayer(rows.Map(static row => row.Layer).Distinct().Map<ComponentRef<Layer>>(static id => new ComponentRef<Layer>.ById(id)).Strict())),
        static state => string.Join(", ", state.Selected.Map(static row => row.LayerName).Distinct().Map(static name => $"Layer {name}")));

    public static readonly Reach Uses = new(
        static state => state.Worn.Map<MaterialTarget>(static worn => new MaterialTarget.Uses(worn.Id)),
        static state => state.Worn.Map(static worn => $"Everything with {worn.Name}").IfNone(""));

    [UseDelegateFromConstructor]
    internal partial Option<MaterialTarget> Target(StudioState state);

    [UseDelegateFromConstructor]
    internal partial string Caption(StudioState state);

    internal static Seq<Reach> Offered(StudioState state) => toSeq(Items).Filter(reach => reach.Target(state).IsSome).Strict();

    private static Option<Seq<SelectedSurface>> Rows(StudioState state, Func<SelectedSurface, bool> holds)
        => Some(state.Selected.Filter(holds).Strict()).Filter(static rows => !rows.IsEmpty);

    private static string Counted(int count, string one, string many)
        => count is 1 ? one : string.Create(CultureInfo.CurrentCulture, $"{count} {many}");
}
