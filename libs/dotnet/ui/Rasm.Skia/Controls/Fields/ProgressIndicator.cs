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
                Accessibility = new() { Role = AccessibilityRole.ProgressBar, Range = new AccessibilityRange(1d, 0d, 1d) },
            },
            Progress.Failed { Reason: var reason } => new Layers {
                Style = new(StyleRole.Status) { States = [StyleState.Refused] },
                Behavior = Behavior.None with { Help = new Text(reason.Message) { Role = TypeRole.Note } },
                Accessibility = new() { Role = AccessibilityRole.Status, StatusText = reason.Message },
            },
        };

    private View Filled(Fraction share, Option<(long Done, long Total)> work)
        => Track.Filled(share, StyleRole.Span) with {
            Style = Role,
            Accessibility = new() {
                Role = AccessibilityRole.ProgressBar,
                Range = work.Map(static counts => new AccessibilityRange(counts.Done, 0d, counts.Total)).IfNone(() => new AccessibilityRange((float)share, 0d, 1d)),
            },
        };

    private View Busy() {
        Layers busy = new() {
            Style = new(Role) { States = [StyleState.Busy] },
            Accessibility = new() { Role = AccessibilityRole.ProgressBar },
        };
        return Track is ValueTrack.Line { Along: var along } ? busy.Stretched(along) : busy;
    }
}
