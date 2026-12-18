using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using NodaTime;
using Rasm.Telemetry;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ComputeAddress {
    private ComputeAddress(Uri endpoint) => Endpoint = endpoint;

    public Uri Endpoint { get; }

    public Option<string> ApiKey { get; init; }

    public Option<HttpClient> Client { get; init; }

    public Option<Duration> DefaultTimeout { get; init; }

    public bool CompressRequests { get; init; }

    public Option<ActivitySource> Activities { get; init; }

    public Option<ILogger> Logger { get; init; }

    public Option<Func<HttpRequestMessage, IO<Unit>>> Authenticate { get; init; }

    public static Fin<ComputeAddress> Validated(
        Uri endpoint,
        Option<string> apiKey = default,
        Option<HttpClient> client = default,
        Option<Duration> defaultTimeout = default,
        bool compressRequests = false,
        Option<ActivitySource> activities = default,
        Option<ILogger> logger = default,
        Option<Func<HttpRequestMessage, IO<Unit>>> authenticate = default)
        => (Fault.Unless(endpoint.IsAbsoluteUri && (string.Equals(endpoint.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
                || string.Equals(endpoint.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)), RhinoReason.Invalid, endpoint),
            apiKey.Traverse(static value => Fault.Unless(!string.IsNullOrWhiteSpace(value), RhinoReason.Invalid, nameof(ApiKey))).As(),
            defaultTimeout.Traverse(static span => Fault.Unless(span > Duration.Zero, RhinoReason.OutOfRange, span)).As())
            .Apply((_, _, _) => new ComputeAddress(new Uri(endpoint.AbsoluteUri.EndsWith('/') ? endpoint.AbsoluteUri : $"{endpoint.AbsoluteUri}/")) {
                ApiKey = apiKey,
                Client = client,
                DefaultTimeout = defaultTimeout,
                CompressRequests = compressRequests,
                Activities = activities,
                Logger = logger,
                Authenticate = authenticate,
            })
            .As();
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ComputeSession : IAsyncDisposable {
    private const string ApiKeyHeader = "RhinoComputeKey";
    private const string MetadataHeader = "Rhino-Compute-Metadata";
    private const string McpSessionHeader = "Mcp-Session-Id";
    private const string ServerTimingHeader = "Server-Timing";
    private const string GzipToken = "gzip";
    private const int CompressionThresholdBytes = 1024;

    private closed record Lifecycle {
        public sealed record Live(int InFlight) : Lifecycle;

        public sealed record Closing(int InFlight, TaskCompletionSource<Unit> Drained, Lazy<Task<Fin<Unit>>> Done) : Lifecycle;

        public sealed record Closed : Lifecycle;
    }

    private sealed record HttpReply(HttpStatusCode StatusCode, bool IsSuccess, byte[] Body, Option<string> McpSessionId, Option<ComputeTimings> Timings, bool CompressionAdvertised);

    private readonly ComputeAddress _address;
    private readonly TimeProvider _clock;
    private readonly HttpClient _client;
    private readonly bool _ownsClient;
    private readonly CancellationTokenSource _shutdown = new();
    private readonly Ref<Lifecycle> _lifecycle = Ref<Lifecycle>(new Lifecycle.Live(0));
    private readonly Atom<Option<ComputeCapabilities>> _capabilities = Atom<Option<ComputeCapabilities>>(None);
    private readonly Ref<HashMap<string, RemoteDocumentSession>> _documentSessions = Ref(HashMap<string, RemoteDocumentSession>());

    private ComputeSession(ComputeAddress address, TimeProvider clock, HttpClient client, bool ownsClient)
        => (_address, _clock, _client, _ownsClient) = (address, clock, client, ownsClient);

    public Uri Endpoint => _address.Endpoint;

    public bool IsClosed => _lifecycle.Value is not Lifecycle.Live;

    public Option<ComputeCapabilities> Capabilities => _capabilities.Value;

    // --- [LIFECYCLE]

    public static IO<ComputeSession> Open(ComputeAddress address, TimeProvider clock)
        => IO.lift(() => address.Client.Match(
            Some: borrowed => new ComputeSession(address, clock, borrowed, ownsClient: false),
            None: () => new ComputeSession(
                address,
                clock,
                new HttpClient(new SocketsHttpHandler {
                    AllowAutoRedirect = false,
                    AutomaticDecompression = DecompressionMethods.GZip,
                    PooledConnectionIdleTimeout = TimeSpan.FromSeconds(60),
                }, disposeHandler: true) { Timeout = Timeout.InfiniteTimeSpan },
                ownsClient: true)));

    public static IO<ComputeSession> Open(ComputeAddress address, TimeProvider clock, ComputeRequirements requirements, ComputeProbe probe = ComputeProbe.All)
        => Open(address, clock).Transferring(session => session.Negotiate(requirements, probe).Map(_ => session));

    public static IO<T> Use<T>(ComputeAddress address, TimeProvider clock, Func<ComputeSession, IO<T>> body)
        => Open(address, clock).Using(body);

    public static IO<T> Use<T>(ComputeAddress address, TimeProvider clock, ComputeRequirements requirements, Func<ComputeSession, IO<T>> body, ComputeProbe probe = ComputeProbe.All)
        => Open(address, clock, requirements, probe).Using(body);

    public IO<Unit> Close
        => IO.lift(() => atomic(() => _lifecycle.Value switch {
            Lifecycle.Live { InFlight: var count } => BeginClose(count),
            Lifecycle.Closing { Done: var done } => Some(done),
            Lifecycle.Closed => None,
        })).Bind(static closing => closing.Match(
            Some: static done => IO.liftAsync(() => done.Value).Bind(static outcome => IO.lift(outcome)),
            None: static () => unitIO)).Uninterrupted;

    public async ValueTask DisposeAsync() {
        Fin<Unit> closed = await Close.RunSafeAsync().ConfigureAwait(false);
        _ = closed.IfFail(error => _address.Logger.Iter(log => log.Failed(error, nameof(DisposeAsync))));
    }

    private Option<Lazy<Task<Fin<Unit>>>> BeginClose(int inFlight) {
        TaskCompletionSource<Unit> drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
        if (inFlight is 0)
            _ = drained.TrySetResult(unit);

        Lazy<Task<Fin<Unit>>> done = new(async () => {
            Seq<RemoteDocumentSession> openSessions = toSeq(atomic(() => {
                HashMap<string, RemoteDocumentSession> held = _documentSessions.Value;
                _ = _documentSessions.Swap(static _ => []);
                return held;
            }).Values).Strict();
            Fin<Unit> sessionsClosed = await Calls.Each(openSessions.Map(static session => session.CloseDirect())).Map(unit).RunSafeAsync(CancellationToken.None).ConfigureAwait(false);
            await _shutdown.CancelAsync().ConfigureAwait(false);
            _ = await drained.Task.ConfigureAwait(false);
            _shutdown.Dispose();
            if (_ownsClient)
                _client.Dispose();

            _ = atomic(() => _lifecycle.Swap(static _ => new Lifecycle.Closed()));
            return sessionsClosed;
        });
        _ = _lifecycle.Swap(_ => new Lifecycle.Closing(inFlight, drained, done));
        return Some(done);
    }

    // --- [NEGOTIATION]

    public IO<bool> Health(Option<RequestIdentity> identity = default)
        => Execute(HttpMethod.Get, "healthcheck", None, identity, nameof(Health), allowUnhealthyStatus: true)
            .Map(static reply => reply.IsSuccess);

    public IO<bool> ValidateKey(Option<RequestIdentity> identity = default)
        => Execute(HttpMethod.Get, "validate", None, identity, nameof(ValidateKey))
            .Map(static _ => true);

    public IO<int> ActiveChildren(Option<RequestIdentity> identity = default)
        => Execute(HttpMethod.Get, "activechildren", None, identity, nameof(ActiveChildren))
            .Bind(static reply => IO.lift(int.TryParse(Encoding.UTF8.GetString(reply.Body).Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out int count) && count >= 0
                ? Fin.Succ(count)
                : Fault.Of(RhinoReason.Unreadable, "activechildren")));

    public IO<Duration> IdleSpan(Option<RequestIdentity> identity = default)
        => Execute(HttpMethod.Get, "idlespan", None, identity, nameof(IdleSpan))
            .Bind(static reply => IO.lift(double.TryParse(Encoding.UTF8.GetString(reply.Body).Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out double seconds)
                && double.IsFinite(seconds) && seconds >= 0d
                ? Fin.Succ(Duration.FromSeconds(seconds))
                : Fault.Of(RhinoReason.Unreadable, "idlespan")));

    public IO<ComputeVersion> Version(Option<RequestIdentity> identity = default)
        => Execute(HttpMethod.Get, "version", None, identity, nameof(Version))
            .Bind(static reply => IO.lift(ParseJson(reply.Body, "version").Bind(ComputeVersion.Parse)));

    public IO<Instant> ServerTime(Option<RequestIdentity> identity = default)
        => Execute(HttpMethod.Get, "servertime", None, identity, nameof(ServerTime))
            .Bind(static reply => IO.lift(ParseJson(reply.Body, "servertime").Bind(static Fin<Instant> (node) =>
                node.ValueKind is JsonValueKind.String && node.TryGetDateTimeOffset(out DateTimeOffset timestamp)
                    ? Instant.FromDateTimeOffset(timestamp)
                    : Fault.Of(RhinoReason.Unreadable, "servertime"))));

    public IO<Map<string, string>> InstalledRhinoPlugIns(Option<RequestIdentity> identity = default)
        => Execute(HttpMethod.Get, "plugins/rhino/installed", None, identity, nameof(InstalledRhinoPlugIns))
            .Bind(static reply => IO.lift(ParseStringMap(reply.Body, "plugins/rhino/installed")));

    public IO<Map<string, string>> InstalledGrasshopperPlugIns(Option<RequestIdentity> identity = default)
        => Execute(HttpMethod.Get, "plugins/gh/installed", None, identity, nameof(InstalledGrasshopperPlugIns))
            .Bind(static reply => IO.lift(ParseStringMap(reply.Body, "plugins/gh/installed")));

    public IO<ScriptRuntimeInfo> ScriptLanguages(Option<RequestIdentity> identity = default)
        => Execute(HttpMethod.Get, "script/languages", None, identity, nameof(ScriptLanguages))
            .Bind(static reply => IO.lift(ParseJson(reply.Body, "script/languages").Bind(ScriptRuntimeInfo.Parse)));

    public IO<ComputeCapabilities> Probe(ComputeProbe probe = ComputeProbe.ProxyOnly, Option<RequestIdentity> identity = default)
        => from healthReply in Execute(HttpMethod.Get, "healthcheck", None, identity, nameof(Probe), allowUnhealthyStatus: true)
           from keyValidated in Execute(HttpMethod.Get, "validate", None, identity, nameof(ValidateKey), allowUnhealthyStatus: true)
               .Bind(static reply => reply.StatusCode switch {
                   HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => IO.fail<bool>(Fault.Of(RhinoReason.Declined, ("validate", reply.StatusCode))),
                   _ => IO.pure(reply.IsSuccess),
               })
           from active in Execute(HttpMethod.Get, "activechildren", None, identity, nameof(ActiveChildren), allowUnhealthyStatus: true)
               .Map(static reply => reply.IsSuccess && int.TryParse(Encoding.UTF8.GetString(reply.Body).Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out int count) && count >= 0
                   ? count
                   : 0)
           from idle in Execute(HttpMethod.Get, "idlespan", None, identity, nameof(IdleSpan), allowUnhealthyStatus: true)
               .Map(static reply => reply.IsSuccess
                   && double.TryParse(Encoding.UTF8.GetString(reply.Body).Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out double seconds)
                   && double.IsFinite(seconds) && seconds >= 0d
                   ? Some(Duration.FromSeconds(seconds))
                   : None)
           let proxy = new ProxyStatus(healthReply.IsSuccess, keyValidated, active, idle, healthReply.CompressionAdvertised)
           from version in probe.HasFlag(ComputeProbe.Version) ? Version(identity).Map(Some) : IO.pure(Option<ComputeVersion>.None)
           from serverTime in probe.HasFlag(ComputeProbe.Version)
               ? (ServerTime(identity).Map(Some) | @catch(static error => !error.Is(Errors.Cancelled), static _ => IO.pure(Option<Instant>.None))).As()
               : IO.pure(Option<Instant>.None)
           from rhinoPlugIns in probe.HasFlag(ComputeProbe.PlugIns) ? InstalledRhinoPlugIns(identity) : IO.pure(Map<string, string>())
           from ghPlugIns in probe.HasFlag(ComputeProbe.PlugIns) ? InstalledGrasshopperPlugIns(identity) : IO.pure(Map<string, string>())
           from scripting in probe.HasFlag(ComputeProbe.Scripting)
               ? (ScriptLanguages(identity).Map(Some) | @catch(static error => !error.Is(Errors.Cancelled) && error.Only(RhinoReason.Missing), static _ => IO.pure(Option<ScriptRuntimeInfo>.None))).As()
               : IO.pure(Option<ScriptRuntimeInfo>.None)
           from mcp in probe.HasFlag(ComputeProbe.Mcp)
               ? Execute(HttpMethod.Delete, "mcp", None, identity, nameof(Probe), allowUnhealthyStatus: true).Map(static reply => Some(reply.StatusCode is HttpStatusCode.BadRequest))
               : IO.pure(Option<bool>.None)
           let features = (proxy.Healthy ? ComputeFeatures.ProxyHealth : ComputeFeatures.None)
               | (proxy.KeyValidated ? ComputeFeatures.KeyValidated : ComputeFeatures.None)
               | (proxy.CompressionAdvertised ? ComputeFeatures.GzipCompression : ComputeFeatures.None)
               | (version.IsSome ? ComputeFeatures.VersionInfo | ComputeFeatures.Geometry | ComputeFeatures.Grasshopper | ComputeFeatures.NativeGrasshopperArchive : ComputeFeatures.None)
               | (scripting.Exists(static info => info.Enabled && info.Ready) ? ComputeFeatures.Scripting : ComputeFeatures.None)
               | (mcp.Exists(static enabled => enabled) ? ComputeFeatures.Mcp : ComputeFeatures.None)
           let capabilities = new ComputeCapabilities(proxy, version, serverTime, scripting, rhinoPlugIns, ghPlugIns, mcp, features)
           from stored in _capabilities.SwapIO(_ => Some(capabilities))
           select capabilities;

    public IO<ComputeCapabilities> Negotiate(ComputeRequirements requirements, ComputeProbe probe = ComputeProbe.All, Option<RequestIdentity> identity = default)
        => Probe(probe, identity).Bind(capabilities => IO.lift(capabilities.Supports(requirements)));

    // --- [GEOMETRY]

    public IO<string> InspectGeometryRoute(string route, Option<RequestIdentity> identity = default)
        => IO.lift(() => GeometryCall.NormalizedRoute(route))
            .Bind(normalized => Execute(HttpMethod.Get, normalized, None, identity, nameof(InspectGeometryRoute)))
            .Map(static reply => Encoding.UTF8.GetString(reply.Body));

    public IO<JsonElement> InvokeGeometry(GeometryCall call)
        => Execute(
                HttpMethod.Post,
                BuildGeometryRoute(call.Route, call.Projection, multiple: false),
                Some(WriteJson(writer => {
                    writer.WriteStartArray();
                    foreach (JsonElement argument in call.Arguments)
                        argument.WriteTo(writer);
                    writer.WriteEndArray();
                })),
                call.Identity,
                call.Route)
            .Bind(reply => IO.lift(reply.Body.Length is 0
                ? Fault.Of(RhinoReason.Unfinished, call.Route)
                : ParseJson(reply.Body, call.Route)));

    public IO<T> InvokeGeometry<T>(GeometryCall call, Func<JsonElement, Fin<T>> decode)
        => InvokeGeometry(call).Bind(element => IO.lift(decode(element)));

    public IO<Seq<JsonElement>> InvokeGeometryBatch(GeometryBatch batch)
        => batch.Calls switch {
            [] => IO.pure(Seq<JsonElement>()),
            [var single] => IO.lift(() => GeometryCall.From(batch.Route, single, batch.Projection, batch.Identity))
                .Bind(InvokeGeometry)
                .Map(static result => Seq(result)),
            var many => Execute(
                    HttpMethod.Post,
                    BuildGeometryRoute(batch.Route, batch.Projection, multiple: true),
                    Some(WriteJson(writer => {
                        writer.WriteStartArray();
                        foreach (Seq<JsonElement> row in many) {
                            writer.WriteStartArray();
                            foreach (JsonElement argument in row)
                                argument.WriteTo(writer);
                            writer.WriteEndArray();
                        }
                        writer.WriteEndArray();
                    })),
                    batch.Identity,
                    batch.Route)
                .Bind(reply => IO.lift(reply.Body.Length is 0
                    ? Fault.Of(RhinoReason.Unfinished, batch.Route)
                    : ParseJson(reply.Body, batch.Route).Bind(Fin<Seq<JsonElement>> (root) => root.ValueKind is JsonValueKind.Array
                        ? toSeq(root.EnumerateArray().Select(static item => item.Clone())).Strict()
                        : Fault.Of(RhinoReason.Unreadable, (batch.Route, root.ValueKind))))),
        };

    // --- [GRASSHOPPER]

    public IO<DefinitionContract> InspectDefinition(DefinitionSource source, Option<RequestIdentity> identity = default)
        => IO.lift(source.Validated).Bind(valid => valid switch {
            DefinitionSource.Pointer { Target: var target, FileName.IsNone: true } when _address.ApiKey.IsNone
                => Execute(HttpMethod.Get, $"io?Pointer={Uri.EscapeDataString(target)}", None, identity, nameof(InspectDefinition))
                    .Bind(static reply => IO.lift(ParseJson(reply.Body, "io").Bind(DefinitionContract.Parse))),
            _ => Execute(HttpMethod.Post, "io", Some(WriteJson(writer => {
                    writer.WriteStartObject();
                    WriteDefinitionSource(writer, valid);
                    writer.WriteEndObject();
                })), identity, nameof(InspectDefinition))
                .Bind(static reply => IO.lift(ParseJson(reply.Body, "io").Bind(DefinitionContract.Parse))),
        });

    public IO<DefinitionSolveResult> SolveDefinition(DefinitionSolveRequest request)
        => from validSource in IO.lift(request.Source.Validated())
           from validatedInputs in IO.lift(request.Contract.Traverse(contract => contract.ValidateInputs(request.Inputs)).As())
           from solved in validSource switch {
               DefinitionSource.Cached cached => SolveWithSource(request, new DefinitionSource.Pointer(cached.CacheKey, cached.FileName))
                   | @catch(static error => !error.Is(Errors.Cancelled) && error.Only(RhinoReason.Invalid, RhinoReason.Missing),
                       _ => SolveWithSource(request, new DefinitionSource.Inline(cached.FallbackBytes, cached.FileName))),
               _ => SolveWithSource(request, validSource),
           }
           select solved;

    private IO<DefinitionSolveResult> SolveWithSource(DefinitionSolveRequest request, DefinitionSource source)
        => Execute(
                HttpMethod.Post,
                "grasshopper",
                Some(WriteJson(writer => {
                    writer.WriteStartObject();
                    WriteDefinitionSource(writer, source);
                    writer.WriteNumber("absolutetolerance", request.Context.Tolerances.Absolute);
                    writer.WriteNumber("angletolerance", request.Context.AngleToleranceDegrees);
                    writer.WriteString("modelunits", request.Context.Units.ToString());
                    writer.WriteNumber("dataversion", request.Context.DataVersion);
                    writer.WriteNumber("dataformat", (int)request.Context.DataFormat);
                    writer.WriteBoolean("cachesolve", request.Context.CacheSolve);
                    if (request.Context.RecursionLevel > 0)
                        writer.WriteNumber("recursionlevel", request.Context.RecursionLevel);

                    writer.WritePropertyName("values");
                    writer.WriteStartArray();
                    foreach ((string paramName, GrasshopperTree<GrasshopperItem> tree) in request.Inputs) {
                        writer.WriteStartObject();
                        writer.WriteString("ParamName", paramName);
                        writer.WritePropertyName("InnerTree");
                        writer.WriteStartObject();
                        foreach ((GrasshopperPath path, Seq<Option<GrasshopperItem>> items) in tree.Branches) {
                            writer.WritePropertyName(path.ToString());
                            writer.WriteStartArray();
                            foreach (Option<GrasshopperItem> slot in items) {
                                if (slot.ValueUnsafe() is not { } item) {
                                    writer.WriteNullValue();
                                    continue;
                                }

                                writer.WriteStartObject();
                                writer.WriteString("type", item.Type);
                                writer.WriteString("data", item.Data);
                                writer.WriteEndObject();
                            }
                            writer.WriteEndArray();
                        }
                        writer.WriteEndObject();
                        writer.WriteEndObject();
                    }
                    writer.WriteEndArray();

                    _ = request.NativeInputs.Iter(archive => {
                        writer.WritePropertyName("values-grasshopper");
                        writer.WriteStartObject();
                        writer.WriteString("Data", archive.ToBase64());
                        writer.WriteEndObject();
                    });
                    writer.WriteEndObject();
                })),
                request.Identity,
                nameof(SolveDefinition),
                allowUnhealthyStatus: true)
            .Bind(reply => IO.lift<DefinitionSolveResult>(reply.StatusCode switch {
                HttpStatusCode.OK => ParseJson(reply.Body, "grasshopper").Bind(node => DefinitionSolveResult.Parse(node, request.Context, reply.Timings)),
                HttpStatusCode.InternalServerError => ParseJson(reply.Body, "grasshopper")
                    .Bind(node => DefinitionSolveResult.Parse(node, request.Context, reply.Timings))
                    .Bind(Fin<DefinitionSolveResult> (parsed) => parsed.Errors.IsEmpty ? ClassifyHttpError(reply, "grasshopper") : Fault.Of(RhinoReason.Raised, parsed.Errors))
                    .BindFail(_ => ClassifyHttpError(reply, "grasshopper")),
                _ => ClassifyHttpError(reply, "grasshopper"),
            }));

    // --- [SCRIPTING]

    public IO<ScriptEvaluationResult> EvaluateScript(ScriptEvaluationRequest request)
        => Execute(
                HttpMethod.Post,
                request.Language.Route,
                Some(WriteJson(writer => {
                    writer.WriteStartObject();
                    writer.WriteString("language", request.Language.Key);
                    writer.WriteString("script", request.Script);
                    if (!request.Inputs.IsEmpty) {
                        writer.WritePropertyName("inputs");
                        writer.WriteStartObject();
                        foreach ((string key, JsonElement value) in request.Inputs) {
                            writer.WritePropertyName(key);
                            value.WriteTo(writer);
                        }
                        writer.WriteEndObject();
                    }

                    if (!request.Outputs.IsEmpty) {
                        writer.WritePropertyName("outputs");
                        writer.WriteStartArray();
                        foreach (string name in request.Outputs)
                            writer.WriteStringValue(name);
                        writer.WriteEndArray();
                    }

                    _ = request.DataVersion.Iter(version => writer.WriteNumber("dataVersion", version));
                    writer.WriteEndObject();
                })),
                request.Identity,
                request.Language.Route,
                allowUnhealthyStatus: true)
            .Bind(reply => IO.lift<ScriptEvaluationResult>(reply.StatusCode switch {
                HttpStatusCode.OK => ParseJson(reply.Body, request.Language.Route).Bind(node => ScriptEvaluationResult.Parse(node, request.Language)),
                HttpStatusCode.Forbidden => ParseJson(reply.Body, request.Language.Route).Match<Fin<ScriptEvaluationResult>>(
                    Succ: node => Fault.Of(RhinoReason.Unsupported, (request.Language, JsonFields.String(node, "message").IfNone("Scripting disabled"))),
                    Fail: _ => Fault.Of(RhinoReason.Unsupported, request.Language)),
                HttpStatusCode.BadRequest => ParseJson(reply.Body, request.Language.Route).Match<Fin<ScriptEvaluationResult>>(
                    Succ: node => string.Equals(JsonFields.String(node, "error").IfNone(""), "ScriptError", StringComparison.Ordinal)
                        ? Fault.Of(RhinoReason.Raised, new ScriptFailure(
                            JsonFields.String(node, "type").IfNone("Exception"),
                            JsonFields.String(node, "message").IfNone(""),
                            JsonFields.String(node, "traceback"),
                            JsonFields.String(node, "stdout").IfNone(""),
                            JsonFields.String(node, "stderr").IfNone("")))
                        : Fault.Of(RhinoReason.Invalid, (request.Language, JsonFields.String(node, "message").IfNone(""))),
                    Fail: error => Fault.Of(RhinoReason.Invalid, request.Language, inner: error)),
                _ => ClassifyHttpError(reply, request.Language.Route),
            }));

    // --- [POOL]

    public IO<ChildPoolResult> LaunchChildren(Option<RequestIdentity> identity = default)
        => Execute(HttpMethod.Post, "launch-children", None, identity, nameof(LaunchChildren))
            .Bind(static reply => IO.lift(ParseJson(reply.Body, "launch-children").Bind(static node => ChildPoolResult.Parse(node, "launch-children"))));

    public IO<int> LaunchChild(Option<int> port = default, Option<RequestIdentity> identity = default)
        => IO.lift(() => port.Traverse(HeadlessHost.ValidChildPort).As())
            .Bind(validPort => Execute(HttpMethod.Post, HeadlessHost.PortQuery("launch-child", validPort), None, identity, nameof(LaunchChild)))
            .Bind(static reply => IO.lift(ParseJson(reply.Body, "launch-child").Bind(static Fin<int> (node) =>
                JsonFields.Ints(node, "spawned") is [var spawned] ? spawned : Fault.Of(RhinoReason.Unreadable, "launch-child"))));

    public IO<ChildPoolResult> ShutdownChildren(Option<int> port = default, Option<RequestIdentity> identity = default)
        => IO.lift(() => port.Traverse(HeadlessHost.ValidChildPort).As())
            .Bind(validPort => Execute(HttpMethod.Post, HeadlessHost.PortQuery("shutdown-children", validPort), None, identity, nameof(ShutdownChildren)))
            .Bind(static reply => IO.lift(ParseJson(reply.Body, "shutdown-children").Bind(static node => ChildPoolResult.Parse(node, "shutdown-children"))));

    public IO<ChildPoolResult> RecycleChildren(Option<int> port = default, Option<RequestIdentity> identity = default)
        => IO.lift(() => port.Traverse(HeadlessHost.ValidChildPort).As())
            .Bind(validPort => Execute(HttpMethod.Post, HeadlessHost.PortQuery("recycle-children", validPort), None, identity, nameof(RecycleChildren)))
            .Bind(static reply => IO.lift(ParseJson(reply.Body, "recycle-children").Bind(static node => ChildPoolResult.Parse(node, "recycle-children"))));

    public IO<long> PurgeCache(Option<RequestIdentity> identity = default)
        => Execute(HttpMethod.Post, "cache/purge", None, identity, nameof(PurgeCache))
            .Bind(static reply => IO.lift(ParseJson(reply.Body, "cache/purge").Bind(static Fin<long> (node) =>
                node.TryGetProperty("purged", out JsonElement field) && field.ValueKind is JsonValueKind.Number && field.TryGetInt64(out long purged)
                    ? purged
                    : Fault.Of(RhinoReason.Unreadable, "cache/purge"))));

    // --- [MCP_SESSIONS]

    public IO<RemoteDocumentSession> OpenDocumentSession(JsonElement initializeParameters, Option<RequestIdentity> identity = default)
        => from reply in Execute(
               HttpMethod.Post,
               "mcp",
               Some(WriteRpc(Some(Guid.CreateVersion7(_clock.GetUtcNow()).ToString("N")), "initialize", Some(initializeParameters))),
               identity,
               nameof(OpenDocumentSession),
               allowUnhealthyStatus: true)
           from opened in IO.lift<RemoteDocumentSession>(reply.StatusCode switch {
               HttpStatusCode.NotFound => Fault.Of(RhinoReason.Unsupported, "mcp"),
               _ when !reply.IsSuccess => ClassifyHttpError(reply, "mcp"),
               _ => (reply.McpSessionId.ToFin(Fault.Of(RhinoReason.Missing, McpSessionHeader)), ParseRpcResult(reply.Body, "initialize"))
                   .Apply((sessionId, result) => new RemoteDocumentSession(this, sessionId, result))
                   .As(),
           })
           from tracked in _documentSessions.Exchange(held => held.AddOrUpdate(opened.SessionId, opened))
           select opened;

    public IO<T> UseDocumentSession<T>(JsonElement initializeParameters, Func<RemoteDocumentSession, IO<T>> body, Option<RequestIdentity> identity = default)
        => OpenDocumentSession(initializeParameters, identity).Using(body);

    internal IO<JsonElement> SendMcpRequest(
        RemoteDocumentSession session, string method, Option<JsonElement> parameters, Option<RequestIdentity> identity, bool notification)
        => Execute(
                HttpMethod.Post,
                "mcp",
                Some(WriteRpc(notification ? None : Some(Guid.CreateVersion7(_clock.GetUtcNow()).ToString("N")), method, parameters)),
                identity,
                $"mcp/{method}",
                allowUnhealthyStatus: true,
                mcpSessionId: Some(session.SessionId))
            .Bind(reply => IO.lift<JsonElement>(reply.StatusCode switch {
                HttpStatusCode.NotFound => session.MarkExpired().Return<Fin<JsonElement>>(Fault.Of(RhinoReason.Unavailable, (session.SessionId, method))),
                HttpStatusCode.NoContent or HttpStatusCode.Accepted when notification => JsonElement.Parse("null"),
                _ when !reply.IsSuccess => ClassifyHttpError(reply, $"mcp/{method}"),
                _ when notification => JsonElement.Parse("null"),
                _ => ParseRpcResult(reply.Body, method),
            }));

    internal IO<Unit> CloseMcpSession(string sessionId, bool bypassLifecycle)
        => (bypassLifecycle
                ? IO.liftVAsync(env => SendCoreAsync(HttpMethod.Delete, "mcp", None, None, None, allowUnhealthyStatus: true, Some(sessionId), env.Token))
                : Execute(HttpMethod.Delete, "mcp", None, None, nameof(CloseMcpSession), allowUnhealthyStatus: true, mcpSessionId: Some(sessionId)))
            .Bind(reply => IO.lift<Unit>(reply.StatusCode switch {
                HttpStatusCode.OK or HttpStatusCode.NoContent or HttpStatusCode.NotFound => unit,
                _ => ClassifyHttpError(reply, "mcp"),
            }))
            .Ensuring(_documentSessions.Exchange(held => held.Remove(sessionId)))
            .Uninterrupted;

    // --- [TRANSPORT]

    private IO<HttpReply> Execute(
        HttpMethod method,
        string relativeRoute,
        Option<byte[]> jsonBody,
        Option<RequestIdentity> identity,
        string operation,
        bool allowUnhealthyStatus = false,
        Option<string> mcpSessionId = default) {
        IO<HttpReply> run = IO.lift(() => identity.Traverse(static id => id.HeaderMetadata()).As())
            .Bind(metadata => IO.liftVAsync(async env => {
                bool entered = atomic(() => _lifecycle.Value switch {
                    Lifecycle.Live { InFlight: var count } => _lifecycle.Swap(_ => new Lifecycle.Live(count + 1)) is Lifecycle.Live,
                    Lifecycle.Closing or Lifecycle.Closed => false,
                });
                if (!entered)
                    throw Fault.Of(RhinoReason.Unavailable, (_address.Endpoint, operation)).ToErrorException();

                try {
                    return await SendCoreAsync(
                        method,
                        relativeRoute,
                        jsonBody,
                        metadata.Map(static held => held.HeaderValue),
                        identity.Bind(static id => id.Timeout),
                        allowUnhealthyStatus,
                        mcpSessionId,
                        env.Token).ConfigureAwait(false);
                } finally {
                    _ = atomic(() => _lifecycle.Value switch {
                        Lifecycle.Live { InFlight: var count } => ignore(_lifecycle.Swap(_ => new Lifecycle.Live(count - 1))),
                        Lifecycle.Closing { InFlight: var count, Drained: var drained, Done: var done } => count - 1 is var remaining
                            ? ignore(_lifecycle.Swap(_ => new Lifecycle.Closing(remaining, drained, done))).Return(remaining is 0 ? ignore(drained.TrySetResult(unit)) : unit)
                            : unit,
                        Lifecycle.Closed => unit,
                    });
                }
            }));

        return _address.Activities.Match(
            Some: source => identity.Bind(static id => id.Trace).Match(
                Some: link => source.Span(operation, run, link.Kind, link.Parent),
                None: () => source.Span(operation, run, ActivityKind.Client)),
            None: () => run);
    }

    private async ValueTask<HttpReply> SendCoreAsync(
        HttpMethod method,
        string relativeRoute,
        Option<byte[]> jsonBody,
        Option<string> metadataHeader,
        Option<Duration> requestTimeout,
        bool allowUnhealthyStatus,
        Option<string> mcpSessionId,
        CancellationToken callerToken) {
        Uri target = new(_address.Endpoint, relativeRoute);
        Option<Duration> deadline = requestTimeout || _address.DefaultTimeout;

        using CancellationTokenSource? deadlineSource = deadline.Match<CancellationTokenSource?>(
            Some: span => new CancellationTokenSource(span.ToTimeSpan(), _clock),
            None: static () => null);
        using CancellationTokenSource linked = deadlineSource is not null
            ? CancellationTokenSource.CreateLinkedTokenSource(callerToken, _shutdown.Token, deadlineSource.Token)
            : CancellationTokenSource.CreateLinkedTokenSource(callerToken, _shutdown.Token);

        using HttpRequestMessage request = new(method, target);
        request.Headers.AcceptEncoding.Add(new StringWithQualityHeaderValue(GzipToken));
        _ = _address.ApiKey.Iter(key => request.Headers.TryAddWithoutValidation(ApiKeyHeader, key));
        _ = metadataHeader.Iter(value => request.Headers.TryAddWithoutValidation(MetadataHeader, value));
        _ = mcpSessionId.Iter(sessionId => request.Headers.TryAddWithoutValidation(McpSessionHeader, sessionId));
        if (jsonBody.ValueUnsafe() is { } payload) {
            bool compress = _address.CompressRequests && payload.Length >= CompressionThresholdBytes;
            byte[] wireBytes = payload;
            if (compress) {
                using MemoryStream compressed = new();
                using (GZipStream gzip = new(compressed, CompressionLevel.Optimal, leaveOpen: true))
                    gzip.Write(payload, 0, payload.Length);
                wireBytes = compressed.ToArray();
            }

            ByteArrayContent content = new(wireBytes);
            content.Headers.ContentType = new MediaTypeHeaderValue("application/json", Encoding.UTF8.WebName);
            if (compress)
                content.Headers.ContentEncoding.Add(GzipToken);

            request.Content = content;
        }

        if (_address.Authenticate.ValueUnsafe() is { } authenticate)
            _ = await authenticate(request).RunAsync(linked.Token).ConfigureAwait(false);

        using HttpResponseMessage response = await SendHttpAsync(request, relativeRoute, callerToken, deadlineSource, linked.Token).ConfigureAwait(false);
        byte[] rawBytes;
        try {
            rawBytes = await response.Content.ReadAsByteArrayAsync(linked.Token).ConfigureAwait(false);
        } catch (OperationCanceledException) when (callerToken.IsCancellationRequested) {
            throw;
        } catch (OperationCanceledException) when (deadlineSource is { IsCancellationRequested: true }) {
            throw Errors.TimedOut.ToErrorException();
        } catch (OperationCanceledException) when (_shutdown.IsCancellationRequested) {
            throw Fault.Of(RhinoReason.Unavailable, (_address.Endpoint, relativeRoute)).ToErrorException();
        } catch (HttpRequestException ex) {
            throw Fault.Of(RhinoReason.Unavailable, (_address.Endpoint, relativeRoute), inner: Error.New(ex)).ToErrorException();
        }

        byte[] decodedBytes = rawBytes;
        if (response.Content.Headers.ContentEncoding.Any(static encoding => string.Equals(encoding, GzipToken, StringComparison.OrdinalIgnoreCase))) {
            using MemoryStream input = new(rawBytes, writable: false);
            using GZipStream gzip = new(input, CompressionMode.Decompress);
            using MemoryStream output = new();
            gzip.CopyTo(output);
            decodedBytes = output.ToArray();
        }

        Option<string> returnedMcp = response.Headers.TryGetValues(McpSessionHeader, out IEnumerable<string>? mcpValues)
            ? Conversions.Present(mcpValues.FirstOrDefault()?.Trim())
            : None;
        Option<ComputeTimings> timings = response.Headers.TryGetValues(ServerTimingHeader, out IEnumerable<string>? timingValues)
            ? ComputeTimings.Parse(string.Join(", ", timingValues))
            : None;
        bool compressionAdvertised = response.Headers.TryGetValues("Accept-Encoding", out IEnumerable<string>? encodings)
            && encodings.Any(static value => value.Contains(GzipToken, StringComparison.OrdinalIgnoreCase));

        HttpReply reply = new(response.StatusCode, response.IsSuccessStatusCode, decodedBytes, returnedMcp, timings, compressionAdvertised);
        return allowUnhealthyStatus || reply.IsSuccess ? reply : throw ClassifyHttpError(reply, relativeRoute).ToErrorException();
    }

    private async Task<HttpResponseMessage> SendHttpAsync(
        HttpRequestMessage request, string relativeRoute, CancellationToken callerToken, CancellationTokenSource? deadlineSource, CancellationToken linkedToken) {
        try {
            return await _client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, linkedToken).ConfigureAwait(false);
        } catch (OperationCanceledException) when (callerToken.IsCancellationRequested) {
            throw;
        } catch (OperationCanceledException) when (deadlineSource is { IsCancellationRequested: true }) {
            throw Errors.TimedOut.ToErrorException();
        } catch (OperationCanceledException) when (_shutdown.IsCancellationRequested) {
            throw Fault.Of(RhinoReason.Unavailable, (_address.Endpoint, relativeRoute)).ToErrorException();
        } catch (HttpRequestException ex) {
            throw Fault.Of(RhinoReason.Unavailable, (_address.Endpoint, relativeRoute), inner: Error.New(ex)).ToErrorException();
        }
    }

    private static Fault<RhinoReason> ClassifyHttpError(HttpReply reply, string route) {
        Option<Error> bodyDetail = Conversions.Present(Encoding.UTF8.GetString(reply.Body).Trim()).Map(Error.New);
        RhinoReason reason = reply.StatusCode switch {
            HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => RhinoReason.Declined,
            HttpStatusCode.NotFound => RhinoReason.Missing,
            HttpStatusCode.MethodNotAllowed => RhinoReason.Unsupported,
            HttpStatusCode.Conflict => RhinoReason.Taken,
            HttpStatusCode.BadRequest => RhinoReason.Invalid,
            HttpStatusCode.BadGateway or HttpStatusCode.ServiceUnavailable or HttpStatusCode.GatewayTimeout or HttpStatusCode.RequestTimeout => RhinoReason.Unavailable,
            _ => RhinoReason.Failed,
        };
        return Fault.Of(reason, (route, reply.StatusCode), inner: bodyDetail);
    }

    // --- [CODECS]

    private static string BuildGeometryRoute(string route, Option<ReturnProjection> projection, bool multiple) {
        Seq<string> query = [];
        if (multiple)
            query = query.Add("multiple=true");
        _ = projection.Iter(held => query = query.Add($"{Uri.EscapeDataString(held.QueryKey)}={Uri.EscapeDataString(held.QueryValue)}"));
        return query.IsEmpty ? route : $"{route}?{string.Join('&', query)}";
    }

    private static byte[] WriteJson(Action<Utf8JsonWriter> write) {
        using MemoryStream buffer = new();
        using (Utf8JsonWriter writer = new(buffer))
            write(writer);

        return buffer.ToArray();
    }

    private static byte[] WriteRpc(Option<string> id, string method, Option<JsonElement> parameters)
        => WriteJson(writer => {
            writer.WriteStartObject();
            writer.WriteString("jsonrpc", "2.0");
            _ = id.Iter(value => writer.WriteString("id", value));
            writer.WriteString("method", method);
            _ = parameters.Iter(value => {
                writer.WritePropertyName("params");
                value.WriteTo(writer);
            });
            writer.WriteEndObject();
        });

    private static void WriteDefinitionSource(Utf8JsonWriter writer, DefinitionSource source) {
        switch (source) {
            case DefinitionSource.Inline inline:
                writer.WriteString("algo", Convert.ToBase64String(inline.Bytes.Span));
                writer.WriteNull("pointer");
                break;
            case DefinitionSource.Pointer pointer:
                writer.WriteString("pointer", pointer.Target);
                break;
            case DefinitionSource.Cached cached:
                writer.WriteString("pointer", cached.CacheKey);
                break;
        }

        _ = source.DeclaredFileName.Iter(name => writer.WriteString("filename", name));
    }

    private static Fin<JsonElement> ParseJson(byte[] body, string subject)
        => Try.lift(() => JsonElement.Parse(body)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, subject, inner: error));

    private static Fin<Map<string, string>> ParseStringMap(byte[] body, string subject)
        => ParseJson(body, subject).Bind(Fin<Map<string, string>> (node) => node.ValueKind is JsonValueKind.Object
            ? toMap(node.EnumerateObject().Select(static property => (property.Name, property.Value.ValueKind is JsonValueKind.String ? property.Value.GetString() ?? "" : property.Value.GetRawText())))
            : Fault.Of(RhinoReason.Unreadable, subject));

    private static Fin<JsonElement> ParseRpcResult(byte[] body, string method)
        => ParseJson(body, $"mcp/{method}").Bind(node =>
            JsonFields.Property(node, "error").Match<Fin<JsonElement>>(
                Some: error => Fault.Of(RhinoReason.Raised, (method, JsonFields.Int(error, "code"), JsonFields.String(error, "message"))),
                None: () => JsonFields.Property(node, "result").ToFin(Fault.Of(RhinoReason.Unreadable, method))));
}

