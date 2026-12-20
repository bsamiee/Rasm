using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;

namespace Rasm.Skia.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Dispatch(Seq<PaneChange> Changes, Seq<IO<Unit>> Effects, FrameSchedule Schedule) : Monoid<Dispatch> {

    // --- [STATE]

    public static Dispatch Empty { get; } = new([], [], new FrameSchedule.Event());

    public bool Taken { get; init; }
    public Seq<IO<PaneChange>> Lifted { get; init; }

    internal HashMap<Key, Damage> Damaged { get; init; }
    private HashMap<Key, Seq<AccessibilityNotice>> Noticed { get; init; }

    // --- [TRANSITIONS]

    public Dispatch Combine(Dispatch rhs)
        => new(Changes + rhs.Changes, Effects + rhs.Effects, Schedule.Sooner(rhs.Schedule)) {
            Taken = Taken || rhs.Taken,
            Lifted = Lifted + rhs.Lifted,
            Damaged = Damaged.Union(rhs.Damaged, static (_, left, right) => left.Combine(right)),
            Noticed = Noticed.Union(rhs.Noticed, static (_, left, right) => left + right),
        };

    internal Dispatch Damaging(Key pane, Damage damage) => this with { Damaged = Damaged.AddOrUpdate(pane, held => held.Combine(damage), () => damage) };

    internal Dispatch Told(Key pane, AccessibilityNotice notice) => this with { Noticed = Noticed.AddOrUpdate(pane, held => held.Add(notice), () => [notice]) };

    // --- [ACCESSIBILITY]

    internal Dispatch Notified(Mount before, Mount after) {
        HitMap map = after.Laid.Map;
        Option<Seq<Key>> prior = before.Keys.Focused;
        Option<Seq<Key>> next = after.Keys.Focused;
        Dispatch ringed = prior == next ? this : Seq(prior, next).Somes().Fold(this, (held, path) =>
            (from tree in map.Tree(path)
             from bounds in tree.Bounds(path)
             select held.Damaging(tree.Pane, new Damage([bounds]))).IfNone(held));
        Dispatch focused = (from path in next
                            where prior != next
                            from pane in path.Head
                            select ringed.Told(pane, new AccessibilityNotice.FocusChanged(new Key.Path(path)))).IfNone(ringed);
        return (from capture in after.Pointers.Capture
                where !after.Pointers.Part.Exists(static part => part.Press.Bypasses)
                from pane in capture.Owner.Head
                from stop in after.Pointers.ActiveTrack.Bind(static track => track.Detent)
                where after.Pointers.Pressed != before.Pointers.Pressed || before.Pointers.ActiveTrack.Bind(static track => track.Detent) != Some(stop)
                let limit = map.Node(capture.Owner).Bind(static layout => layout.View.Case<View.Plotted>()).Exists(plot =>
                    plot.Plane.Dimensions.Exists(axis => axis.Along.Of(stop) is var value && (value == axis.Axis.Domain.From || value == axis.Axis.Domain.To)))
                select focused.Told(pane, new AccessibilityNotice.Detent(new Key.Path(capture.Owner), limit ? DetentKind.Limit : DetentKind.Alignment))).IfNone(focused);
    }

    // --- [EMISSION]

