using System.Numerics;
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

    public int Limit { get; init; } = 3;

    // --- [DRAWING]

    public override View Drawn(Context context)
        => new View.Stack(PhysicalAxis.Vertical, toSeq(Shown.TakeLast(Limit)).Rev().Map(held => Noticed(held.Key, held.Toast, context))) {
            Gap = Gap.Float,
        };

    private View Noticed(Key key, Toast toast, Context context)
        => Timed(key, toast, new Part.Drag<bool>(new Bound<bool>(key, toast.Text, Some(true), edit => edit.Phase == EditPhase.Commit && edit.Change(true).ToOption().Exists(static shown => !shown) ? Dismissed(key) : unitIO) {
            Settable = true,
        }, s_swiped).Drawn(PlotPlane.Cartesian.Unit, Faced(toast, context)));

    private View Timed(Key key, Toast toast, View swiped)
        => swiped with {
            Key = key,
            Behavior = swiped.Behavior with { Expires = Expiring(toast).Map(lifetime => new Expiry(lifetime, Dismissed(key))) },
        };

    private View Faced(Toast toast, Context context)
        => new View.Stack(PhysicalAxis.Horizontal,
            toast.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ProgressStyle.Ring }).ToSeq()
            + Seq<View>(new View.Text(toast.Text).Stretched(PhysicalAxis.Horizontal))
            + toast.Action.Map(static action => (View)new View.Layers(new View.Text(action.Name) { Role = TypeRole.Label }) {
                Style = new(StyleRole.Button),
                Behavior = Behavior.None with { Part = new Part.Press(_ => action.Run) },
                Spoken = Accessible.Derived with { Role = AccessRole.Button },
            }).ToSeq()) {
            Style = new(StyleRole.Strip) { Tint = toast.Hue, States = toast.Progress.Exists(static progress => progress is Progress.Failed) ? [StyleState.Refused] : [] },
            Spoken = Accessible.Derived with { Role = AccessRole.Status, Interrupts = Some(false) },
        };

    private static Option<NodaTime.Duration> Expiring(Toast toast)
        => toast.Progress.ForAll(static progress => progress is Progress.Done) ? Some(Read(new Waits().Reading, toast.Text)) : None;

    private static NodaTime.Duration Read((NodaTime.Duration Least, NodaTime.Duration Each) reading, string text) => NodaTime.Duration.Max(reading.Least, reading.Each * text.Length);
}
