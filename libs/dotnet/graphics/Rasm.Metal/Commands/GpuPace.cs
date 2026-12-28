using System.ComponentModel;
using Rasm.Imaging;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("How work takes turns on the GPU. It is cut into commands, and what takes a share under 1 rests after each and lets frames go first")]
public sealed record GpuPace {
    [Description("For renders and exports, which leave the display its share")]
    public static GpuPace Shared { get; } = new(SchedulingTypes.scheduling_pace_shared);

    [Description("For a frame somebody waits to see")]
    public static GpuPace Frame { get; } = new(SchedulingTypes.scheduling_pace_frame);

    private static readonly GpuPace s_least = new(SchedulingTypes.scheduling_pace_least);
    private static readonly GpuPace s_most = new(SchedulingTypes.scheduling_pace_most);

    [Description("Longest a command should hold the GPU")]
    public NodaTime.Duration Slice { get; }

    public double Share { get; }

    [Description("Longest one step may take that cannot be cut")]
    public NodaTime.Duration Timeout { get; }

    internal bool Rests => Share < 1d;

    public scheduling_pace Parameters => new() { command = (float)Slice.TotalSeconds, share = (float)Share, timeout = (float)Timeout.TotalSeconds };

    private GpuPace(scheduling_pace pace) : this(
        NodaTime.Duration.FromSeconds((double)(decimal)pace.command), (double)(decimal)pace.share, NodaTime.Duration.FromSeconds((double)(decimal)pace.timeout)) { }

    private GpuPace(NodaTime.Duration slice, double share, NodaTime.Duration timeout) => (Slice, Share, Timeout) = (slice, share, timeout);

    public static Fin<GpuPace> Validated(NodaTime.Duration slice, double share, Option<NodaTime.Duration> timeout = default) {
        NodaTime.Duration wait = timeout.IfNone(Shared.Timeout);
        return Fault.Unless(slice > s_least.Slice && slice <= s_most.Slice && share >= s_least.Share && share <= s_most.Share && wait >= s_least.Timeout && wait <= s_most.Timeout,
            ImagingReason.Range, (slice, share, wait)).Map(_ => new GpuPace(slice, share, wait));
    }

    internal NodaTime.Duration Rest(NodaTime.Duration ran) => ran * (1d / Share - 1d);
}
