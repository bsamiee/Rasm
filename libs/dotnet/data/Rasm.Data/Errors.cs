namespace Rasm.Data;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum<string>]
[TypeShape(Marshaler = typeof(KeyMarshaler<DataReason, string, ValidationError>))]
public sealed partial class DataReason : IFaultReason {
    public static readonly DataReason NotFound = new(nameof(NotFound), "not found");
    public static readonly DataReason Taken = new(nameof(Taken), "already exists");
    public static readonly DataReason Conflict = new(nameof(Conflict), "version conflict");
    public static readonly DataReason Contended = new(nameof(Contended), "lost to a concurrent transaction");
    public static readonly DataReason TimedOut = new(nameof(TimedOut), "ended by a server time limit");
    public static readonly DataReason PreconditionFailed = new(nameof(PreconditionFailed), "precondition failed");
    public static readonly DataReason Fenced = new(nameof(Fenced), "stale delivery fence");
    public static readonly DataReason AccessDenied = new(nameof(AccessDenied), "access denied");
    public static readonly DataReason RangeNotSatisfiable = new(nameof(RangeNotSatisfiable), "range not satisfiable");
    public static readonly DataReason Unreadable = new(nameof(Unreadable), "unreadable data");
    public static readonly DataReason Corrupt = new(nameof(Corrupt), "digest or format corrupt");
    public static readonly DataReason Unavailable = new(nameof(Unavailable), "store unavailable");
    public static readonly DataReason Throttled = new(nameof(Throttled), "rate limited");
    public static readonly DataReason Unsupported = new(nameof(Unsupported), "operation unsupported");
    public static readonly DataReason SchemaBlocked = new(nameof(SchemaBlocked), "schema change blocked");
    public static readonly DataReason Invalid = new(nameof(Invalid), "invalid input");

    public string Message { get; }

    internal bool IsTransient => this == Contended || this == Unavailable || this == Throttled;

    public bool IsCauseOf(Error error) => Any(error, reason => reason == this);

    internal static bool Any(Error error, Func<DataReason, bool> predicate) => error.FoldM(static leaf => leaf is Fault<DataReason> fault ? fault.Reason.ToSeq() : []).As().Exists(predicate);
}
