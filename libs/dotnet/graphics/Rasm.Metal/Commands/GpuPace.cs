using Rasm.Imaging;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GpuPace {
    public static GpuPace Shared { get; } = new(PaceTypes.scheduling_pace_shared);

    public static GpuPace Frame { get; } = new(PaceTypes.scheduling_pace_frame);

    public static NodaTime.Duration Longest { get; } = NodaTime.Duration.FromMilliseconds(100);

    public NodaTime.Duration Slice { get; }

    public double Share { get; }

    public NodaTime.Duration Timeout { get; }

    public scheduling_pace Parameters => new() { command = (float)Slice.TotalSeconds, share = (float)Share, patience = (float)Timeout.TotalSeconds };

    private GpuPace(scheduling_pace pace) : this(NodaTime.Duration.FromSeconds(pace.command), pace.share, NodaTime.Duration.FromSeconds(pace.patience)) { }

    private GpuPace(NodaTime.Duration slice, double share, NodaTime.Duration timeout) => (Slice, Share, Timeout) = (slice, share, timeout);

    public static Fin<GpuPace> Validated(NodaTime.Duration slice, double share, Option<NodaTime.Duration> timeout = default) {
        NodaTime.Duration wait = timeout.IfNone(Shared.Timeout);
        return Fault.Unless(slice > NodaTime.Duration.Zero && slice <= Longest && share is >= 0.05d and <= 1d && wait.TotalSeconds is >= 0.1d and <= 60d,
            ImagingReason.Range, (slice, share, wait)).Map(_ => new GpuPace(slice, share, wait));
    }

    internal NodaTime.Duration Rest(NodaTime.Duration ran) => ran * (1d / Share - 1d);
}
