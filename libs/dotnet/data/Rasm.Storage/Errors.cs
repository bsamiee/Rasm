using System.Globalization;
using Rasm.Storage.Serialization;

namespace Rasm.Storage;

// --- [ERRORS] --------------------------------------------------------------------------

public sealed record RetryAfter(object? Subject, NodaTime.Duration Delay) {
    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{Subject} (retry after {Delay.TotalMilliseconds:F0}ms)");
}

[SmartEnum<string>]
[TypeShape(Marshaler = typeof(KeyMarshaler<StorageReason, string, ValidationError>))]
public sealed partial class StorageReason : IFaultReason {
    public static readonly StorageReason NotFound = new(nameof(NotFound), "not found");
    public static readonly StorageReason Taken = new(nameof(Taken), "already exists");
    public static readonly StorageReason Conflict = new(nameof(Conflict), "version conflict");
    public static readonly StorageReason Contended = new(nameof(Contended), "lost to a concurrent transaction");
    public static readonly StorageReason TimedOut = new(nameof(TimedOut), "ended by a server time limit");
    public static readonly StorageReason PreconditionFailed = new(nameof(PreconditionFailed), "precondition failed");
    public static readonly StorageReason Fenced = new(nameof(Fenced), "stale delivery fence");
    public static readonly StorageReason AccessDenied = new(nameof(AccessDenied), "access denied");
    public static readonly StorageReason RangeNotSatisfiable = new(nameof(RangeNotSatisfiable), "range not satisfiable");
    public static readonly StorageReason Unreadable = new(nameof(Unreadable), "unreadable data");
    public static readonly StorageReason Corrupt = new(nameof(Corrupt), "digest or format corrupt");
    public static readonly StorageReason Unavailable = new(nameof(Unavailable), "store unavailable");
    public static readonly StorageReason Throttled = new(nameof(Throttled), "rate limited");
    public static readonly StorageReason Unsupported = new(nameof(Unsupported), "operation unsupported");
    public static readonly StorageReason SchemaBlocked = new(nameof(SchemaBlocked), "schema change blocked");
    public static readonly StorageReason Invalid = new(nameof(Invalid), "invalid input");

    public string Message { get; }

    internal bool IsTransient => this == Contended || this == Unavailable || this == Throttled;

    internal bool IsRetryable => IsTransient || this == TimedOut;

    public bool IsCauseOf(Error error) => Any(error, reason => reason == this);

    public Fault<StorageReason> WithRetryAfter(object? subject, NodaTime.Duration delay, Option<Error> inner = default)
        => Fault.Of(this, delay > NodaTime.Duration.Zero ? new RetryAfter(subject, delay) : subject, inner: inner);

    public static Option<NodaTime.Duration> RetryDelay(Error error)
        => Optional(Delay(error)).Filter(static delay => delay > NodaTime.Duration.Zero);

    private static NodaTime.Duration Delay(Error error)
        => error switch {
            ManyErrors group => group.Errors.Fold(NodaTime.Duration.Zero, static (longest, cause) => NodaTime.Duration.Max(longest, Delay(cause))),
            Fault<StorageReason> { Subject: RetryAfter { Delay: var delay } } => delay,
            _ => NodaTime.Duration.Zero,
        };

    internal static bool Any(Error error, Func<StorageReason, bool> predicate)
        => error switch {
            ManyErrors group => group.Errors.Exists(cause => Any(cause, predicate)),
            Fault<StorageReason> fault => fault.Reason.Exists(predicate),
            _ => false,
        };

    internal static bool All(Error error, Func<StorageReason, bool> predicate)
        => error switch {
            ManyErrors group => !group.Errors.IsEmpty && group.Errors.ForAll(cause => All(cause, predicate)),
            Fault<StorageReason> fault => fault.Reason.Exists(predicate),
            _ => false,
        };

    public static bool IsCancelled(Error error)
        => error switch {
            ManyErrors group => group.Errors.Exists(IsCancelled),
            Fault<StorageReason> => false,
            _ => error.Is(Errors.Cancelled) || error.HasException<OperationCanceledException>(),
        };

    internal static bool IsPermanentError(Error error)
        => Any(error, static _ => true)
            ? !Any(error, static reason => reason.IsRetryable)
            : IsPermanentNonFault(error);

    private static bool IsPermanentNonFault(Error error)
        => error switch {
            ManyErrors group => !group.Errors.IsEmpty && group.Errors.Exists(IsPermanentNonFault),
            Fault<StorageReason> => false,
            _ => error.Is(Errors.Closed)
                || (error.IsExpected && !error.Is(Errors.TimedOut) && !error.Is(Errors.Cancelled))
                || error.Exception.Exists(static ex => ex is ArgumentException or NotSupportedException or UnauthorizedAccessException or FormatException
                    or InvalidDataException or ObjectDisposedException),
        };

    internal static string TelemetryReason(Error error)
        => IsCancelled(error)
            ? "cancelled"
            : FirstReason(error).Map(static reason => reason.Key).IfNone(error.IsExceptional ? "exceptional" : "expected");

    private static Option<StorageReason> FirstReason(Error error)
        => error switch {
            ManyErrors group => group.Errors.Choose(FirstReason).Head,
            Fault<StorageReason> fault => fault.Reason,
            _ => None,
        };
}
