using Rasm.UI.Accessibility;
using Rasm.UI.Interfaces;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Content<T> where T : notnull {
    public sealed record Pending : Content<T> {
        public Option<T> Prior { get; init; }
        public Option<Progress> Work { get; init; }
    }

    public sealed record Ready(T Value) : Content<T>;

    public sealed record Empty(string Reason) : Content<T>;

    public sealed record Failed(Error Error) : Content<T>;

    public Option<T> Current
        => this switch {
            Pending pending => pending.Prior,
            Ready ready => ready.Value,
            Empty or Failed => None,
        };

    public HashSet<StyleState> States
        => this switch {
            Pending => [StyleState.Busy],
            Ready or Empty => [],
            Failed => [StyleState.Refused],
        };

    public Option<string> Message
        => this switch {
            Pending or Ready => None,
            Empty empty => empty.Reason,
            Failed { Error: { IsExpected: true } error } => error.Message,
            Failed => None,
        };

    public Content<T> Requested(Option<Progress> work) => new Pending { Prior = Current, Work = work };

    public static Content<T> Arrived(Fin<T> arrival) => arrival.Match<Content<T>>(Succ: static value => new Ready(value), Fail: static error => new Failed(error));

    public View Drawn(Func<T, View> ready)
        => this switch {
            Pending pending => pending.Prior.Map(value => ready(value).WithState(StyleState.Busy)).IfNone(() => new ProgressIndicator(pending.Work.IfNone(new Progress.Waiting()))),
            Ready held => ready(held.Value),
            Empty or Failed => Message.Map(text => (View)new View.Text(text) { Role = TypeRole.Note }).IfNone(() => new View.Layers()) with {
                Style = Style.None with { States = States },
                Spoken = Accessible.Derived with { Role = AccessRole.Status },
            },
        };
}

[SmartEnum]
public sealed partial class ProgressStyle {
    public static readonly ProgressStyle Bar = new(ControlForm.Meter), Ring = new(ControlForm.Gauge);

    internal ControlForm Form { get; }
}

public sealed record ProgressIndicator(Progress Progress) : View.Component {
    public ProgressStyle Form { get; init; } = ProgressStyle.Bar;

    public override View Drawn(Context context)
        => Reading.Of(Progress, Form.Form) with {
            Spoken = Accessible.Derived with {
                Role = AccessRole.ProgressBar,
                Value = Measured,
                Help = Progress switch {
                    Progress.Failed failed => failed.Reason.Message,
                    Progress.Waiting or Progress.Running or Progress.Done => None,
                },
            },
        };

    private Option<AccessValue> Measured
        => Progress switch {
            Progress.Running { Work: { IsSome: true } work } => work.Map(static counts => (AccessValue)new AccessValue.Ranged(counts.Done, 0d, counts.Total)),
            Progress.Running running => running.Share.Map(static share => (AccessValue)new AccessValue.Ranged((float)share, 0d, 1d)),
            Progress.Done => new AccessValue.Ranged(1d, 0d, 1d),
            Progress.Waiting or Progress.Failed => None,
        };
}
