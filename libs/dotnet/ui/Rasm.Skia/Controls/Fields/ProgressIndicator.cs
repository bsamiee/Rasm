using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ProgressIndicator(Progress Progress) : View.Component {
    public ValueTrack Track { get; init; } = ValueTrack.Bar;

    private StyleRole Role => Track is ValueTrack.Line ? StyleRole.Track : StyleRole.Spinner;

    public override View Build(BuildContext context)
        => Progress switch {
            Progress.Running { Work: var work } running => running.Share.Match(Some: share => Filled(share, work), None: Busy),
            Progress.Waiting => Busy(),
            Progress.Done => new Layers {
                Style = new(StyleRole.Status) { States = [StyleState.Good] },
                Spoken = Accessible.Derived with { Role = AccessRole.ProgressBar, Value = new AccessValue.Ranged(1d, 0d, 1d) },
            },
            Progress.Failed { Reason: var reason } => new Layers {
                Style = new(StyleRole.Status) { States = [StyleState.Refused] },
                Behavior = Behavior.None with { Help = new Text(reason.Message) { Role = TypeRole.Note } },
                Spoken = Accessible.Derived with { Role = AccessRole.Status, StatusText = reason.Message },
            },
        };

    private View Filled(Fraction share, Option<(long Done, long Total)> work)
        => Track.Filled(share, StyleRole.Span) with {
            Style = Role,
            Spoken = Accessible.Derived with {
                Role = AccessRole.ProgressBar,
                Value = work.Map(static counts => (AccessValue)new AccessValue.Ranged(counts.Done, 0d, counts.Total))
                    || Some<AccessValue>(new AccessValue.Ranged((float)share, 0d, 1d)),
            },
        };

    private View Busy() {
        Layers busy = new() {
            Style = new(Role) { States = [StyleState.Busy] },
            Spoken = Accessible.Derived with { Role = AccessRole.ProgressBar },
        };
        return Track is ValueTrack.Line { Along: var along } ? busy.Stretched(along) : busy;
    }
}
