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
using Microsoft.VisualStudio.Threading;
using ModelContextProtocol.Client;
using NodaTime;
using Rasm.Telemetry;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Documents.Host;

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
                    endpoint.IsAbsoluteUri && (endpoint.Scheme == Uri.UriSchemeHttp || endpoint.Scheme == Uri.UriSchemeHttps) && endpoint.Query.Length is 0 && endpoint.Fragment.Length is 0,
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

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ComputeSession : IAsyncDisposable {
    private const string ApiKeyHeader = "RhinoComputeKey";
    private const string MetadataHeader = "Rhino-Compute-Metadata";
    private const string ServerTimingHeader = "Server-Timing";
    private const string AcceptEncodingHeader = "Accept-Encoding";
    private const string Gzip = "gzip";
    private const string McpPath = "mcp";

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
    private readonly Option<HttpClient> _owned;
    private readonly CancellationTokenSource _shutdown = new();
    private readonly Ref<Option<HashSet<McpClient>>> _documents = Ref(Some(HashSet<McpClient>()));
    private readonly Atom<Option<ComputeCapabilities>> _capabilities = Atom(Option<ComputeCapabilities>.None);
    private readonly Atom<bool> _gzip = Atom(false);
    private readonly TimeProvider _clock;
    private readonly AsyncLazy<Fin<Unit>> _closing;

    private ComputeSession(ComputeAddress address, TimeProvider clock, HttpClient client, Option<HttpClient> owned) {
        (_address, _clock, _client, _owned) = (address, clock, client, owned);
        _closing = new AsyncLazy<Fin<Unit>>(() => Closing.RunSafeAsync().AsTask(), joinableTaskFactory: null);
    }

    public Uri Endpoint => _address.Endpoint;

    public bool IsClosed => _documents.Value.IsNone;

    public Option<ComputeCapabilities> Capabilities => _capabilities.Value;

    private ILoggerFactory? Logging => _address.Logging.ValueUnsafe();

    // --- [LIFECYCLE]

    public static IO<ComputeSession> Open(ComputeAddress address, TimeProvider clock, Seq<ComputeRequirement> requirements = default)
        => IO.lift(() => address.Client.Match(
                Some: borrowed => new ComputeSession(address, clock, borrowed, None),
                None: () => Owning(address, clock, new HttpClient(new SocketsHttpHandler { AutomaticDecompression = DecompressionMethods.All, AllowAutoRedirect = false }) {
                    Timeout = Timeout.InfiniteTimeSpan,
                })))
            .Transferring(session => requirements.IsEmpty ? IO.pure(session) : session.Negotiate(requirements).Map(_ => session));

    public static IO<T> Use<T>(ComputeAddress address, TimeProvider clock, Func<ComputeSession, IO<T>> body, Seq<ComputeRequirement> requirements = default)
        => Open(address, clock, requirements).Using(body);

    public IO<Unit> Close => IO.liftAsync(() => _closing.GetValueAsync()).Bind(static closed => IO.lift(closed)).Uninterrupted;

    public async ValueTask DisposeAsync()
        => _ = (await Close.RunSafeAsync().ConfigureAwait(false))
            .IfFail(error => _address.Logging.Map(static factory => factory.CreateLogger<ComputeSession>()).Iter(logger => logger.Failed(error)));

    private IO<Unit> Closing
        => _documents.Exchange(static _ => None)
            .Bind(static documents => Calls.Each(toSeq(documents.IfNone(HashSet<McpClient>())).Map(static client => IO.liftVAsync(() => client.DisposeAsync().ToUnit()))))
            .Map(static _ => unit)
            .Ensuring(IO.liftAsync(() => _shutdown.CancelAsync().ToUnit()).Bind(_ => IO.lift(_shutdown.Dispose)).Bind(_ => IO.lift(() => _owned.Iter(static client => client.Dispose()))));

    private static ComputeSession Owning(ComputeAddress address, TimeProvider clock, HttpClient client) => new(address, clock, client, Some(client));

    // --- [NEGOTIATION]

    public IO<bool> Health(Option<RequestIdentity> identity = default) => Send(HttpMethod.Get, "healthcheck", None, identity).Map(static reply => reply.Succeeded);

    public IO<bool> KeyAccepted(Option<RequestIdentity> identity = default)
        => Send(HttpMethod.Get, "validate", None, identity).Bind(static reply => IO.lift<bool>(reply.Status switch {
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

    public IO<bool> McpEnabled(Option<RequestIdentity> identity = default)
        => Send(HttpMethod.Delete, McpPath, None, identity).Map(static reply => reply.Status is HttpStatusCode.BadRequest);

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
           from mcp in Probed(probe, ComputeProbe.Mcp, McpEnabled(identity))
           let capabilities = new ComputeCapabilities(new ProxyStatus(healthy, accepted, active, idle, _gzip.Value), version, time, scripting, rhino, grasshopper, mcp)
           from stored in _capabilities.SwapIO(_ => Some(capabilities))
           select capabilities;

    public IO<ComputeCapabilities> Negotiate(Seq<ComputeRequirement> requirements, Option<RequestIdentity> identity = default)
        => Probe(ComputeRequirement.Probes(requirements), identity).Bind(capabilities => IO.lift(capabilities.Supports(requirements)));

    // --- [GEOMETRY]

    public IO<JsonElement> Describe(string route, Option<RequestIdentity> identity = default)
        => IO.lift(GeometryCall.Routed(route)).Bind(routed => Get(routed, ComputeWire.Default.JsonElement, identity));

    public IO<Seq<JsonElement>> Invoke(GeometryCall call, Option<RequestIdentity> identity = default)
        => call.Rows switch {
            [var arguments] => Invoked(call, [], Encoded([.. arguments], ComputeWire.Default.JsonElementArray), ComputeWire.Default.JsonElement, identity)
                .Map(static result => Seq(result)),
            var rows => Invoked(call, [("multiple", "true")], Encoded([.. rows.Map(static row => row.ToArray())], ComputeWire.Default.JsonElementArrayArray), ComputeWire.Default.JsonElementArray, identity)
                .Map(static results => toSeq(results)),
        };

    // --- [GRASSHOPPER]

    public IO<DefinitionContract> InspectDefinition(DefinitionSource source, Option<RequestIdentity> identity = default)
        => IO.lift(source.Validated).Bind(valid => Sourced(valid, held => Send(HttpMethod.Post, "io", Some(Encoded(SolveWire.Source(held), ComputeWire.Default.SolveWire)), identity)
                .Bind(static reply => IO.lift(reply.Read(ComputeWire.Default.IoWire)))))
            .Map(static wire => wire.Decoded);

    public IO<DefinitionSolveResult> SolveDefinition(DefinitionSolveRequest request, Option<RequestIdentity> identity = default)
        => from valid in IO.lift(request.Source.Validated())
           from admitted in IO.lift(request.Contract.Traverse(contract => contract.ValidateInputs(request.Inputs)).As())
           from solved in Sourced(valid, held => Send(HttpMethod.Post, "grasshopper", Some(Encoded(SolveWire.Solve(request, held), ComputeWire.Default.SolveWire)), identity)
               .Bind(static reply => IO.lift<DefinitionSolveResult>(reply.Status switch {
                   HttpStatusCode.OK => reply.Decoded(ComputeWire.Default.SolveWire).Bind(wire => wire.Decoded(reply.Timings)),
                   HttpStatusCode.InternalServerError => reply.Decoded(ComputeWire.Default.SolveWire).Bind(wire => wire.Decoded(reply.Timings)).Match(
                       Succ: result => result.Errors.IsEmpty ? Fin.Fail<DefinitionSolveResult>(reply.Rejected) : result.Succeeded,
                       Fail: _ => Fin.Fail<DefinitionSolveResult>(reply.Rejected)),
                   _ => reply.Rejected,
               })))
           select solved;

    // --- [SCRIPTING]

    public IO<ScriptEvaluationResult> EvaluateScript(ScriptEvaluationRequest request, Option<RequestIdentity> identity = default)
        => Send(HttpMethod.Post, "script/evaluate", Some(Encoded(ScriptWire.Of(request), ComputeWire.Default.ScriptWire)), identity)
            .Bind(reply => IO.lift(reply.Succeeded
                ? reply.Decoded(ComputeWire.Default.ScriptReplyWire).Map(wire => wire.Decoded(request.Language))
                : reply.Decoded(ComputeWire.Default.ScriptFaultWire).Match(Succ: fault => fault.Decoded<ScriptEvaluationResult>(request.Language), Fail: _ => Fin.Fail<ScriptEvaluationResult>(reply.Rejected))));

    // --- [POOL]

    public IO<ChildPoolResult> Children(ChildPoolAction action, Option<RequestIdentity> identity = default)
        => Send(HttpMethod.Post, Query(action.Route.Path, action.Route.Port.Map(static port => ("port", port.ToString(CultureInfo.InvariantCulture))).ToSeq()), None, identity)
            .Bind(static reply => IO.lift(reply.Read(ComputeWire.Default.PoolWire)))
            .Map(static wire => wire.Decoded);

    public IO<long> PurgeCache(Option<RequestIdentity> identity = default)
        => Send(HttpMethod.Post, "cache/purge", None, identity).Bind(static reply => IO.lift(reply.Read(ComputeWire.Default.PurgeWire))).Map(static wire => wire.Purged);

    // --- [DOCUMENTS]

    public IO<McpClient> OpenDocument(Option<McpClientOptions> options = default, Option<RequestIdentity> identity = default)
        => Traced(nameof(OpenDocument), identity,
            from open in IO.lift(() => Fault.Unless(!IsClosed, RhinoReason.Unavailable, (Endpoint, McpPath)))
            from metadata in IO.lift(identity.Traverse(static held => held.Header).As())
            from client in IO.liftAsync(env => McpClient.CreateAsync(Transport(metadata.Map(static held => held.Header)), options.ValueUnsafe(), Logging, env.Token))
                | @catch(static error => error.IsExceptional, error => IO.fail<McpClient>(Fault.Of(
                    error.Exception.Exists(static thrown => thrown is HttpRequestException { StatusCode: HttpStatusCode.NotFound }) ? RhinoReason.Unsupported : RhinoReason.Unavailable,
                    (Endpoint, McpPath),
                    inner: error)))
            from tracked in _documents.Exchange(held => held.Map(documents => documents.AddOrUpdate(client)))
            from admitted in tracked.IsSome
                ? IO.pure(client)
                : IO.liftVAsync(() => client.DisposeAsync().ToUnit()).Bind(_ => IO.fail<McpClient>(Fault.Of(RhinoReason.Unavailable, (Endpoint, McpPath))))
            select admitted);

    public IO<Unit> ReleaseDocument(McpClient client)
        => _documents.Exchange(held => held.Map(documents => documents.Remove(client))).Bind(_ => IO.liftVAsync(() => client.DisposeAsync().ToUnit())).Uninterrupted;

    public IO<T> UseDocument<T>(Func<McpClient, IO<T>> body, Option<McpClientOptions> options = default, Option<RequestIdentity> identity = default)
        => OpenDocument(options, identity).Using(body, ReleaseDocument);

    // --- [TRANSPORT]

    private IO<T> Get<T>(string path, JsonTypeInfo<T> shape, Option<RequestIdentity> identity, [CallerMemberName] string operation = "")
        => Send(HttpMethod.Get, path, None, identity, operation).Bind(reply => IO.lift(reply.Read(shape)));

    private IO<T> Invoked<T>(GeometryCall call, Seq<(string Key, string Value)> query, byte[] body, JsonTypeInfo<T> shape, Option<RequestIdentity> identity)
        => Send(HttpMethod.Post, Query(call.Route, query + call.Projection.Map(static projection => projection.Query).ToSeq()), Some(body), identity, call.Route)
            .Bind(reply => IO.lift(reply.Body.Length is 0 ? Fault.Of(RhinoReason.Unfinished, call.Route) : reply.Read(shape)));

    private IO<Reply> Send(HttpMethod method, string path, Option<byte[]> body, Option<RequestIdentity> identity, [CallerMemberName] string operation = "")
        => Traced(operation, identity,
            from open in IO.lift(() => Fault.Unless(!IsClosed, RhinoReason.Unavailable, (Endpoint, operation)))
            from metadata in IO.lift(identity.Traverse(static held => held.Header).As())
            from reply in IO.liftVAsync(env => Exchange(
                operation, method, path, body, metadata.Map(static held => held.Header), identity.Bind(static held => held.Timeout) | _address.Timeout, env.Token))
            from held in IO.lift(reply)
            select held);

    private async ValueTask<Fin<Reply>> Exchange(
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
        _ = Headers(metadata).Iter(header => request.Headers.TryAddWithoutValidation(header.Name, header.Value));
        return request;
    }

    private HttpContent Content(byte[] json)
        => _address.CompressAbove.Exists(floor => _gzip.Value && json.Length >= floor)
            ? new ByteArrayContent(Gzipped(json)) { Headers = { ContentType = new MediaTypeHeaderValue(MediaTypeNames.Application.Json), ContentEncoding = { Gzip } } }
            : new ByteArrayContent(json) { Headers = { ContentType = new MediaTypeHeaderValue(MediaTypeNames.Application.Json) } };

    private Seq<(string Name, string Value)> Headers(Option<string> metadata)
        => _address.ApiKey.Map(static key => (ApiKeyHeader, key)).ToSeq() + metadata.Map(static held => (MetadataHeader, held)).ToSeq();

    private HttpClientTransport Transport(Option<string> metadata)
        => new(
            new HttpClientTransportOptions {
                Endpoint = new Uri(Endpoint, McpPath),
                TransportMode = HttpTransportMode.StreamableHttp,
                EnableStandaloneGetStream = false,
                AdditionalHeaders = Headers(metadata).ToDictionary(static header => header.Name, static header => header.Value),
            },
            _client,
            Logging);

    private IO<T> Traced<T>(string operation, Option<RequestIdentity> identity, IO<T> effect)
        => _address.Activities.Match(
            Some: source => identity.Bind(static held => held.Trace).Match(
                Some: link => source.Span(operation, effect, link.Kind, link.Parent),
                None: () => source.Span(operation, effect, ActivityKind.Client)),
            None: () => effect);

    private static IO<T> Sourced<T>(DefinitionSource source, Func<DefinitionSource, IO<T>> send)
        => source switch {
            DefinitionSource.Cached { CacheKey: var key, FallbackBytes: var bytes, FileName: var name } => send(new DefinitionSource.Pointer(key, name))
                | @catch(static error => error.Only(RhinoReason.Invalid), _ => send(new DefinitionSource.Inline(bytes, name))),
            DefinitionSource.Inline or DefinitionSource.Pointer => send(source),
        };

    private static IO<Option<T>> Probed<T>(ComputeProbe probe, ComputeProbe flag, IO<T> read) => probe.HasFlag(flag) ? Tolerant(read) : IO.pure(Option<T>.None);

    private static IO<Option<T>> Tolerant<T>(IO<T> read)
        => read.Map(static value => Some(value)) | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Unsupported), static _ => IO.pure(Option<T>.None));

    private static Option<string> Header(HttpResponseMessage response, string name)
        => response.Headers.NonValidated.TryGetValues(name, out HeaderStringValues values) ? Some(values.ToString()) : None;

    private static string Query(string path, Seq<(string Key, string Value)> parameters)
        => parameters.IsEmpty ? path : $"{path}?{string.Join('&', parameters.Map(static parameter => $"{Uri.EscapeDataString(parameter.Key)}={Uri.EscapeDataString(parameter.Value)}"))}";

    private static byte[] Encoded<T>(T value, JsonTypeInfo<T> shape) => JsonSerializer.SerializeToUtf8Bytes(value, shape);

    private static byte[] Gzipped(byte[] json) {
        using MemoryStream sink = new();
        using (GZipStream gzip = new(sink, CompressionMode.Compress, leaveOpen: true))
            gzip.Write(json);
        return sink.ToArray();
    }
}
