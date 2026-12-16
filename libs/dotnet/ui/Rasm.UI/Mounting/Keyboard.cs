using System.Globalization;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Parts;
using Rasm.UI.Typography;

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

    internal Keyboard Refocused(Option<Focus> next)
        => (next.Map(static focus => focus.Node) == Focused) switch {
            true => this,
            false => this with { Focus = next },
        };

    internal Part Editing(PartOwner owner)
        => owner.Part is Part.Enter entry
            ? Entering.Filter(session => session.Field == new Key.Path(owner.Path)).Map(session => (Part)(entry with {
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
        Option<Focus> focus = Focus.Map(held => (from owner in map.Owner(held.Node)
                                                 from lead in owner.Layout.Lead
                                                 where lead != held.Node && AccessibilityTree.Presents(map, lead)
                                                     && (was.Node(owner.Path).Bind(static layout => layout.Lead) != Some(lead) || !AccessibilityTree.Presents(was, lead))
                                                 select held with { Node = lead }).IfNone(held))
            .Filter(held => AccessibilityTree.Presents(map, held.Node)
            && (map.Owner(held.Node).IsSome || map.ScrollerAt(held.Node).IsSome || map.Triggers.Exists(view => view.Anchor == held.Node)
                || map.Node(held.Node).Exists(static layout => layout.View is View.Plotted { Crosshair.IsSome: true })));
        return this with {
            Focus = focus,
            Entering = Entering.Filter(session => focus.Bind(held => map.Owner(held.Node)).Exists(owner => session.Field == new Key.Path(owner.Path))),
        };
    }

    // --- [SHORTCUTS]

    internal Option<(Keyboard Next, Seq<IO<Unit>> Effects)> Recorded(HitMap map, InputEvent.Pressed pressed, KeyName key)
        => from focus in Focused
           from owner in map.Owner(focus)
           from chord in Optional(owner.Part as Part.Chord)
           let held = Recording.Filter(recording => recording.Field == owner.Path)
           from recorded in (key, pressed.Modifiers, held.IsSome) switch {
               (ConsoleKey.Escape, _, _) => Some((this with { Focus = None, Recording = None }, held.Map(static recording => recording.Track.Cancelled()).IfNone([]))),
               (ConsoleKey.Enter, KeyModifiers.None, true) => held.Map(recording => (this with { Recording = None }, recording.Track.Released(new Gesture.Perform(Act.Confirm)))),
               (ConsoleKey.Enter, KeyModifiers.None, false) => None,
               (char or ConsoleKey, _, _) when pressed.Repeated => Some((this, Seq<IO<Unit>>())),
               (char or ConsoleKey, _, _) => Some(Struck(owner.Path, chord, held.Map(static recording => recording.Chord), pressed)),
           }
           select recorded;

    private (Keyboard Next, Seq<IO<Unit>> Effects) Struck(Seq<Key> owner, Part.Chord chord, Option<Shortcut.Pressed> held, InputEvent.Pressed pressed) {
        (Shortcut.Pressed next, Reply reply) = chord.Struck(new Shortcut.Pressed(pressed.Key) { Modifiers = pressed.Modifiers }, held);
        return (Entered(reply.Track) with { Recording = reply.Track.Map(track => (owner, next, track)) }, reply.Effects);
    }

    internal Option<(Shortcut Shortcut, Seq<Key> Target)> Chorded(HitMap map, Key pane, InputEvent.Pressed pressed) {
        Key first = Focused.Bind(static focus => focus.Head).IfNone(pane);
        return toSeq(map.Panes.Map(static held => held.Tree).OrderBy(tree => tree.Pane != first))
            .Bind(static tree => tree.Shortcuts)
            .Choose(layout => from shortcut in layout.View.Spoken.Shortcut
                              where shortcut.Struck(pressed.Key, pressed.Modifiers) && (Entering.IsNone || !shortcut.Rests)
                              from target in layout.Preorder.Find(held => AccessibilityTree.Presents(map, held.Path))
                              select (Shortcut: shortcut, Target: target.Path))
            .Head;
    }

    // --- [NUMERIC_ENTRY]

    internal static Option<string> Numeric(KeyName key, NumberFormatInfo format)
        => key switch {
            char glyph => glyph.ToString(),
            ConsoleKey digit and >= ConsoleKey.NumPad0 and <= ConsoleKey.NumPad9 => (digit - ConsoleKey.NumPad0).ToString(CultureInfo.InvariantCulture),
            ConsoleKey.Decimal => format.NumberDecimalSeparator,
            ConsoleKey.Subtract => format.NegativeSign,
            ConsoleKey.Add => format.PositiveSign,
            ConsoleKey => None,
        };

    internal static bool StartsNumber(string text, NumberFormatInfo format)
        => (text.Length > 0 && char.IsDigit(text, 0)) || Seq(format, NumberFormatInfo.InvariantInfo).Exists(numbers =>
            string.Equals(text, numbers.NumberDecimalSeparator, StringComparison.Ordinal)
            || string.Equals(text, numbers.PositiveSign, StringComparison.Ordinal)
            || string.Equals(text, numbers.NegativeSign, StringComparison.Ordinal));
}
