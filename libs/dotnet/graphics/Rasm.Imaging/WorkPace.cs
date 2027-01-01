namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WorkPace {
    private static readonly WorkPace s_least = new(PaceTypes.scheduling_pace_least);

    public static WorkPace Shared { get; } = new(PaceTypes.scheduling_pace_shared);
    public static WorkPace Frame { get; } = new(PaceTypes.scheduling_pace_frame);
    public static WorkPace Maximum { get; } = new(PaceTypes.scheduling_pace_most);

    public NodaTime.Duration Slice { get; }
    public double Share { get; }
    public NodaTime.Duration Timeout { get; }

    private WorkPace(scheduling_pace pace) : this(
        NodaTime.Duration.FromSeconds((double)(decimal)pace.command), (double)(decimal)pace.share, NodaTime.Duration.FromSeconds((double)(decimal)pace.timeout)) { }

    private WorkPace(NodaTime.Duration slice, double share, NodaTime.Duration timeout) => (Slice, Share, Timeout) = (slice, share, timeout);

    public scheduling_pace Parameters => new() { command = (float)Slice.TotalSeconds, share = (float)Share, timeout = (float)Timeout.TotalSeconds };

    public static Fin<WorkPace> Validated(NodaTime.Duration slice, double share, Option<NodaTime.Duration> timeout = default) {
        NodaTime.Duration wait = timeout.IfNone(Shared.Timeout);
        return Fault.Unless(slice > s_least.Slice && slice <= Maximum.Slice && share >= s_least.Share && share <= Maximum.Share && wait >= s_least.Timeout && wait <= Maximum.Timeout,
            ImagingReason.Range, (slice, share, wait)).Map(_ => new WorkPace(slice, share, wait));
    }
}
