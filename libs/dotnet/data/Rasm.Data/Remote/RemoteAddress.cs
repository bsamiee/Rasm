using NodaTime;

namespace Rasm.Data.Remote;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RemoteAddress(Uri Endpoint, RemoteCatalog Catalog, Option<HttpClient> Client = default, Option<Func<HttpRequestMessage, IO<Unit>>> Authenticate = default)
    : StoreAddress {
    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Client.Match(
            Some: client => new Connection(this, client).Open(now),
            None: () => use(static () => new HttpClient(new SocketsHttpHandler { EnableMultipleHttp2Connections = true, KeepAlivePingDelay = TimeSpan.FromMinutes(1) }) {
                Timeout = Timeout.InfiniteTimeSpan,
            })
                .Bind(client => new Connection(this, client).Open(now))
                .BracketFail());
}
