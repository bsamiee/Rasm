using System.Diagnostics;
using System.Globalization;
using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Mime;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Traversals;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Grasshopper;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ComputeAddress {
    private ComputeAddress(Uri endpoint) => Endpoint = endpoint;

    public Uri Endpoint { get; }

    public Option<string> ApiKey { get; private init; }

    public Option<NodaTime.Duration> Timeout { get; private init; }

    public Option<int> CompressAbove { get; private init; }

    public Option<HttpClient> Client { get; init; }

    public Option<ActivitySource> Activities { get; init; }

    public Option<ILoggerFactory> Logging { get; init; }

    public static Fin<ComputeAddress> From(
        Uri endpoint, Option<string> apiKey = default, Option<NodaTime.Duration> timeout = default, Option<int> compressAbove = default)
        => (Fault.Unless(
                    endpoint.IsAbsoluteUri && (endpoint.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.Ordinal) || endpoint.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.Ordinal))
                        && endpoint.Query.Length is 0 && endpoint.Fragment.Length is 0,
                    RhinoReason.Invalid,
                    endpoint),
                apiKey.Traverse(static key => Fault.Unless(!string.IsNullOrWhiteSpace(key), RhinoReason.Invalid, typeof(ComputeAddress))).As(),
                timeout.Traverse(static span => Fault.Unless(span > NodaTime.Duration.Zero, RhinoReason.OutOfRange, span)).As(),
                compressAbove.Traverse(static floor => Fault.Unless(floor >= 0, RhinoReason.OutOfRange, floor)).As())
            .Apply((_, _, _, _) => new ComputeAddress(endpoint.AbsolutePath.EndsWith('/') ? endpoint : new UriBuilder(endpoint) { Path = $"{endpoint.AbsolutePath}/" }.Uri) {
                ApiKey = apiKey,
                Timeout = timeout,
                CompressAbove = compressAbove,
            })
            .As();
}

public closed record ChildPoolAction {
    public sealed record Fill : ChildPoolAction;

    public sealed record Launch(Option<int> Port = default) : ChildPoolAction;

    public sealed record Shutdown(Option<int> Port = default) : ChildPoolAction;

    public sealed record Recycle(Option<int> Port = default) : ChildPoolAction;

    internal (string Path, Option<int> Port) Route
        => this switch {
            Fill => ("launch-children", None),
            Launch { Port: var port } => ("launch-child", port),
            Shutdown { Port: var port } => ("shutdown-children", port),
            Recycle { Port: var port } => ("recycle-children", port),
        };
}

public sealed record ChildPoolResult(Seq<int> Shutdown, Seq<int> Spawned, Option<int> Active);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ComputeSession : IAsyncDisposable {
    private const string ApiKeyHeader = "RhinoComputeKey";
    private const string MetadataHeader = "Rhino-Compute-Metadata";
    private const string ServerTimingHeader = "Server-Timing";
    private const string AcceptEncodingHeader = "Accept-Encoding";
    private const string Gzip = "gzip";

    private sealed record Reply(string Operation, HttpStatusCode Status, bool Succeeded, byte[] Body, Option<ComputeTimings> Timings) {
        public Fin<Reply> Expected => Succeeded ? this : Rejected;

        public Error Rejected
            => Fault.Of(
                Status switch {
                    HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => RhinoReason.Declined,
                    HttpStatusCode.NotFound => RhinoReason.Missing,
                    HttpStatusCode.MethodNotAllowed => RhinoReason.Unsupported,
                    HttpStatusCode.Conflict => RhinoReason.Taken,
                    HttpStatusCode.BadRequest => RhinoReason.Invalid,
                    HttpStatusCode.RequestTimeout or HttpStatusCode.BadGateway or HttpStatusCode.ServiceUnavailable or HttpStatusCode.GatewayTimeout => RhinoReason.Unavailable,
                    _ => RhinoReason.Failed,
                },
                (Operation, Status),
                inner: Conversions.Present(Encoding.UTF8.GetString(Body).Trim()).Map(static detail => Error.New(detail)));

        public Fin<T> Read<T>(JsonTypeInfo<T> shape) => Expected.Bind(_ => Decoded(shape));

