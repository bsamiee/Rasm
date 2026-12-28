using System.Drawing;
using NodaTime;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record RenderControl {
    public sealed record Pause(bool Paused) : RenderControl;
    public sealed record Lock(bool Locked) : RenderControl;
    public sealed record Effects(bool Shown) : RenderControl;
    public sealed record Limit(Option<int> Passes) : RenderControl;
}

public sealed record RenderProgress(Size Size, Instant Started, int Pass, Option<int> Limit, bool ForCapture = false) {
    public Option<uint> Frame { get; init; }
    public Option<string> Status { get; init; }
    public Option<Instant> PausedAt { get; init; }
    public Option<double> Done { get; init; }
    public bool Locked { get; init; }
    public bool Effects { get; init; } = true;
    public bool Converged { get; init; }
    public bool Failed { get; init; }

    internal double Portion { get; init; }
    internal int Restarts { get; init; }

    public bool Completed => Failed || (!Locked && Frame.IsSome && Pass > 0 && (Converged || Limit.Map(limit => Pass >= limit).IfNone(ForCapture)));

    public Option<double> Share
        => Converged ? Some(1d) : Done || Limit.Map(limit => limit switch { > 0 => double.Clamp((Pass + Portion) / limit, 0d, 1d), _ => 1d });

    internal bool Rests => Locked || PausedAt.IsSome || Completed || Size is not { Width: > 0, Height: > 0 };

    public RenderProgress With(RenderControl control, Instant now)
        => control switch {
            RenderControl.Pause { Paused: false } => PausedAt.Map(at => this with { Started = Started + (now - at), PausedAt = None }).IfNone(this),
            RenderControl.Pause => this with { PausedAt = PausedAt | Some(now) },
            RenderControl.Lock { Locked: var locked } => this with { Locked = locked },
            RenderControl.Effects { Shown: var shown } => this with { Effects = shown },
            RenderControl.Limit { Passes: var passes } => this with { Limit = passes.Filter(static limit => limit > 0) },
        };

    internal RenderProgress Changed(Instant now) => this with { Started = now, PausedAt = None, Pass = 0, Portion = 0d, Done = None, Converged = false };

    internal RenderProgress Restarted(Instant now) => Changed(now) with { Restarts = Restarts + 1 };

    internal RenderProgress Resized(Size size, Instant now) => Restarted(now) with { Size = size, Frame = None };

    internal RenderProgress Passed(PassOutcome outcome, uint frame)
        => this with {
            Pass = Pass + 1,
            Portion = 0d,
            Frame = Some(frame),
            Converged = outcome is PassOutcome.Converged,
            Done = outcome switch {
                PassOutcome.Converged => Some(1d),
                PassOutcome.Refined { Done: var done } => done,
            },
        };
}
