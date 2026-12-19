using System.Globalization;

namespace Rasm.Data;

// --- [ERRORS] --------------------------------------------------------------------------

public sealed record RetryAfter(object? Subject, NodaTime.Duration Delay) {
    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{Subject} (retry after {Delay.TotalMilliseconds:F0}ms)");
}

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

    internal bool IsRetryable => IsTransient || this == TimedOut;

    public bool IsCauseOf(Error error) => Any(error, reason => reason == this);

    public Fault<DataReason> WithRetryAfter(object? subject, NodaTime.Duration delay, Option<Error> inner = default)
        => Fault.Of(this, delay > NodaTime.Duration.Zero ? new RetryAfter(subject, delay) : subject, inner: inner);

    public static Option<NodaTime.Duration> RetryDelay(Error error)
        => Optional(Delay(error)).Filter(static delay => delay > NodaTime.Duration.Zero);

    private static NodaTime.Duration Delay(Error error)
        => error switch {
            ManyErrors group => group.Errors.Fold(NodaTime.Duration.Zero, static (longest, cause) => NodaTime.Duration.Max(longest, Delay(cause))),
            Fault<DataReason> { Subject: RetryAfter { Delay: var delay } } => delay,
            _ => NodaTime.Duration.Zero,
        };

    internal static bool Any(Error error, Func<DataReason, bool> predicate)
        => error switch {
            ManyErrors group => group.Errors.Exists(cause => Any(cause, predicate)),
            Fault<DataReason> fault => fault.Reason.Exists(predicate),
            _ => false,
        };

    internal static bool All(Error error, Func<DataReason, bool> predicate)
        => error switch {
            ManyErrors group => !group.Errors.IsEmpty && group.Errors.ForAll(cause => All(cause, predicate)),
            Fault<DataReason> fault => fault.Reason.Exists(predicate),
            _ => false,
        };

    internal static bool IsCancelled(Error error)
        => error switch {
            ManyErrors group => group.Errors.Exists(IsCancelled),
            Fault<DataReason> => false,
            _ => error.Is(Errors.Cancelled) || error.HasException<OperationCanceledException>(),
        };

    internal static bool IsPermanentError(Error error)
        => Any(error, static _ => true)
            ? !Any(error, static reason => reason.IsRetryable)
            : IsPermanentNonFault(error);

    private static bool IsPermanentNonFault(Error error)
        => error switch {
            ManyErrors group => !group.Errors.IsEmpty && group.Errors.Exists(IsPermanentNonFault),
            Fault<DataReason> => false,
            _ => error.Is(Errors.Closed)
                || (error.IsExpected && !error.Is(Errors.TimedOut) && !error.Is(Errors.Cancelled))
                || error.Exception.Exists(static ex => ex is ArgumentException or NotSupportedException or UnauthorizedAccessException or FormatException
                    or InvalidDataException or ObjectDisposedException),
        };

    internal static string TelemetryReason(Error error)
        => IsCancelled(error)
            ? "cancelled"
            : FirstReason(error).Map(static reason => reason.Key).IfNone(error.IsExceptional ? "exceptional" : "expected");

    private static Option<DataReason> FirstReason(Error error)
        => error switch {
            ManyErrors group => group.Errors.Choose(FirstReason).Head,
            Fault<DataReason> fault => fault.Reason,
            _ => None,
        };
}
