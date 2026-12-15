using Rasm.UI.Editing;
using Rasm.UI.Layout;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Reconciliation(PaneTree Tree, Damage Damage) {

    // --- [PAIRING]

    internal static Fin<Reconciliation> Of(Option<PaneTree> prior, PaneContent content, Cascade root, SKSize size, LayoutPass pass)
        => Layouts.Unique(Layouts.Arrange(pass, root, content.Pane, content.Content, size), pass.Prior)
            .Map(main => Laid(content, pass, prior.Map(static held => held.Outlines).IfNone(() => new Slot<OutlineKey, Outline>(static value => value.Dispose())), main,
                prior.Map(static held => held.Offsets).IfNone([]), prior));

    internal static Reconciliation Unchanged(PaneTree tree) => new(tree, Damage.Empty);

    private static Reconciliation Laid(PaneContent content, LayoutPass pass, Slot<OutlineKey, Outline> outlines, LayoutNode main, HashMap<Seq<Key>, float> offsets, Option<PaneTree> prior) {
        SKRect window = SKRect.Create(main.Frame.Size);
        SKRect was = prior.Map(static held => held.Window).IfNone(window);
        WalkState walked = Matched(prior.Map(static held => held.Layout).ToSeq(), [main], layout => NodePlace.Root(layout, was), layout => NodePlace.Root(layout, window),
            new WalkState(prior.Map(static held => held.Offsets).IfNone(offsets), offsets, prior.Exists(held => !held.Layout.Cascade.Theme.Equals(main.Cascade.Theme)), Covered: false,
                prior.Map(static held => held.Index).IfNone([]), []));
        Placements places = new(walked.Index, offsets, window);
        Seq<(Seq<Key> Plot, Option<SKRect> Was, LayoutNode Laid)> fragments = prior.Map(held => toSeq(held.Fragments.AsIterable()).Choose(entry =>
            walked.Index.Find(entry.Key).Map(plot => (entry.Key, Damage.Reached(held, entry.Key, entry.Value), PaneTree.Fragmented(pass, plot, entry.Value.View, Some(entry.Value)))))).IfNone([]).Strict();
        PaneTree tree = new(content.Pane, content.Tier, pass, outlines, main, places, offsets, toHashMap(fragments.Map(static held => (held.Plot, held.Laid))));
        return new(tree, new Damage(walked.Damage + fragments.Bind(held => Damage.Reached(tree, held.Plot, held.Laid) switch {
            var now when now == held.Was => Seq<SKRect>(),
            var now => held.Was.ToSeq() + now.ToSeq(),
        })));
    }

    // --- [WALK]

    private sealed record WalkState(HashMap<Seq<Key>, float> Was, HashMap<Seq<Key>, float> Now, bool Restyled, bool Covered, HashMap<Seq<Key>, LayoutNode> Index, Seq<SKRect> Damage) {
        internal WalkState Damaged(Seq<SKRect> reach)
            => Covered switch {
                true => this,
                false => this with { Damage = Damage + reach },
            };
    }

    private static WalkState Walk(LayoutNode before, LayoutNode after, NodePlace was, NodePlace now, WalkState state) {
        bool replotted = (before.View, after.View) switch {
            (View.Plotted { Plane: var prior }, View.Plotted { Plane: var next }) => prior != next,
            (View, View) => false,
        };
        bool moved = state.Restyled || was != now || before.Frame != after.Frame || replotted || before.Alpha != after.Alpha;
        return (Same: ReferenceEquals(before, after), moved) switch {
            (true, false) => state,
            (true, true) => state.Damaged(Reaching()),
            (false, true) => Inside(state.Damaged(Reaching()) with { Covered = true }) with { Covered = state.Covered },
            (false, false) => Inside((before.Corners != after.Corners || !before.Style.Equals(after.Style) || (before.Children.IsEmpty && after.Children.IsEmpty && !before.View.Equals(after.View))) switch {
                true => state.Damaged([Damage.Painted(before, was), Damage.Painted(after, now)]),
                false => state,
            }),
        };

        Seq<SKRect> Reaching() => Seq(Damage.Extents(before, was), Damage.Extents(after, now)).Somes().Strict();

        WalkState Inside(WalkState held)
            => Matched(before.Children, after.Children, child => was.Within(before, child, held.Was), child => now.Within(after, child, held.Now), held with { Index = held.Index.AddOrUpdate(after.Path, after) });
    }

    private static WalkState Matched(Seq<LayoutNode> before, Seq<LayoutNode> after, Func<LayoutNode, NodePlace> was, Func<LayoutNode, NodePlace> now, WalkState state) {
        Lazy<ILookup<Seq<Key>, LayoutNode>> prior = new(() => before.ToLookup(static held => held.Path));
        Seq<(LayoutNode Laid, Option<LayoutNode> Was)> paired = after.Map((laid, index) =>
            (laid, before.At(index).Filter(held => ReferenceEquals(held, laid) || held.Path == laid.Path) || toSeq(prior.Value[laid.Path]).Head)).Strict();
        Seq<LayoutNode> kept = paired.Choose(static pair => pair.Was).Strict();
        return (kept.Count == before.Count ? [] : toSeq(before.Except(kept))).Fold(
            paired.Fold(state, (held, pair) => pair.Was.Match(Some: matched => Walk(matched, pair.Laid, was(matched), now(pair.Laid), held), None: () => Added(pair.Laid, now(pair.Laid), held))),
            (held, gone) => Removed(gone, was(gone), held));
    }

    private static WalkState Added(LayoutNode layout, NodePlace place, WalkState state)
        => (state with { Index = state.Index.AddOrUpdateRange(layout.Preorder.Map(static held => (held.Path, held))) }).Damaged(Damage.Extents(layout, place).ToSeq());

    private static WalkState Removed(LayoutNode layout, NodePlace place, WalkState state)
        => (state with { Index = state.Index.RemoveRange(layout.Preorder.Map(static held => held.Path)) }).Damaged(Damage.Extents(layout, place).ToSeq());
}