        public Fin<T> Decoded<T>(JsonTypeInfo<T> shape)
            => Try.lift(() => JsonSerializer.Deserialize(Body, shape)).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unreadable, (Operation, Status), inner: error))
                .Bind(value => Optional(value).ToFin(Fault.Of(RhinoReason.Unreadable, (Operation, Status))));

        public Fin<T> Parsed<T>() where T : ISpanParsable<T>
            => Expected.Bind(_ => T.TryParse(Encoding.UTF8.GetString(Body).AsSpan().Trim(), CultureInfo.InvariantCulture, out T? value)
                ? Fin.Succ(value)
                : Fault.Of(RhinoReason.Unreadable, (Operation, Status)));
    }

    private readonly ComputeAddress _address;
    private readonly HttpClient _client;
    private readonly CancellationTokenSource _shutdown = new();
    private readonly Atom<Option<ComputeCapabilities>> _capabilities = Atom(Option<ComputeCapabilities>.None);
    private readonly Atom<bool> _gzip = Atom(value: false);
    private readonly TimeProvider _clock;
    private readonly Microsoft.VisualStudio.Threading.AsyncLazy<Fin<Unit>> _closing;

    private ComputeSession(ComputeAddress address, TimeProvider clock) {
        (_address, _clock) = (address, clock);
        _client = address.Client.IfNone(static () => new HttpClient(new SocketsHttpHandler { AutomaticDecompression = DecompressionMethods.All, AllowAutoRedirect = false }) {
            Timeout = Timeout.InfiniteTimeSpan,
        });
        _closing = new(() => IO.liftAsync(() => _shutdown.CancelAsync().ToUnit())
            .Ensuring(IO.lift(_shutdown.Dispose) >> when(address.Client.IsNone, IO.lift(_client.Dispose)).As())
            .RunSafeAsync().AsTask(), joinableTaskFactory: null);
    }

    public Uri Endpoint => _address.Endpoint;

    public bool IsClosed => _shutdown.IsCancellationRequested;

    public Option<ComputeCapabilities> Capabilities => _capabilities.Value;

    // --- [LIFECYCLE]

    public static IO<ComputeSession> Open(ComputeAddress address, TimeProvider clock, Seq<ComputeRequirement> requirements = default)
        => IO.lift(() => new ComputeSession(address, clock))
            .Transferring(session => requirements.IsEmpty ? IO.pure(session) : session.Negotiate(requirements).Map(_ => session));

    public static IO<T> Use<T>(ComputeAddress address, TimeProvider clock, Func<ComputeSession, IO<T>> body, Seq<ComputeRequirement> requirements = default)
        => Open(address, clock, requirements).Using(body);

    public IO<Unit> Close => IO.liftAsync(() => _closing.GetValueAsync(CancellationToken.None)).Bind(static closed => IO.lift(closed)).Uninterrupted;

    public async ValueTask DisposeAsync()
        => _ = (await Close.RunSafeAsync().ConfigureAwait(false))
            .IfFail(error => _address.Logging.Map(static factory => factory.CreateLogger<ComputeSession>()).Iter(logger => logger.Failed(error)));

    // --- [NEGOTIATION]

    public IO<bool> Health(Option<RequestIdentity> identity = default) => Send(HttpMethod.Get, "healthcheck", None, identity).Map(static reply => reply.Succeeded);

    public IO<bool> KeyAccepted(Option<RequestIdentity> identity = default)
        => Send(HttpMethod.Get, "validate", None, identity).Bind(static reply => IO.lift(reply.Status switch {
            HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => false,
            _ => reply.Expected.Map(static _ => true),
        }));

    public IO<int> ActiveChildren(Option<RequestIdentity> identity = default)
        => Send(HttpMethod.Get, "activechildren", None, identity).Bind(static reply => IO.lift(reply.Parsed<int>()));

    public IO<NodaTime.Duration> IdleSpan(Option<RequestIdentity> identity = default)
        => Send(HttpMethod.Get, "idlespan", None, identity).Bind(static reply => IO.lift(reply.Parsed<double>()
            .Bind(static seconds => Fault.Unless(double.IsFinite(seconds) && seconds >= 0d, RhinoReason.Unreadable, seconds).Map(_ => NodaTime.Duration.FromSeconds(seconds)))));

    public IO<ComputeVersion> Version(Option<RequestIdentity> identity = default)
        => Get("version", ComputeWire.Default.VersionWire, identity).Map(static wire => wire.Decoded);

    public IO<Instant> ServerTime(Option<RequestIdentity> identity = default)
        => Get("servertime", ComputeWire.Default.DateTimeOffset, identity).Map(static time => Instant.FromDateTimeOffset(time));

    public IO<Map<string, string>> RhinoPlugIns(Option<RequestIdentity> identity = default)
        => Get("plugins/rhino/installed", ComputeWire.Default.DictionaryStringString, identity).Map(static installed => toMap(installed.Select(static plugIn => (plugIn.Key, plugIn.Value))));

    public IO<Map<string, string>> GrasshopperPlugIns(Option<RequestIdentity> identity = default)
        => Get("plugins/gh/installed", ComputeWire.Default.DictionaryStringString, identity).Map(static installed => toMap(installed.Select(static plugIn => (plugIn.Key, plugIn.Value))));

    public IO<ScriptRuntime> Scripting(Option<RequestIdentity> identity = default)
        => Get("script/languages", ComputeWire.Default.LanguagesWire, identity).Map(static wire => wire.Decoded);

    public IO<ComputeCapabilities> Probe(ComputeProbe probe = ComputeProbe.All, Option<RequestIdentity> identity = default)
        => from healthy in Health(identity)
           from accepted in KeyAccepted(identity)
           from active in Tolerant(ActiveChildren(identity))
           from idle in Tolerant(IdleSpan(identity))
           from version in Probed(probe, ComputeProbe.Version, Version(identity))
           from time in Probed(probe, ComputeProbe.Version, ServerTime(identity))
           from rhino in Probed(probe, ComputeProbe.PlugIns, RhinoPlugIns(identity))
           from grasshopper in Probed(probe, ComputeProbe.PlugIns, GrasshopperPlugIns(identity))
           from scripting in Probed(probe, ComputeProbe.Scripting, Scripting(identity))
           let capabilities = new ComputeCapabilities(new ProxyStatus(healthy, accepted, active, idle, _gzip.Value), version, time, scripting, rhino, grasshopper)
           from stored in _capabilities.SwapIO(_ => Some(capabilities))
           select capabilities;

    public IO<ComputeCapabilities> Negotiate(Seq<ComputeRequirement> requirements, Option<RequestIdentity> identity = default)
        => Probe(ComputeRequirement.Probes(requirements), identity).Bind(capabilities => IO.lift(capabilities.Supports(requirements)));

    // --- [GEOMETRY]

    public IO<JsonElement> Describe(string route, Option<RequestIdentity> identity = default)
        => IO.lift(GeometryCall.Routed(route)).Bind(routed => Get(routed, ComputeWire.Default.JsonElement, identity));

    public IO<Seq<JsonElement>> Invoke(GeometryCall call, Option<RequestIdentity> identity = default)
        => call.Rows switch {
            [var arguments] => Invoked(call, [], JsonSerializer.SerializeToUtf8Bytes([.. arguments], ComputeWire.Default.JsonElementArray), ComputeWire.Default.JsonElement, identity)
                .Map(static result => Seq(result)),
            var rows => Invoked(call, [("multiple", "true")], JsonSerializer.SerializeToUtf8Bytes([.. rows.Map(static row => row.ToArray())], ComputeWire.Default.JsonElementArrayArray), ComputeWire.Default.JsonElementArray, identity)
                .Map(static results => toSeq(results)),
        };

    // --- [GRASSHOPPER]

    public IO<DefinitionContract> InspectDefinition(DefinitionSource source, Option<RequestIdentity> identity = default)
        => IO.lift(source.Validated).Bind(valid => Sourced(valid, held => held switch {
            DefinitionSource.Pointer { Target: var target, FileName.IsNone: true } =>
                Get(Query("io", [("Pointer", target)]), ComputeWire.Default.IoWire, identity),
            DefinitionSource.Pointer or DefinitionSource.Inline or DefinitionSource.Cached =>
                Send(HttpMethod.Post, "io", Some(JsonSerializer.SerializeToUtf8Bytes(SolveWire.Source(held), ComputeWire.Default.SolveWire)), identity)
                    .Bind(static reply => IO.lift(reply.Read(ComputeWire.Default.IoWire))),
        }))
            .Map(static wire => wire.Decoded);

    public IO<DefinitionSolveResult> SolveDefinition(DefinitionSolveRequest request, Option<RequestIdentity> identity = default)
        => from valid in IO.lift(request.Source.Validated())
           from admitted in IO.lift(request.ValidateInputs)
           from solved in Sourced(valid, held => Send(HttpMethod.Post, "grasshopper", Some(JsonSerializer.SerializeToUtf8Bytes(SolveWire.Solve(request, held), ComputeWire.Default.SolveWire)), identity)
               .Bind(reply => IO.lift(reply.Status switch {
                   HttpStatusCode.OK => reply.Decoded(ComputeWire.Default.SolveWire).Bind(wire => wire.Decoded(request.Context, reply.Timings)),
                   HttpStatusCode.InternalServerError => reply.Decoded(ComputeWire.Default.SolveWire).Bind(wire => wire.Decoded(request.Context, reply.Timings)).Match(
                       Succ: result => result.Errors.IsEmpty ? reply.Rejected : result.Succeeded,
                       Fail: _ => reply.Rejected),
                   _ => reply.Rejected,
               })))
           select solved;

    // --- [SCRIPTING]

    public IO<ScriptEvaluationResult> EvaluateScript(ScriptEvaluationRequest request, Option<RequestIdentity> identity = default)
        => Send(HttpMethod.Post, "script/evaluate", Some(JsonSerializer.SerializeToUtf8Bytes(ScriptWire.Of(request), ComputeWire.Default.ScriptWire)), identity)
            .Bind(reply => IO.lift(reply.Succeeded
                ? reply.Decoded(ComputeWire.Default.ScriptReplyWire).Map(wire => wire.Decoded(request.Language))
                : reply.Decoded(ComputeWire.Default.ScriptFaultWire).Match(Succ: fault => fault.Decoded<ScriptEvaluationResult>(request.Language), Fail: _ => reply.Rejected)));

    // --- [POOL]

    public IO<ChildPoolResult> Children(ChildPoolAction action, Option<RequestIdentity> identity = default)
        => Send(HttpMethod.Post, Query(action.Route.Path, action.Route.Port.Map(static port => ("port", port.ToString(CultureInfo.InvariantCulture))).ToSeq()), None, identity)
            .Bind(static reply => IO.lift(reply.Read(ComputeWire.Default.PoolWire)))
            .Map(static wire => wire.Decoded);

    public IO<long> PurgeCache(Option<RequestIdentity> identity = default)
        => Send(HttpMethod.Post, "cache/purge", None, identity).Bind(static reply => IO.lift(reply.Read(ComputeWire.Default.PurgeWire))).Map(static wire => wire.Purged);

    // --- [TRANSPORT]

    private IO<T> Get<T>(string path, JsonTypeInfo<T> shape, Option<RequestIdentity> identity, [CallerMemberName] string operation = "")
        => Send(HttpMethod.Get, path, None, identity, operation).Bind(reply => IO.lift(reply.Read(shape)));

    private IO<T> Invoked<T>(GeometryCall call, Seq<(string Key, string Value)> query, byte[] body, JsonTypeInfo<T> shape, Option<RequestIdentity> identity)
        => Send(HttpMethod.Post, Query(call.Route, query + call.Projection.Map(static projection => projection.Query).ToSeq()), Some(body), identity, call.Route)
            .Bind(reply => IO.lift(reply.Expected.Bind(accepted => accepted.Body.Length is 0
                ? Fault.Of(RhinoReason.Unfinished, call.Route) : accepted.Decoded(shape))));

    private IO<Reply> Send(HttpMethod method, string path, Option<byte[]> body, Option<RequestIdentity> identity, [CallerMemberName] string operation = "")
        => Traced(operation, identity,
            from open in IO.lift(() => Fault.Unless(!IsClosed, RhinoReason.Unavailable, (Endpoint, operation)))
            from metadata in IO.lift(identity.Traverse(static held => held.Header).As())
            from reply in IO.liftVAsync(env => ExchangeAsync(
                operation, method, path, body, metadata.Map(static held => held.Header), identity.Bind(static held => held.Timeout) | _address.Timeout, env.Token))
            from held in IO.lift(reply)
            select held);

    private async ValueTask<Fin<Reply>> ExchangeAsync(
        string operation, HttpMethod method, string path, Option<byte[]> body, Option<string> metadata, Option<NodaTime.Duration> timeout, CancellationToken token) {
        using CancellationTokenSource deadline = new(timeout.Map(static span => span.ToTimeSpan()).IfNone(Timeout.InfiniteTimeSpan), _clock);
        try {
            using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(token, _shutdown.Token, deadline.Token);
            using HttpRequestMessage request = Request(method, path, body, metadata);
            using HttpResponseMessage response = await _client.SendAsync(request, linked.Token).ConfigureAwait(false);
            _ = _gzip.Swap(held => held || Header(response, AcceptEncodingHeader).Exists(static value => value.Contains(Gzip, StringComparison.OrdinalIgnoreCase)));
            return new Reply(
                operation,
                response.StatusCode,
                response.IsSuccessStatusCode,
                await response.Content.ReadAsByteArrayAsync(linked.Token).ConfigureAwait(false),
                ComputeTimings.Parse(Header(response, ServerTimingHeader)));
        } catch (Exception error) when (!token.IsCancellationRequested && error is OperationCanceledException or HttpRequestException or ObjectDisposedException) {
            return deadline.IsCancellationRequested ? Errors.TimedOut : Fault.Of(RhinoReason.Unavailable, (Endpoint, path), inner: Error.New(error));
        }
    }

    private HttpRequestMessage Request(HttpMethod method, string path, Option<byte[]> body, Option<string> metadata) {
        HttpRequestMessage request = new(method, new Uri(Endpoint, path)) { Content = body.Map(Content).ValueUnsafe() };
        _ = _address.ApiKey.Iter(key => request.Headers.Add(ApiKeyHeader, key));
        _ = metadata.Iter(value => request.Headers.Add(MetadataHeader, value));
        return request;
    }

    private HttpContent Content(byte[] json)
        => _address.CompressAbove.Exists(floor => _gzip.Value && json.Length >= floor)
            ? new ByteArrayContent(Gzipped(json)) { Headers = { ContentType = new MediaTypeHeaderValue(MediaTypeNames.Application.Json), ContentEncoding = { Gzip } } }
            : new ByteArrayContent(json) { Headers = { ContentType = new MediaTypeHeaderValue(MediaTypeNames.Application.Json) } };

    private IO<T> Traced<T>(string operation, Option<RequestIdentity> identity, IO<T> effect)
        => _address.Activities.Match(
            Some: source => identity.Bind(static held => held.Trace).Match(
                Some: link => source.Span(operation, effect, link.Kind, link.Parent),
                None: () => source.Span(operation, effect, ActivityKind.Client)),
            None: () => effect);

    private static IO<T> Sourced<T>(DefinitionSource source, Func<DefinitionSource, IO<T>> send)
        => source switch {
            DefinitionSource.Cached { CacheKey: var key, FallbackBytes: var bytes, FileName: var name } => send(new DefinitionSource.Pointer(key, name))
                | @catch(static error => error.Only(RhinoReason.Invalid, RhinoReason.Missing), _ => send(new DefinitionSource.Inline(bytes, name))),
            DefinitionSource.Inline or DefinitionSource.Pointer => send(source),
        };

    private static IO<Option<T>> Probed<T>(ComputeProbe probe, ComputeProbe flag, IO<T> read) => probe.HasFlag(flag) ? Tolerant(read) : IO.pure(Option<T>.None);

    private static IO<Option<T>> Tolerant<T>(IO<T> read)
        => read.Map(static value => Some(value)) | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Unsupported), static _ => IO.pure(Option<T>.None));

    private static Option<string> Header(HttpResponseMessage response, string name)
        => response.Headers.NonValidated.TryGetValues(name, out HeaderStringValues values) ? Some(values.ToString()) : None;

    private static string Query(string path, Seq<(string Key, string Value)> parameters)
        => parameters.IsEmpty ? path : $"{path}?{string.Join('&', parameters.Map(static parameter => $"{Uri.EscapeDataString(parameter.Key)}={Uri.EscapeDataString(parameter.Value)}"))}";

    private static byte[] Gzipped(byte[] json) {
        using MemoryStream sink = new();
        using (GZipStream gzip = new(sink, CompressionMode.Compress, leaveOpen: true))
            gzip.Write(json);
        return sink.ToArray();
    }
}
