using System.Globalization;
using Nerdbank.MessagePack;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Remote;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Refusal(StorageReason Reason, string Subject, Option<int> Index, Option<NodaTime.Duration> RetryAfter = default) {
    internal static Seq<Refusal> Of(Error error)
        => Causes(error).FoldM(static leaf => Seq(leaf switch {
            Fault<StorageReason> { Subject: RetryAfter { Subject: var subject, Delay: var delay } } fault
                => new Refusal(fault.Reason.IfNone(StorageReason.Unavailable), string.Create(CultureInfo.InvariantCulture, $"{subject}"), fault.Index, Some(delay)),
            Fault<StorageReason> fault
                => new Refusal(fault.Reason.IfNone(StorageReason.Unavailable), string.Create(CultureInfo.InvariantCulture, $"{fault.Subject}"), fault.Index),
            _ => new Refusal(leaf.Is(Errors.TimedOut) ? StorageReason.TimedOut : leaf.Exception.Bind(Transport).IfNone(StorageReason.Unavailable), leaf.Message, None),
        })).As() switch {
            { IsEmpty: true } => [new Refusal(StorageReason.Unavailable, error.Message, None)],
            var refusals => refusals,
        };

    internal static Error Raised(Seq<Refusal> refusals)
        => refusals switch {
            { IsEmpty: true } => Fault.Of(StorageReason.Unavailable, typeof(Frame.Closed)),
            _ => Error.Many(refusals.Map<Error>(static refusal => Fault.Of(refusal.Reason,
                refusal.RetryAfter.Match<object>(Some: delay => new RetryAfter(refusal.Subject, delay), None: () => refusal.Subject), refusal.Index))),
        };

    private static Error Causes(Error error)
        => Unwrap(error) switch {
            ManyErrors many => Error.Many(many.Errors.Map(Causes)),
            StorageFailure failure => Causes(failure.Cause),
            var cause => cause,
        };

    internal static Error Unwrap(Error error)
        => error switch {
            ManyErrors many => Error.Many(many.Errors.Map(Unwrap)),
            _ when error.IsType<StorageFailure>() => error,
            _ => error.Exception.Bind(Unwrapped).IfNone(error),
        };

    private static Option<Error> Unwrapped(Exception thrown)
        => thrown switch {
            ErrorException raised => Some(raised.ToError()),
            { InnerException: { } inner } => Unwrapped(inner),
            _ => None,
        };

    internal static Option<StorageReason> Transport(Exception thrown)
        => thrown switch {
            OperationCanceledException { InnerException: TimeoutException } or TimeoutException => Some(StorageReason.TimedOut),
            OperationCanceledException => None,
            MessagePackSerializationException { InnerException: { } inner } => Transport(inner) || Some(StorageReason.Unreadable),
            HttpRequestException { HttpRequestError: HttpRequestError.UserAuthenticationError } => Some(StorageReason.AccessDenied),
            HttpRequestException { HttpRequestError: HttpRequestError.VersionNegotiationError or HttpRequestError.ExtendedConnectNotSupported }
                => Some(StorageReason.Unsupported),
            HttpRequestException { HttpRequestError: HttpRequestError.InvalidResponse } or MessagePackSerializationException or EndOfStreamException
                => Some(StorageReason.Unreadable),
            HttpRequestException or IOException => Some(StorageReason.Unavailable),
            _ => None,
        };
}

internal interface IValueReply<out TValue> {
    public TValue Value { get; }
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record Reply {
    internal static Fin<T> At<T>(Seq<Reply> values, int index) where T : class
        => index >= 0 && index < values.Count && values[index] is T reply
            ? reply
            : Fault.Of(StorageReason.Unreadable, (Expected: typeof(T), Index: index, Received: values.Count));

    internal static Fin<RecordedEvent<TResult>> Convert<T, TResult>(RecordedEvent<T> recorded, Func<T, Fin<TResult>> convert)
        where T : class where TResult : class => convert(recorded.Data).Map(data => new RecordedEvent<TResult>(recorded.Stream, recorded.Version, recorded.Sequence, recorded.At, data, recorded.Tags));

    internal static Fin<Hit<TResult>> Convert<T, TResult>(Hit<T> hit, Func<T, Fin<TResult>> convert) where T : class where TResult : class
        => convert(hit.Value).Map(value => new Hit<TResult>(value, hit.Score, hit.Highlights));

    internal sealed record Void : Reply;

    internal sealed record Flag(bool Value) : Reply, IValueReply<bool>;

    internal sealed record Count(Option<long> Value) : Reply, IValueReply<Option<long>>;

    internal sealed record Revised(Revision Value) : Reply, IValueReply<Revision>;

    internal sealed record Document(Option<Stored<EncodedBytes>> Value) : Reply, IValueReply<Option<Stored<EncodedBytes>>>;

    internal sealed record Documents(Seq<Stored<Unit>> Value) : Reply, IValueReply<Seq<Stored<Unit>>>;

    internal sealed record Entry(Option<(EncodedBytes Value, Revision Revision)> Value) : Reply, IValueReply<Option<(EncodedBytes Value, Revision Revision)>>;

    internal sealed record Strings(Seq<string> Value) : Reply, IValueReply<Seq<string>>;

    internal sealed record Encoded(Seq<EncodedBytes> Value) : Reply, IValueReply<Seq<EncodedBytes>>;

    internal sealed record SchemaSteps(Seq<SchemaStep> Value) : Reply, IValueReply<Seq<SchemaStep>>;

    internal sealed record MaintenanceSteps(Seq<MaintenanceStep> Value) : Reply, IValueReply<Seq<MaintenanceStep>>;

    internal sealed record Receipt(StreamReceipt Value) : Reply, IValueReply<StreamReceipt>;

    internal sealed record Events(Seq<RecordedEvent<EncodedBytes>> Value) : Reply, IValueReply<Seq<RecordedEvent<EncodedBytes>>>;

    internal sealed record Work(WriteOutcome<WorkId> Value) : Reply, IValueReply<WriteOutcome<WorkId>>;

    internal sealed record Leases(Seq<Lease<EncodedBytes, EncodedBytes>> Value) : Reply, IValueReply<Seq<Lease<EncodedBytes, EncodedBytes>>>;

    internal sealed record LeaseStatus(LeaseOutcome Value) : Reply, IValueReply<LeaseOutcome>;

    internal sealed record WorkItems(Seq<WorkItem<EncodedBytes, EncodedBytes>> Value) : Reply, IValueReply<Seq<WorkItem<EncodedBytes, EncodedBytes>>>;

    internal sealed record Blobs(Seq<BlobMeta> Value) : Reply, IValueReply<Seq<BlobMeta>>;

    internal sealed record File(WriteOutcome<FileReceipt> Value) : Reply, IValueReply<WriteOutcome<FileReceipt>>;

    internal sealed record Link(Uri Value) : Reply, IValueReply<Uri>;

    internal sealed record Manifests(Seq<StageManifest> Value) : Reply, IValueReply<Seq<StageManifest>>;

    internal sealed record Hits(Seq<Hit<EncodedBytes>> Value) : Reply, IValueReply<Seq<Hit<EncodedBytes>>>;

    internal sealed record DocumentValues(Seq<Stored<EncodedBytes>> Value) : Reply, IValueReply<Seq<Stored<EncodedBytes>>>;

    internal sealed record LeaseResult(LeaseTransition Value) : Reply, IValueReply<LeaseTransition>;

    internal sealed record WorkSummaries(Seq<WorkSummary> Value) : Reply, IValueReply<Seq<WorkSummary>>;
}
