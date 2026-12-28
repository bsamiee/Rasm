using System.ComponentModel;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("How long work holds a GPU or the cores. On a GPU it is cut into commands, and what takes a share under 1 rests after each and lets frames go first. On the processor it takes that share of the cores")]
public sealed record WorkPace {
    [Description("For renders and exports, which leave the display its share")]
    public static WorkPace Shared { get; } = new(PaceTypes.scheduling_pace_shared);

    [Description("For a frame somebody waits to see")]
    public static WorkPace Frame { get; } = new(PaceTypes.scheduling_pace_frame);

    private static readonly WorkPace s_least = new(PaceTypes.scheduling_pace_least);
    private static readonly WorkPace s_most = new(PaceTypes.scheduling_pace_most);

    [Description("Longest a command should hold the GPU")]
    public NodaTime.Duration Slice { get; }

    [Description("Share of the time of the GPU, or of the cores")]
    public double Share { get; }

    [Description("Longest one step may take that cannot be cut")]
    public NodaTime.Duration Timeout { get; }

    public scheduling_pace Parameters => new() { command = (float)Slice.TotalSeconds, share = (float)Share, timeout = (float)Timeout.TotalSeconds };

    private WorkPace(scheduling_pace pace) : this(
        NodaTime.Duration.FromSeconds((double)(decimal)pace.command), (double)(decimal)pace.share, NodaTime.Duration.FromSeconds((double)(decimal)pace.timeout)) { }

    private WorkPace(NodaTime.Duration slice, double share, NodaTime.Duration timeout) => (Slice, Share, Timeout) = (slice, share, timeout);

    public static Fin<WorkPace> Validated(NodaTime.Duration slice, double share, Option<NodaTime.Duration> timeout = default) {
        NodaTime.Duration wait = timeout.IfNone(Shared.Timeout);
        return Fault.Unless(slice > s_least.Slice && slice <= s_most.Slice && share >= s_least.Share && share <= s_most.Share && wait >= s_least.Timeout && wait <= s_most.Timeout,
            ImagingReason.Range, (slice, share, wait)).Map(_ => new WorkPace(slice, share, wait));
    }
}
