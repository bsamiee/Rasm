using MessagePack;

namespace Rasm.Data.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MaintenanceMode {
    Inspect,
    Apply,
}

// --- [MODELS] --------------------------------------------------------------------------

[MessagePackObject(true)]
public sealed record Retention(Option<NodaTime.Duration> FinishedWork = default, Option<NodaTime.Duration> SilentSubscribers = default);

[MessagePackObject(true)]
[UnionTag<Created>(0)]
[UnionTag<Removed>(1)]
[UnionTag<Rebuilt>(2)]
[UnionTag<Finding>(3)]
public closed record MaintenanceStep(string Subject) {
    public sealed record Created(string Subject) : MaintenanceStep(Subject);

    public sealed record Removed(string Subject, long Count) : MaintenanceStep(Subject);

    public sealed record Rebuilt(string Subject) : MaintenanceStep(Subject);

    public sealed record Finding(string Subject, string Reason, Option<string> Remedy = default) : MaintenanceStep(Subject);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Maintenance {
    public static Op<Seq<MaintenanceStep>> Run(MaintenanceMode mode, Retention retention)
        => new Planned<Seq<MaintenanceStep>>(Idempotent: true, (target, scope) => Fault
            .Unless(scope.IsNone, DataReason.Unsupported, (Mode: mode, Scope: scope))
            .Bind(_ => target.Maintain(mode, retention)));
}
