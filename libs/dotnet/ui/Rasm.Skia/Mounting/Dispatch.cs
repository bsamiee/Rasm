using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Typography;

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
        Option<(Seq<Key> Path, TextSelection Selection)> priorText = Draft(before);
        Option<(Seq<Key> Path, TextSelection Selection)> nextText = Draft(after);
        Seq<Seq<Key>> changed = (prior == next ? [] : Seq(prior, next).Somes())
            + (priorText == nextText ? [] : Seq(priorText, nextText).Somes().Map(static draft => draft.Path));
        Dispatch damaged = changed.Distinct().Fold(this, (held, path) =>
            (from tree in path.Head.Bind(map.Presented)
             from bounds in tree.Bounds(path)
             select held.Damaging(tree.Pane, new Damage([bounds]))).IfNone(held));
        Dispatch focused = (from path in next
                            where prior != next
                            from pane in path.Head
                            select damaged.Told(pane, new AccessibilityNotice.FocusChanged(new Key.Path(path)))).IfNone(damaged);
        return (from capture in after.Pointers.Capture
                where !after.Pointers.Part.Exists(static part => part.Press.Bypasses)
                from pane in capture.Owner.Head
                from stop in after.Pointers.ActiveTrack.Bind(static track => track.Detent)
                where after.Pointers.Pressed != before.Pointers.Pressed || before.Pointers.ActiveTrack.Bind(static track => track.Detent) != Some(stop)
                let limit = map.Node(capture.Owner).Bind(static layout => layout.View.Case<View.Plotted>()).Exists(plot =>
                    plot.Plane.Dimensions.Exists(axis => axis.Along.Of(stop) is var value && (value == axis.Axis.Domain.From || value == axis.Axis.Domain.To)))
                select focused.Told(pane, new AccessibilityNotice.Detent(new Key.Path(capture.Owner), limit ? DetentKind.Limit : DetentKind.Alignment))).IfNone(focused);

        static Option<(Seq<Key> Path, TextSelection Selection)> Draft(Mount held)
            => from session in held.Keys.Entering
               from owner in held.Keys.Focused.Bind(held.Laid.Map.Owner)
               select (owner.Path, session.Selection);
    }

    private static Seq<AccessibilityNotice> Drafted(
        Seq<AccessibilityNotice> projected, (AccessibilityTree Tree, Option<TextSession> Entering) was, (AccessibilityTree Tree, Option<TextSession> Entering) now) {
        return Seq(was.Entering, now.Entering).Somes().Map(static session => session.Field).Distinct().Fold(projected, (notices, field) =>
            (from prior in was.Tree.FindByPath(field)
             from node in now.Tree.FindByPath(field)
             where !prior.Secret(was.Entering) && !node.Secret(now.Entering)
             let details = (prior.TextContent(was.Entering) == node.TextContent(now.Entering) ? AccessChangeKind.None : AccessChangeKind.Text)
                 | (Cursor(prior, was.Entering) == Cursor(node, now.Entering) ? AccessChangeKind.None : AccessChangeKind.Selection)
             where details is not AccessChangeKind.None
             select notices.Exists(notice => notice is AccessibilityNotice.Changed held && held.Element == field)
                 ? notices.Map(notice => notice is AccessibilityNotice.Changed held && held.Element == field ? held with { Details = held.Details | details } : notice)
                 : notices.Add(new AccessibilityNotice.Changed(field, details))).IfNone(notices));

        static Option<TextSelection> Cursor(AccessibilityNode node, Option<TextSession> entering)
            => (node.ActiveText(entering).Map(static session => session.Selection) || node.TextPattern(entering).Bind(static text => text.Selection))
                .Map(static selection => selection with { Text = "" });
    }

    // --- [EMISSION]

    private sealed record PaneDelta(
        Option<PaneChange> Opened,
        Option<PaneChange> Moved,
        Option<PaneChange> Backed,
        Option<PaneChange> Touchable,
        Option<PaneChange> Painted,
        Option<PaneChange> Placed,
        Option<PaneChange> Spoken);

    internal Dispatch Emitted(Mount before, Mount after, FrameSchedule schedule) {
        StageLayout prior = before.Laid;
        StageLayout laid = after.Laid;
        bool shown = laid.Stage.Activity != Activity.Hidden;
        bool revealed = prior.Stage.Activity == Activity.Hidden && shown;
        HashMap<Key, PanePlane> planes = toHashMap(after.Panes.Map(static pane => (pane.Pane, pane.Plane)));
        (Seq<MountedPane> retained, Seq<MountedPane> removed) = before.Panes.Partition(pane => planes.Find(pane.Pane).Exists(plane => plane == pane.Plane));
        HashMap<Key, MountedPane> was = toHashMap(retained.Map(static pane => (pane.Pane, pane)));
        (Seq<Key> replaced, Seq<Key> gone) = removed.Map(static pane => pane.Pane).Partition(planes.ContainsKey);
        HashSet<Key> live = toHashSet(laid.Panes.Map(static pane => pane.Pane));
        HashSet<Key> wasLive = toHashSet(prior.Panes.Map(static pane => pane.Pane));
        Seq<PaneDelta> deltas = after.Panes.Map(pane => {
            Key key = pane.Pane;
            Option<MountedPane> priorPane = was.Find(key);
            bool fresh = priorPane.IsNone;
            bool isLive = live.Contains(key);
            Option<PaneTree> presented = laid.Map.Sampled.Find(key) | laid.Trees.Find(key);
            Option<PaneTree> priorTree = prior.Map.Presented(key).Filter(_ => !fresh);
            bool geometryChanged = isLive && presented.Exists(tree => !priorTree.Exists(held => ReferenceEquals(tree, held)));
            Option<PaneChange> touchable = geometryChanged
                ? presented.Map<PaneChange>(static tree => new PaneChange.Touchable(tree.Pane, Touching(tree)))
                : !isLive && (fresh || wasLive.Contains(key))
                    ? Some<PaneChange>(new PaneChange.Touchable(key, []))
                    : None;
            Option<PaneChange> painted = shown switch {
                false => None,
                true when fresh || revealed => Some<PaneChange>(new PaneChange.Painted(key, pane.Painting, [])),
                true => from damage in Damaged.Find(key)
                        from tree in presented
                        let sampled = damage.Sampled(tree)
                        where !sampled.Areas.IsEmpty
                        select (PaneChange)new PaneChange.Painted(key, pane.Painting, sampled.Areas),
            };
            Option<PaneChange> placed = geometryChanged
                ? presented.Filter(tree => priorTree.ForAll(held => held.Placed != tree.Placed))
                    .Map<PaneChange>(static tree => new PaneChange.Placed(tree.Pane, tree.Placed))
                : None;
            Option<PaneChange> spoken = isLive
                ? laid.Spoken.Find(key).Bind(tree => {
                    Option<AccessibilityTree> priorSpoken = prior.Spoken.Find(key).Filter(_ => !fresh);
                    AccessibilityTree heard = priorSpoken.IfNone(AccessibilityTree.Empty);
                    bool unchanged = ReferenceEquals(heard, tree);
                    Seq<AccessibilityNotice> projected = unchanged ? [] : AccessibilityNotice.Between(key, heard, tree, laid.Theme.Host.Format);
                    Seq<AccessibilityNotice> notices = Drafted(projected, (heard, before.Keys.Entering), (tree, after.Keys.Entering)) + Noticed.Find(key).IfNone([]);
                    return unchanged && notices.IsEmpty ? Option<PaneChange>.None : Some<PaneChange>(new PaneChange.Spoken(key, tree, notices));
                })
                : None;
            return new PaneDelta(
                Opened: fresh ? Some<PaneChange>(new PaneChange.Opened(key, pane.Plane)) : None,
                Moved: priorPane.ForAll(held => (held.Region, held.Frame, held.Clip, held.Opacity) != (pane.Region, pane.Frame, pane.Clip, pane.Opacity))
                    ? Some<PaneChange>(new PaneChange.Moved(key, pane.Region, pane.Frame, pane.Clip, pane.Opacity))
                    : None,
                Backed: priorPane.ForAll(held => held.Backdrops != pane.Backdrops)
                    ? Some<PaneChange>(new PaneChange.Backed(key, pane.Backdrops))
                    : None,
                Touchable: touchable,
                Painted: painted,
                Placed: placed,
                Spoken: spoken);
        }).Strict();
        Seq<PaneChange> changes =
            replaced.Map(static PaneChange (pane) => new PaneChange.Closed(pane))
            + deltas.Choose(static delta => delta.Opened)
            + deltas.Choose(static delta => delta.Moved)
            + deltas.Choose(static delta => delta.Backed)
            + deltas.Choose(static delta => delta.Touchable)
            + deltas.Choose(static delta => delta.Painted)
            + deltas.Choose(static delta => delta.Placed)
            + (after.Keys.Entering == before.Keys.Entering && (after.Keys.Entering.IsNone || replaced.IsEmpty)) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Entering(after.Keys.Entering)),
            }
            + deltas.Choose(static delta => delta.Spoken)
            + (after.Pointers.Cursor == before.Pointers.Cursor && replaced.IsEmpty) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Pointing(after.Pointers.Cursor)),
            }
            + (after.Keys.Pane == before.Keys.Pane && !after.Keys.Pane.Exists(key => replaced.Exists(key.Equals))) switch {
                true => [],
                false => Seq<PaneChange>(new PaneChange.Focused(after.Keys.Pane)),
            }
            + Changes
            + gone.Map(static PaneChange (pane) => new PaneChange.Closed(pane));
        return new Dispatch(changes, Effects, schedule) { Taken = Taken, Lifted = Lifted };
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
