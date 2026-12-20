using System.IO.Pipelines;
using NodaTime;

namespace Rasm.Storage.Remote;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RemoteLimits(
    int MaxFrameBytes = 16 * 1024 * 1024,
    int MaxChunkBytes = 256 * 1024,
    int MaxBatchCommands = 1024,
    int MaxFilterNodes = 256,
    int MaxFilterDepth = 32,
    int MaxInValues = 1024) {
    public static RemoteLimits Default { get; } = new();

    internal int ChunkBytes => int.Min(int.Min(MaxChunkBytes, MaxFrameBytes - Frame.ChunkEnvelopeBytes), (int)PipeOptions.Default.PauseWriterThreshold);

    internal RemoteLimits SendingTo(RemoteLimits receiver)
        => this with {
            MaxFrameBytes = int.Min(MaxFrameBytes, receiver.MaxFrameBytes),
            MaxChunkBytes = int.Min(MaxChunkBytes, receiver.MaxChunkBytes),
            MaxBatchCommands = int.Min(MaxBatchCommands, receiver.MaxBatchCommands),
            MaxFilterNodes = int.Min(MaxFilterNodes, receiver.MaxFilterNodes),
            MaxFilterDepth = int.Min(MaxFilterDepth, receiver.MaxFilterDepth),
            MaxInValues = int.Min(MaxInValues, receiver.MaxInValues),
        };

    internal Fin<RemoteLimits> Validated()
        => Fault.Unless(
            MaxFrameBytes >= 1024
                && MaxChunkBytes >= 1
                && MaxBatchCommands >= 1
                && MaxFilterNodes >= 1
                && MaxFilterDepth >= 1
                && MaxInValues >= 1,
            StorageReason.Invalid,
            this).Map(_ => this);
}

public sealed record RemoteAddress(
    Uri Endpoint,
    RemoteCatalog Catalog,
    Option<HttpClient> Client = default,
    Option<Func<HttpRequestMessage, IO<Unit>>> Authenticate = default,
    Option<RemoteLimits> Limits = default) : StoreAddress {
    private static readonly HttpClient s_client = new(new SocketsHttpHandler {
        EnableMultipleHttp2Connections = true,
        PooledConnectionLifetime = TimeSpan.FromMinutes(5),
        KeepAlivePingDelay = TimeSpan.FromMinutes(1),
        AllowAutoRedirect = false,
        UseCookies = false,
    }) {
        Timeout = Timeout.InfiniteTimeSpan,
    };

    public Option<TimeSpan> RequestTimeout { get; init; }

    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(Limits.IfNone(RemoteLimits.Default).Validated()
                .Bind(limits => Fault.Unless(RequestTimeout.ForAll(static deadline => deadline > TimeSpan.Zero && deadline.TotalMilliseconds < uint.MaxValue), StorageReason.Invalid, RequestTimeout)
                    .Map(_ => limits)))
            .Bind(limits => new Connection(this, Client.IfNone(s_client), limits, now).Open());
}
