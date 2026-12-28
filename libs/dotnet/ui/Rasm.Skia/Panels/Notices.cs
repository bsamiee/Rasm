using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using UnitsNet;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Toast(string Text) {
    public Option<Angle> Hue { get; init; }
    public Option<Progress> Progress { get; init; }
    public Option<(string Name, IO<Unit> Run)> Action { get; init; }

    public Toast In(Messages messages, CultureInfo culture)
        => this with {
            Text = messages.Localized(culture, Text),
            Action = Action.Map(action => (messages.Localized(culture, action.Name), action.Run)),
        };

    internal NodaTime.Duration Lifetime(Waits waits) => NodaTime.Duration.Max(waits.Reading.Least, waits.Reading.Each * new StringInfo(Text).LengthInTextElements);
}

public sealed record Notices(Seq<(Key Key, Toast Toast, NodaTime.Duration Lifetime)> Shown, Func<Key, IO<Unit>> Dismissed) : View.Component {
    private static readonly Key s_surface = Grips.Keyed(0);
    private static readonly Grips<bool> s_swiped = new(static _ => [], static (shown, _, _) => (shown, [])) {
        Placed = Some<Func<bool, Vector2, Option<Key>, KeyModifiers, Option<(bool Value, Key Key)>>>(static (shown, _, _, _) => Some((shown, s_surface))),
        Removed = Some<Func<bool, Seq<Key>, Option<(bool Value, HashMap<Key, Option<Key>> Renames)>>>(static (_, _) => Some((Value: false, Renames: HashMap((s_surface, Option<Key>.None))))),
        DraggedOut = true,
    };

    public int Limit { get; init; } = 3;

    public override View Build(BuildContext context)
        => new Flex(PhysicalAxis.Vertical, toSeq(Shown.TakeLast(Limit)).Rev()
            .Map<View>(held => Faced(held.Key, held.Toast, held.Lifetime, context.Format.Culture))) {
            Gap = Gap.Float,
        };

    private Flex Faced(Key key, Toast toast, NodaTime.Duration lifetime, CultureInfo culture) {
        bool failed = toast.Progress.Exists(static progress => progress is Progress.Failed);
        IO<Unit> dismiss = Dismissed(key);
        return new(PhysicalAxis.Horizontal,
            toast.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Track = ValueTrack.Ring }).ToSeq()
            + Seq(new Text(toast.Text).Stretched(PhysicalAxis.Horizontal))
            + toast.Action.Map<View>(action => Row.Run<Unit>(action.Name, _ => action.Run).Button() with {
                Key = new Key.Named(nameof(Toast.Action)).Under(key),
            }).ToSeq()
            + Seq(Buttons.Dismiss(new Key.Named(nameof(Buttons.Dismiss)).Under(key), Readout.Words.Write(culture, "Dismiss"), dismiss))) {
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
            Spoken = Accessible.Derived with {
                Role = AccessRole.Status,
                Label = toast.Text,
                StatusText = string.IsNullOrWhiteSpace(toast.Text) ? None : Some(toast.Text),
                Live = failed ? AccessLive.Assertive : AccessLive.Polite,
            },
        };
    }
}
