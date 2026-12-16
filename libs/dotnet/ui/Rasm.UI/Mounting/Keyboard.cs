using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Parts;
using Rasm.UI.Typography;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using SuperLinq;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Keyboard {

    // --- [STATE]

    internal static Keyboard Idle { get; } = new();

    internal KeyModifiers Modifiers { get; init; }
    internal Option<Focus> Focus { get; init; }
    internal HashMap<KeyName, Seq<Key>> Held { get; init; }
    internal Option<(Shortcut.Pressed Next, Seq<Key> Node, NodaTime.Duration Due)> Pending { get; init; }
    internal Option<(Seq<Key> Field, Shortcut.Pressed Chord, Track Track)> Recording { get; init; }
    internal Option<TextSession> Entering { get; init; }

    // --- [DERIVED]

    internal Option<Seq<Key>> Focused => Focus.Map(static focus => focus.Node);

    internal Option<Key> Pane => Entering.Map(static session => session.Pane) | Focus.Filter(static focus => focus.Traversed).Bind(static focus => focus.Node.Head);

    // --- [TRANSITIONS]

    internal Option<Focus> Focusing(Option<Seq<Key>> node, bool traversed)
        => node.Map(target => Focus.Filter(focus => focus.Node == target).IfNone(() => new Focus(target, traversed)));

    internal Keyboard Refocused(Option<Focus> next)
        => (next.Map(static focus => focus.Node) == Focused) switch {
            true => this,
            false => this with { Focus = next },
        };

    internal Part Editing(PartOwner owner)
        => owner.Part is Part.Enter entry && Entering.Exists(session => session.Field == new Key.Path(owner.Path))
            ? Entering.Map(session => (Part)(entry with {
                Text = entry.Text with { Value = Some(session.Selection.Text) },
                Selection = Some(new Bound<TextSelection>(entry.Text.Key, entry.Text.Name, Some(session.Selection),
                    edit => entry.Selection.Map(selection => selection.Edited(edit)).IfNone(unitIO))),
            })).IfNone(owner.Part)
            : owner.Part;

    internal Keyboard Entered(Option<Track> track) => this with { Entering = track.Bind(static held => held.Entering) | Entering };

    internal (Keyboard Next, Seq<IO<Unit>> Effects) Committed
        => Recording.Filter(recording => !Focused.Exists(focus => focus.StartsWith(recording.Field)))
            .Map(recording => (Next: this with { Recording = None }, Effects: recording.Track.Released(new Gesture.Perform(Act.Confirm))))
            .IfNone((Next: this, Effects: Seq<IO<Unit>>()));

    internal Keyboard Pruned(HitMap map, HitMap was) {
        Seq<OpenedView> triggered = Openings.Triggered(map);
        Option<Focus> focus = Focus.Map(held => (from owner in map.Owner(held.Node)
                                                  from lead in owner.Layout.Lead
                                                  where lead != held.Node && AccessibilityTree.Presents(map, lead)
                                                      && (was.Node(owner.Path).Bind(static layout => layout.Lead) != Some(lead) || !AccessibilityTree.Presents(was, lead))
                                                  select held with { Node = lead }).IfNone(held))
            .Filter(held => AccessibilityTree.Presents(map, held.Node)
            && (map.Owner(held.Node).IsSome || map.ScrollerAt(held.Node).IsSome || triggered.Exists(view => view.Anchor == held.Node)
                || map.Node(held.Node).Exists(static layout => layout.View is View.Plotted { Crosshair.IsSome: true })));
        return this with { Focus = focus, Entering = Entering.Filter(session => focus.Exists(held => map.Owner(held.Node).Exists(owner => session.Field == new Key.Path(owner.Path)))) };
    }
}
