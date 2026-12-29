using System.Globalization;
using System.Net.Http.Headers;
using NodaTime;
using Rasm.Storage.Serialization;

namespace Rasm.Storage;

// --- [TYPES] ---------------------------------------------------------------------------

public enum WriteDisposition {
    NotStarted,
    RolledBack,
    Unknown,
    Committed,
    Partial,
}

public sealed record StorageFailure(WriteDisposition Disposition, object? Evidence, Error Cause) : Expected(Cause.Message, Cause.Code, Cause) {
    public static bool CanReplay(Error error)
        => error.CausalChain().OfType<StorageFailure>().All(static failure =>
            failure.Disposition is WriteDisposition.NotStarted or WriteDisposition.RolledBack);

    internal static bool Aborted(Error error)
        => error.ForAllM(static leaf =>
                leaf is StorageFailure { Disposition: WriteDisposition.NotStarted or WriteDisposition.RolledBack } failure && CanReplay(failure.Cause)
                    ? Fin.Succ(unit) : leaf)
            .As().IsSucc;

    public static Error After(Seq<object> receipts, Error cause) => WithReceipts(receipts, cause, WriteDisposition.Committed);

    internal static Error Interrupted(Seq<object> receipts, Error cause) => WithReceipts(receipts, cause, WriteDisposition.Partial);

    private static Error WithReceipts(Seq<object> receipts, Error cause, WriteDisposition completed)
        => receipts.IsEmpty ? cause : new StorageFailure(
            Contains(WriteDisposition.Unknown, cause) ? WriteDisposition.Unknown
                : Contains(WriteDisposition.Partial, cause) ? WriteDisposition.Partial : completed,
            receipts, cause);

    private static bool Contains(WriteDisposition disposition, Error error)
        => error.CausalChain().OfType<StorageFailure>().Any(failure => failure.Disposition == disposition);
}

internal sealed record RetryAfter(object? Subject, NodaTime.Duration Delay) {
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
    public static readonly StorageReason Full = new(nameof(Full), "no space left");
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

    public IO<Error> WithRetryAfter(object? subject, RetryConditionHeaderValue? retry, IO<Instant> now, Option<Error> inner = default)
        => (retry switch {
            { Delta: { } delta } => IO.pure(NodaTime.Duration.FromTimeSpan(delta)),
            { Date: { } date } => now.Map(at => Instant.FromDateTimeOffset(date) - at),
            _ => IO.pure(NodaTime.Duration.Zero),
        }).Map<Error>(delay => WithRetryAfter(subject, delay, inner));

    public static Option<NodaTime.Duration> RetryDelay(Error error)
        => Optional(Causes(error).Choose(static leaf => leaf.Fault.Bind(static fault => fault.SubjectAs<RetryAfter>()).Map(static retry => retry.Delay))
                .Fold(NodaTime.Duration.Zero, NodaTime.Duration.Max))
            .Filter(static delay => delay > NodaTime.Duration.Zero);

    internal static bool Any(Error error, Func<StorageReason, bool> predicate)
        => Causes(error).Exists(leaf => leaf.Fault.Bind(static fault => fault.Reason).Exists(predicate));

    internal static bool All(Error error, Func<StorageReason, bool> predicate)
        => Causes(error) is { IsEmpty: false } leaves && leaves.ForAll(leaf => leaf.Fault.Bind(static fault => fault.Reason).Exists(predicate));

    public static bool IsCancelled(Error error)
        => StorageFailure.CanReplay(error) && Causes(error) is { IsEmpty: false } leaves && leaves.ForAll(Cancelled);

    internal static bool ContainsCancellation(Error error) => Causes(error).Exists(Cancelled);

    private static bool Cancelled((Error Cause, Option<Fault<StorageReason>> Fault) leaf)
        => leaf.Fault.IsNone && (leaf.Cause.Is(Errors.Cancelled) || leaf.Cause.HasException<OperationCanceledException>());

    internal static bool IsPermanentError(Error error) {
        Seq<(Error Cause, Option<Fault<StorageReason>> Fault)> leaves = Causes(error);
        Seq<StorageReason> reasons = leaves.Choose(static leaf => leaf.Fault.Bind(static fault => fault.Reason));
        return reasons.IsEmpty
            ? leaves.Exists(static leaf => leaf.Cause.Is(Errors.Closed)
                || (leaf.Cause.IsExpected && !leaf.Cause.Is(Errors.TimedOut) && !leaf.Cause.Is(Errors.Cancelled))
                || leaf.Cause.Exception.Exists(static thrown => thrown is ArgumentException or NotSupportedException or UnauthorizedAccessException or FormatException
                    or InvalidDataException or ObjectDisposedException))
            : !reasons.Exists(static reason => reason.IsRetryable);
    }

    internal static string TelemetryReason(Error error)
        => IsCancelled(error) ? "cancelled" : Causes(error).Choose(static leaf => leaf.Fault.Bind(static fault => fault.Reason))
            .Head.Map(static reason => reason.Key).IfNone(error.IsExceptional ? "exceptional" : "expected");

    private static Seq<(Error Cause, Option<Fault<StorageReason>> Fault)> Causes(Error error)
        => error.FoldM(static cause => cause switch {
            StorageFailure failure => Causes(failure.Cause),
            Fault<StorageReason> fault => Seq((cause, Some(fault))),
            { IsExpected: true, Inner.IsSome: true } => cause.Inner.ToSeq().Bind(Causes),
            _ => Seq((cause, Option<Fault<StorageReason>>.None)),
        }).As();
}
