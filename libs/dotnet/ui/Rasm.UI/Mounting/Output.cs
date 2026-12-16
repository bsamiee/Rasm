using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Rendering;
using SkiaSharp;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MountedPane(Key Pane, PanePlane Plane, SKRect Frame, SKRect Clip, float Opacity, Painting Painting) {
    public Option<Key> Region { get; init; }
    public Seq<BackdropShape> Backdrops { get; init; }
    public bool Captured { get; init; }
}

public sealed record Output(Seq<PaneChange> Changes, Seq<IO<Unit>> Effects, Wake Wake) : Monoid<Output> {
    public static Output Empty { get; } = new([], [], new Wake.Event());

    public bool Taken { get; init; }
    public Seq<IO<PaneChange>> Lifted { get; init; }

    public Output Combine(Output rhs) => new(Changes + rhs.Changes, Effects + rhs.Effects, Wake.Sooner(rhs.Wake)) { Taken = Taken || rhs.Taken, Lifted = Lifted + rhs.Lifted };
}

internal sealed record Turn : Monoid<Turn> {

    // --- [STATE]

    public static Turn Empty { get; } = new();

    internal Seq<PaneChange> Changes { get; init; }
    internal Seq<IO<Unit>> Effects { get; init; }
    internal Seq<IO<PaneChange>> Lifted { get; init; }
    internal bool Taken { get; init; }
    internal HashMap<Key, Damage> Damaged { get; init; }
    internal HashMap<Key, Seq<AccessibilityNotice>> Noticed { get; init; }
    internal HashSet<Seq<Key>> Busy { get; init; }

    // --- [TRANSITIONS]

    internal Turn Fresh => Empty with { Busy = Busy };

    public Turn Combine(Turn rhs)
        => new() {
            Changes = Changes + rhs.Changes,
            Effects = Effects + rhs.Effects,
            Lifted = Lifted + rhs.Lifted,
            Taken = Taken || rhs.Taken,
            Damaged = Damaged.Union(rhs.Damaged, static (_, left, right) => left.Combine(right)),
            Noticed = Noticed.Union(rhs.Noticed, static (_, left, right) => left + right),
            Busy = Busy.Union(rhs.Busy),
        };

    internal Turn Damaging(Key pane, Damage damage) => this with { Damaged = Damaged.AddOrUpdate(pane, held => held.Combine(damage), () => damage) };

    internal Turn Told(Key pane, AccessibilityNotice notice) => this with { Noticed = Noticed.AddOrUpdate(pane, held => held.Add(notice), () => [notice]) };

    // --- [EMISSION]