    internal Dispatch Emitted(Mount before, Mount after, FrameSchedule schedule) {
        StageLayout prior = before.Laid;
        StageLayout laid = after.Laid;
        bool shown = laid.Stage.Activity != Activity.Hidden;
        bool revealed = prior.Stage.Activity == Activity.Hidden && shown;
        HashMap<Key, PanePlane> planes = toHashMap(after.Panes.Map(static pane => (pane.Pane, pane.Plane)));
        (Seq<MountedPane> retained, Seq<MountedPane> removed) = before.Panes.Partition(pane => planes.Find(pane.Pane).Exists(plane => plane == pane.Plane));
        HashMap<Key, MountedPane> was = toHashMap(retained.Map(static pane => (pane.Pane, pane)));
        (Seq<Key> replaced, Seq<Key> gone) = removed.Map(static pane => pane.Pane).Partition(planes.ContainsKey);
        Seq<(PaneTree Shown, Option<PaneTree> Prior)> geometry = (from pane in laid.Panes
                                                                  let presented = laid.Map.Sampled.Find(pane.Pane).IfNone(pane.Tree)
                                                                  let priorTree = prior.Map.Presented(pane.Pane).Filter(_ => was.ContainsKey(pane.Pane))
                                                                  where !priorTree.Exists(held => ReferenceEquals(presented, held))
                                                                  select (Shown: presented, Prior: priorTree)).Strict();
        Seq<PaneChange> changes =
            replaced.Map(static PaneChange (pane) => new PaneChange.Closed(pane))
            + after.Panes.Filter(pane => !was.ContainsKey(pane.Pane)).Map(static PaneChange (pane) => new PaneChange.Opened(pane.Pane, pane.Plane))
            + after.Panes.Filter(pane => was.Find(pane.Pane)
                .ForAll(held => (held.Region, held.Frame, held.Clip, held.Opacity) != (pane.Region, pane.Frame, pane.Clip, pane.Opacity)))
                .Map(static PaneChange (pane) => new PaneChange.Moved(pane.Pane, pane.Region, pane.Frame, pane.Clip, pane.Opacity))
            + after.Panes.Filter(pane => was.Find(pane.Pane).ForAll(held => held.Backdrops != pane.Backdrops))
                .Map(static PaneChange (pane) => new PaneChange.Backed(pane.Pane, pane.Backdrops))
            + geometry.Map(static PaneChange (change) => new PaneChange.Touchable(change.Shown.Pane, Touching(change.Shown)))
            + shown switch {
                true => after.Panes.Choose(pane => (was.ContainsKey(pane.Pane) && !revealed) switch {
                    false => Some<PaneChange>(new PaneChange.Painted(pane.Pane, pane.Painting, [])),
                    true => from damage in Damaged.Find(pane.Pane)
                            from tree in laid.Trees.Find(pane.Pane)
                            let sampled = damage.Sampled(tree)
                            where !sampled.Areas.IsEmpty
                            select (PaneChange)new PaneChange.Painted(pane.Pane, pane.Painting, sampled.Areas),
                }),
                false => [],
            }
            + geometry.Filter(static change => change.Prior.ForAll(tree => tree.Placed != change.Shown.Placed))
                .Map(static PaneChange (change) => new PaneChange.Placed(change.Shown.Pane, change.Shown.Placed))
            + laid.Panes.Choose(pane => laid.Spoken.Find(pane.Pane).Map(tree => (pane.Pane, Tree: tree,
                Prior: prior.Spoken.Find(pane.Pane).Filter(_ => was.ContainsKey(pane.Pane)), Notices: Noticed.Find(pane.Pane).IfNone([]))))
                .Choose(held => (held.Prior.Exists(tree => ReferenceEquals(tree, held.Tree)), held.Notices.IsEmpty) switch {
                    (true, true) => Option<PaneChange>.None,
                    (true, false) => Some<PaneChange>(new PaneChange.Spoken(held.Pane, held.Tree, held.Notices)),
                    (false, _) => Some<PaneChange>(new PaneChange.Spoken(held.Pane, held.Tree,
                        AccessibilityNotice.Between(held.Pane, held.Prior.IfNone(AccessibilityTree.Empty), held.Tree, laid.Theme.Host.Format) + held.Notices)),
                })
            + (after.Pointers.Cursor == before.Pointers.Cursor && replaced.IsEmpty) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Pointing(after.Pointers.Cursor)),
            }
            + (after.Keys.Entering == before.Keys.Entering && (after.Keys.Entering.IsNone || replaced.IsEmpty)) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Entering(after.Keys.Entering)),
            }
            + (after.Keys.Pane == before.Keys.Pane && !after.Keys.Pane.Exists(key => replaced.Exists(key.Equals))) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Focused(after.Keys.Pane)),
            }
            + Changes
            + gone.Map(static PaneChange (pane) => new PaneChange.Closed(pane));
        return new Dispatch(changes, Effects + gone.Choose(prior.Trees.Find).Map(static tree => IO.lift(tree.Outlines.Dispose)), schedule) { Taken = Taken, Lifted = Lifted };
    }

    private static Seq<TouchShape> Touching(PaneTree tree) {
        return Within(tree.Layout);

        Seq<TouchShape> Within(LayoutNode layout)
            => layout.View.Behavior switch {
                _ when !layout.Visible => [],
                var behavior when layout.HasBackground || behavior.Part.IsSome || behavior.Drop.IsSome || !behavior.Menu.IsEmpty || layout.View is View.Opening
                    => Frame(layout, TouchKinds(layout)),
                _ => (layout.View.Hovers ? Frame(layout, Touches.None) : []) + layout.Children.Bind(Within),
            };

        Seq<TouchShape> Frame(LayoutNode layout, Touches kinds)
            => tree.Visible(layout.Path).Map(frame => new TouchShape(frame, layout.Corners, kinds)).ToSeq();

        static Touches TouchKinds(LayoutNode layout)
            => layout.Preorder.Fold(Touches.Press, static (flags, node) =>
                flags | (!node.View.Behavior.Menu.IsEmpty || node.View is View.Opening { Trigger: Trigger.Secondary or Trigger.Held }
                    || node.View.Behavior.Part.Exists(static part => part is Part.Press { Secondary.IsSome: true }) ? Touches.Menu : Touches.None)
                    | (node.View.Behavior.Part.Exists(static part => part is Part.Navigate) ? Touches.Scroll | Touches.Magnify
                        : node.View is View.Scroll ? Touches.Scroll : Touches.None));
    }
}