public sealed class RemoteDocumentSession : IAsyncDisposable {
    private readonly ComputeSession _compute;
    private readonly Ref<bool> _closed = Ref(false);

    internal RemoteDocumentSession(ComputeSession compute, string sessionId, JsonElement initializeResult)
        => (_compute, SessionId, InitializeResult) = (compute, sessionId, initializeResult);

    public string SessionId { get; }

    public JsonElement InitializeResult { get; }

    public bool IsClosed => _closed.Value;

    public IO<JsonElement> Send(string method, Option<JsonElement> parameters = default, Option<RequestIdentity> identity = default)
        => IO.lift(() => Fault.Unless(!_closed.Value, RhinoReason.Unavailable, SessionId))
            .Bind(_ => _compute.SendMcpRequest(this, method, parameters, identity, notification: false));

    public IO<Unit> Notify(string method, Option<JsonElement> parameters = default, Option<RequestIdentity> identity = default)
        => IO.lift(() => Fault.Unless(!_closed.Value, RhinoReason.Unavailable, SessionId))
            .Bind(_ => _compute.SendMcpRequest(this, method, parameters, identity, notification: true).Map(unit));

    public IO<JsonElement> ListTools(Option<RequestIdentity> identity = default) => Send("tools/list", None, identity);

    public IO<JsonElement> CallTool(string name, Option<JsonElement> arguments = default, Option<RequestIdentity> identity = default) {
        using MemoryStream buffer = new();
        using (Utf8JsonWriter writer = new(buffer)) {
            writer.WriteStartObject();
            writer.WriteString("name", name);
            _ = arguments.Iter(held => {
                writer.WritePropertyName("arguments");
                held.WriteTo(writer);
            });
            writer.WriteEndObject();
        }

        return Send("tools/call", Some(JsonElement.Parse(buffer.GetBuffer().AsSpan(0, checked((int)buffer.Length)))), identity);
    }

    public IO<Unit> Close => CloseInternal(bypassLifecycle: false);

    internal IO<Unit> CloseDirect() => CloseInternal(bypassLifecycle: true);

    internal Unit MarkExpired() => ignore(atomic(() => _closed.Swap(static _ => true)));

    public async ValueTask DisposeAsync() => _ = await Close.RunSafeAsync().ConfigureAwait(false);

    private IO<Unit> CloseInternal(bool bypassLifecycle)
        => _closed.Exchange(static _ => true)
            .Bind(wasClosed => unless(wasClosed, _compute.CloseMcpSession(SessionId, bypassLifecycle)).As())
            .Uninterrupted;
}
