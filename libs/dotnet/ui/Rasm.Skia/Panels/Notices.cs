using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Unicode;
using UnitsNet;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Question<TAnswer>(string Title, TAnswer Initial, params Seq<Group<TAnswer>> Groups) where TAnswer : notnull {
    public Option<string> Accept { get; init; }
    public Option<string> Cancel { get; init; }
    public Option<Key> Focus { get; init; }
    public Option<Entrance> Entrance { get; init; }
    public Arrangement Arrangement { get; init; } = new Arrangement.Form();
    public Emphasis Emphasis { get; init; } = Emphasis.Primary;

    public Question<TAnswer> In(Messages messages, CultureInfo culture) {
        StateScope<TAnswer, TAnswer> scope = StateScope.Localized<TAnswer>(messages, culture);
        return this with { Title = scope.Worded(Title), Accept = Accept.Map(scope.Worded), Cancel = Cancel.Map(scope.Worded), Groups = Groups.Map(group => group.Under(scope)) };
    }
}

public sealed record Toast(string Text) {
    public Option<Angle> Hue { get; init; }
    public Option<Progress> Progress { get; init; }
    public Option<(string Name, IO<Unit> Run)> Action { get; init; }

    public Toast In(Messages messages, CultureInfo culture)
        => this with {
            Text = messages.Localized(culture, Text),
            Action = Action.Map(action => (messages.Localized(culture, action.Name), action.Run)),
        };

    internal NodaTime.Duration Lifetime((NodaTime.Duration Least, NodaTime.Duration Each) reading)
        => NodaTime.Duration.Max(reading.Least, reading.Each * (TextBoundaries.Graphemes(Text).Count - 1));
}

internal sealed record Notices(Seq<(Key Key, Toast Toast, NodaTime.Duration Lifetime)> Shown, Func<Key, IO<Unit>> Dismissed) : View.Component {
    private static readonly Grips<bool> s_swiped = new(static _ => [], static (shown, _, _) => shown) {
        Placed = Some(static (bool shown, Vector2 _, Option<Key> _, KeyModifiers _) => Some((Value: shown, Key: Grips.Keyed(0)))),
        Removed = Some(static (bool _, Seq<Key> _) => Some(new GripEdit<bool>(Value: false))),
        DraggedOut = true,
    };

    public override View Build(BuildContext context)
        => new Flex(PhysicalAxis.Vertical, Shown.Rev()
            .Map<View>(held => Faced(held.Key, held.Toast, held.Lifetime, context.Format.Culture))) {
            Gap = Gap.Float,
        };

    private Flex Faced(Key key, Toast toast, NodaTime.Duration lifetime, CultureInfo culture) {
        bool failed = toast.Progress.Exists(static progress => progress is Progress.Failed);
        IO<Unit> dismiss = Dismissed(key);
        return new(PhysicalAxis.Horizontal,
            toast.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Track = ValueTrack.Ring }).ToSeq()
            + Seq(new Text(toast.Text).Stretched(PhysicalAxis.Horizontal))
            + toast.Action.Map(action => Row.Run<Unit>(action.Name, _ => action.Run).Button() with {
                Key = new Key.Named(nameof(Toast.Action)).Under(key),
            }).ToSeq()
            + Seq<View>(Buttons.Dismiss(new Key.Named(nameof(Buttons.Dismiss)).Under(key), Readout.Words.Write(culture, "Dismiss"), dismiss))) {
            Key = key,
            Align = UnitPoint.Center,
            Style = new(StyleRole.Popover) {
                Tint = toast.Hue,
                States = failed ? [StyleState.Refused] : [],
            },
            Behavior = Behavior.None with {
                Interaction = new Interaction.Drag<bool>(Bound.OnCommit(key, toast.Text, value: true, shown => shown ? unitIO : dismiss), s_swiped) { Arranges = true },
                Expires = toast.Progress.ForAll(static progress => progress is Progress.Done) ? Expiry.Validated(lifetime, dismiss).ToOption() : None,
            },
            Accessibility = new() {
                Role = AccessibilityRole.Status,
                Label = toast.Text,
                StatusText = string.IsNullOrWhiteSpace(toast.Text) ? None : Some(toast.Text),
                Live = failed ? LiveRegion.Assertive : LiveRegion.Polite,
            },
        };
    }
}
