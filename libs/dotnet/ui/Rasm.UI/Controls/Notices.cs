using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Notices(Seq<(Key Key, Toast Toast)> Shown, Func<Key, IO<Unit>> Dismissed) : View.Component {

    // --- [STATE]

    private static readonly Key s_surface = new Key.Ordinal(0);
    private static readonly Grips<bool> s_swiped = new(static _ => [], static (shown, _, _) => (shown, [])) {
        Placed = static (shown, _, _) => Some((shown, s_surface)),
        Removed = static (_, _) => Some((Value: false, Renames: HashMap((s_surface, Option<Key>.None)))),
        DraggedOut = true,
    };
    private static readonly (NodaTime.Duration Least, NodaTime.Duration Each) s_reading = new Waits().Reading;

    public int Limit { get; init; } = 3;

    // --- [DRAWING]

    public override View Drawn(Context context)
        => new View.Stack(PhysicalAxis.Vertical, toSeq(Shown.TakeLast(Limit)).Rev().Map(held => new Part.Drag<bool>(
            new Bound<bool>(held.Key, held.Toast.Text, Some(true), edit => edit.Phase == EditPhase.Commit && edit.Change(true).ToOption().Exists(static shown => !shown) ? Dismissed(held.Key) : unitIO) {
                Settable = true,
            },
            s_swiped).Drawn(PlotPlane.Cartesian.Unit, Faced(held.Key, held.Toast)) with {
            Key = held.Key,
        })) {
            Gap = Gap.Float,
        };

    private View Faced(Key key, Toast toast)
        => new View.Stack(PhysicalAxis.Horizontal,
            toast.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ProgressStyle.Ring }).ToSeq()
            + Seq<View>(new View.Text(toast.Text).Stretched(PhysicalAxis.Horizontal))
            + toast.Action.Map(static action => (View)new View.Layers(new View.Text(action.Name) { Role = TypeRole.Label }) {
                Style = new(StyleRole.Button),
                Behavior = Behavior.None with { Part = new Part.Press(_ => action.Run) },
                Spoken = Accessible.Derived with { Role = AccessRole.Button },
            }).ToSeq()) {
            Style = new(StyleRole.Popover) {
                Tint = toast.Hue,
                States = toast.Progress.Exists(static progress => progress is Progress.Failed) ? [StyleState.Refused] : [],
            },
            Behavior = Behavior.None with {
                Expires = toast.Progress.ForAll(static progress => progress switch {
                    Progress.Done => true,
                    Progress.Waiting or Progress.Running or Progress.Failed => false,
                })
                    ? Some(new Expiry(NodaTime.Duration.Max(s_reading.Least, s_reading.Each * toast.Text.Length), Dismissed(key)))
                    : None,
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Status, Interrupts = Some(false) },
        };
}