    internal Output Emitted(StageLayout prior, StageLayout laid, (Seq<MountedPane> Was, Seq<MountedPane> Now) panes, (CursorShape Was, CursorShape Now) cursor,
        (Option<TextSession> Was, Option<TextSession> Now) entering, (Option<Key> Was, Option<Key> Now) keyed, Wake wake) {
        bool shown = laid.Stage.Activity != Activity.Hidden;
        bool revealed = prior.Stage.Activity == Activity.Hidden && shown;
        HashMap<Key, PanePlane> planes = toHashMap(panes.Now.Map(static pane => (pane.Pane, pane.Plane)));
        HashMap<Key, MountedPane> was = toHashMap(panes.Was.Filter(pane => planes.Find(pane.Pane).Exists(plane => plane == pane.Plane)).Map(static pane => (pane.Pane, pane)));
        Seq<Key> gone = panes.Was.Map(static pane => pane.Pane).Filter(pane => !planes.ContainsKey(pane)).Strict();
        Seq<Key> replaced = panes.Was.Map(static pane => pane.Pane).Filter(pane => planes.ContainsKey(pane) && !was.ContainsKey(pane)).Strict();
        Seq<PaneTree> fresh = laid.Frames.Choose(frame => laid.Trees.Find(frame.Pane))
            .Filter(tree => !was.ContainsKey(tree.Pane) || !prior.Trees.Find(tree.Pane).Exists(held => ReferenceEquals(held, tree))).Strict();
        Seq<PaneChange> changes =
            replaced.Map(static PaneChange (pane) => new PaneChange.Closed(pane))
            + panes.Now.Filter(pane => !was.ContainsKey(pane.Pane)).Map(static PaneChange (pane) => new PaneChange.Opened(pane.Pane, pane.Plane))
            + panes.Now.Filter(pane => was.Find(pane.Pane).ForAll(held => (held.Region, held.Frame, held.Clip, held.Opacity) != (pane.Region, pane.Frame, pane.Clip, pane.Opacity)))
                .Map(static PaneChange (pane) => new PaneChange.Moved(pane.Pane, pane.Region, pane.Frame, pane.Clip, pane.Opacity))
            + panes.Now.Filter(pane => was.Find(pane.Pane).ForAll(held => held.Backdrops != pane.Backdrops)).Map(static PaneChange (pane) => new PaneChange.Backed(pane.Pane, pane.Backdrops))
            + fresh.Map(static PaneChange (tree) => new PaneChange.Touchable(tree.Pane, Touching(tree)))
            + shown switch {
                true => panes.Now.Choose(pane => (was.ContainsKey(pane.Pane) && !revealed) switch {
                    false => Some<PaneChange>(new PaneChange.Painted(pane.Pane, pane.Painting, [])),
                    true => from damage in Damaged.Find(pane.Pane)
                            from tree in laid.Trees.Find(pane.Pane)
                            let sampled = damage.Sampled(tree)
                            where !sampled.Areas.IsEmpty
                            select (PaneChange)new PaneChange.Painted(pane.Pane, pane.Painting, sampled.Areas),
                }),
                false => [],
            }
            + fresh.Filter(tree => !was.ContainsKey(tree.Pane) || prior.Trees.Find(tree.Pane).Map(static held => held.Placed).IfNone([]) != tree.Placed)
                .Map(static PaneChange (tree) => new PaneChange.Placed(tree.Pane, tree.Placed))
            + laid.Frames.Choose(frame => laid.Spoken.Find(frame.Pane).Map(tree => (frame.Pane, Tree: tree, Prior: prior.Spoken.Find(frame.Pane).Filter(_ => was.ContainsKey(frame.Pane)), Notices: Noticed.Find(frame.Pane).IfNone([]))))
                .Choose(held => (held.Prior.Exists(before => ReferenceEquals(before, held.Tree)), held.Notices.IsEmpty) switch {
                    (true, true) => Option<PaneChange>.None,
                    (true, false) => Some<PaneChange>(new PaneChange.Spoken(held.Pane, held.Tree, held.Notices)),
                    (false, _) => Some<PaneChange>(new PaneChange.Spoken(held.Pane, held.Tree,
                        AccessibilityNotice.Between(held.Pane, held.Prior.IfNone(AccessibilityTree.Empty), held.Tree, laid.Theme.Host.Format) + held.Notices)),
                })
            + (cursor.Now == cursor.Was && replaced.IsEmpty) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Pointing(cursor.Now)),
            }
            + (entering.Now == entering.Was && (entering.Now.IsNone || replaced.IsEmpty)) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Entering(entering.Now)),
            }
            + (keyed.Now == keyed.Was && !keyed.Now.Exists(key => replaced.Exists(held => held == key))) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Focused(keyed.Now)),
            }
            + Changes
            + gone.Map(static PaneChange (pane) => new PaneChange.Closed(pane));
        return new Output(changes, Effects + gone.Choose(prior.Trees.Find).Map(static tree => IO.lift(fun(tree.Outlines.Dispose))), wake) { Taken = Taken, Lifted = Lifted };
    }

    private static Seq<TouchShape> Touching(PaneTree tree)
        => tree.Index.Values.ToSeq()
            .Filter(layout => Interactive(layout) && !layout.Path.Inits.Exists(prefix => prefix.Count > 0 && prefix.Count < layout.Path.Count && tree.Index.Find(prefix).Exists(Interactive)))
            .Choose(layout => tree.Visible(layout.Path).Map(frame => new TouchShape(frame, layout.Corners, layout.Preorder.Fold(Touches.Press, static (flags, node) =>
                flags | (!node.View.Behavior.Menu.IsEmpty || node.View is View.Opening { Trigger: Trigger.Secondary or Trigger.Held }
                    || node.View.Behavior.Part.Exists(static part => part is Part.Press { Secondary.IsSome: true }) ? Touches.Menu : Touches.None)
                    | (node.View.Behavior.Part.Exists(static part => part is Part.Navigate) ? Touches.Scroll | Touches.Magnify
                        : node.View.Case<View.Scroll>().IsSome ? Touches.Scroll : Touches.None)))));

    private static bool Interactive(LayoutNode node)
        => node.HasBackground || node.View.Behavior.Part.IsSome || node.View.Behavior.Drop.IsSome || !node.View.Behavior.Menu.IsEmpty || node.View is View.Opening;
}
