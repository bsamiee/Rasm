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

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ComputeAddress {
    public Uri Endpoint { get; }

    public Option<string> ApiKey { get; private init; }

    public Option<NodaTime.Duration> Timeout { get; private init; }

    public Option<int> CompressAbove { get; private init; }

    public Option<HttpClient> Client { get; init; }

    public Option<ActivitySource> Activities { get; init; }

    public Option<ILoggerFactory> Logging { get; init; }

    private ComputeAddress(Uri endpoint) => Endpoint = endpoint;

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

[SmartEnum<string>]
public sealed partial class ChildPoolAction {
    public static readonly ChildPoolAction Fill = new("launch-children");
    public static readonly ChildPoolAction Launch = new("launch-child");
    public static readonly ChildPoolAction Shutdown = new("shutdown-children");
    public static readonly ChildPoolAction Recycle = new("recycle-children");
}

public sealed record ChildPoolResult(Seq<int> Shutdown, Seq<int> Spawned, Option<int> Active);

public sealed class ComputeSession : IAsyncDisposable {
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

    private const string ApiKeyHeader = "RhinoComputeKey";
    private const string MetadataHeader = "Rhino-Compute-Metadata";
    private const string ServerTimingHeader = "Server-Timing";
    private const string AcceptEncodingHeader = "Accept-Encoding";
    private const string Gzip = "gzip";

    private readonly ComputeAddress _address;
    private readonly HttpClient _client;
    private readonly CancellationTokenSource _shutdown = new();
    private readonly Atom<Option<ComputeCapabilities>> _capabilities = Atom(Option<ComputeCapabilities>.None);
    private readonly Atom<HashMap<GrasshopperDefinition, DefinitionContract>> _contracts = Atom(HashMap<GrasshopperDefinition, DefinitionContract>());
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

    // --- [OPENING]

    public static IO<ComputeSession> Open(ComputeAddress address, TimeProvider clock, Option<ComputeRequirements> requirements = default)
        => IO.lift(() => new ComputeSession(address, clock))
            .Transferring(session => requirements.Match(Some: wanted => session.Negotiate(wanted).Map(_ => session), None: () => IO.pure(session)));

    public static IO<T> Use<T>(ComputeAddress address, TimeProvider clock, Func<ComputeSession, IO<T>> body, Option<ComputeRequirements> requirements = default)
        => Open(address, clock, requirements).Using(body);

    // --- [NEGOTIATION]

    public IO<bool> Health(Option<RequestOptions> options = default) => Send(HttpMethod.Get, "healthcheck", None, options).Map(static reply => reply.Succeeded);

    public IO<bool> KeyAccepted(Option<RequestOptions> options = default)
        => Send(HttpMethod.Get, "validate", None, options).Bind(static reply => IO.lift(reply.Status switch {
            HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => false,
            _ => reply.Expected.Map(static _ => true),
        }));

    public IO<int> ActiveChildren(Option<RequestOptions> options = default)
        => Send(HttpMethod.Get, "activechildren", None, options).Bind(static reply => IO.lift(reply.Parsed<int>()));

    public IO<NodaTime.Duration> IdleSpan(Option<RequestOptions> options = default)
        => Send(HttpMethod.Get, "idlespan", None, options).Bind(static reply => IO.lift(reply.Parsed<double>()
            .Bind(static seconds => Fault.Unless(double.IsFinite(seconds) && seconds >= 0d, RhinoReason.Unreadable, seconds).Map(_ => NodaTime.Duration.FromSeconds(seconds)))));

    public IO<ComputeVersion> Version(Option<RequestOptions> options = default)
        => Get("version", ComputeWire.Default.VersionWire, options).Map(static wire => wire.Decoded);

    public IO<Instant> ServerTime(Option<RequestOptions> options = default)
        => Get("servertime", ComputeWire.Default.DateTimeOffset, options).Map(static time => Instant.FromDateTimeOffset(time));

    public IO<Map<string, string>> RhinoPlugIns(Option<RequestOptions> options = default)
        => Get("plugins/rhino/installed", ComputeWire.Default.DictionaryStringString, options).Map(static installed => toMap(installed.Select(static plugIn => (plugIn.Key, plugIn.Value))));

    public IO<Map<string, string>> GrasshopperPlugIns(Option<RequestOptions> options = default)
        => Get("plugins/gh/installed", ComputeWire.Default.DictionaryStringString, options).Map(static installed => toMap(installed.Select(static plugIn => (plugIn.Key, plugIn.Value))));

    public IO<ScriptRuntime> Scripting(Option<RequestOptions> options = default)
        => Get("script/languages", ComputeWire.Default.LanguagesWire, options).Map(static wire => wire.Decoded);

    public IO<ComputeCapabilities> Probe(ComputeProbe probe = ComputeProbe.All, Option<RequestOptions> options = default)
        => from healthy in Health(options)
           from accepted in KeyAccepted(options)
           from active in Tolerant(ActiveChildren(options))
           from idle in Tolerant(IdleSpan(options))
           from version in Probed(probe, ComputeProbe.Version, Version(options))
           from time in Probed(probe, ComputeProbe.Version, ServerTime(options))
           from rhino in Probed(probe, ComputeProbe.PlugIns, RhinoPlugIns(options))
           from grasshopper in Probed(probe, ComputeProbe.PlugIns, GrasshopperPlugIns(options))
           from scripting in Probed(probe, ComputeProbe.Scripting, Scripting(options))
           let capabilities = new ComputeCapabilities(healthy, accepted, _gzip.Value) {
               ActiveChildren = active,
               IdleSpan = idle,
               Version = version,
               ServerTime = time,
               Scripting = scripting,
               RhinoPlugIns = rhino,
               GrasshopperPlugIns = grasshopper,
           }
           from stored in _capabilities.SwapIO(_ => Some(capabilities))
           select capabilities;

    public IO<ComputeCapabilities> Negotiate(ComputeRequirements requirements, Option<RequestOptions> options = default)
        => Probe(requirements.Probe, options).Bind(capabilities => IO.lift(capabilities.Meets(requirements)));

    // --- [EVALUATION]

    public IO<JsonElement> Describe(string route, Option<RequestOptions> options = default)
        => IO.lift(GeometryCall.Routed(route)).Bind(routed => Get(routed, ComputeWire.Default.JsonElement, options));

    public IO<T> Invoke<T>(GeometryCall call, Option<RequestOptions> options = default) where T : notnull
        => Invoke<T>([call], options: options).Bind(answers => IO.lift(answers.Head.ToFin(Fault.Of(RhinoReason.Unfinished, call.Route))));

    public IO<Seq<T>> Invoke<T>(
        Seq<GeometryCall> calls, Option<int> callsPerRequest = default, Func<Seq<(int Index, T Value)>, IO<Unit>>? finished = null, Option<RequestOptions> options = default) where T : notnull
        => from valid in IO.lift(Fault.Unless(callsPerRequest.ForAll(static size => size > 0), RhinoReason.OutOfRange, callsPerRequest))
           from encoded in IO.lift(() => Calls.Each(calls, static (call, index) => call.Encoded(index)))
           from answers in toSeq(encoded.GroupBy(static call => (call.Route, call.Projection)).SelectMany(alike => alike.Chunk(callsPerRequest.IfNone(calls.Count))))
               .MapM(batch => Answered<T>(toSeq(batch), options).Bind(answered => Optional(finished).Traverse(deliver => deliver(answered)).As().Map(_ => answered)))
           select toSeq(answers.Flatten().OrderBy(static answer => answer.Index)).Map(static answer => answer.Value).Strict();

    public IO<DefinitionContract> Inspect(GrasshopperDefinition definition, Option<RequestOptions> options = default)
        => from contract in Sourced(definition, source => Send(HttpMethod.Post, "io", Some(JsonSerializer.SerializeToUtf8Bytes(source, ComputeWire.Default.SolveWire)), options)
               .Bind(static reply => IO.lift(reply.Read(ComputeWire.Default.IoWire).Map(static wire => wire.Decoded))))
           from kept in _contracts.SwapIO(held => held.AddOrUpdate(definition, contract))
           select contract;

    public IO<DefinitionResult> Solve(GrasshopperDefinition definition, SolveContext context, DefinitionInputs inputs = default, Option<RequestOptions> options = default)
        => from valid in IO.lift(context.Validated)
           from known in _contracts.ValueIO.Map(held => held.Find(definition))
           from contract in known.Match(Some: static held => IO.pure(held), None: () => Inspect(definition, options))
           from solved in Sourced(definition, source => IO.lift(() => source.Solving(context, contract, inputs))
               .Bind(solving => Send(HttpMethod.Post, "grasshopper", Some(JsonSerializer.SerializeToUtf8Bytes(solving, ComputeWire.Default.SolveWire)), options))
               .Bind(static reply => IO.lift(reply.Status switch {
                   HttpStatusCode.OK => reply.Decoded(ComputeWire.Default.SolveWire).Bind(wire => wire.Decoded(reply.Timings)),
                   HttpStatusCode.InternalServerError => reply.Decoded(ComputeWire.Default.SolveWire).Bind(wire => wire.Decoded(reply.Timings)).Match(
                       Succ: result => result.Errors.IsEmpty ? reply.Rejected : result.Succeeded,
                       Fail: _ => reply.Rejected),
                   _ => reply.Rejected,
               })))
           select solved;

    public IO<ScriptResult> Evaluate(ScriptCall call, Option<RequestOptions> options = default)
        => IO.lift(() => ScriptWire.Of(call))
            .Bind(script => Send(HttpMethod.Post, "script/evaluate", Some(JsonSerializer.SerializeToUtf8Bytes(script, ComputeWire.Default.ScriptWire)), options))
            .Bind(reply => IO.lift(reply.Succeeded
                ? reply.Decoded(ComputeWire.Default.ScriptReplyWire).Map(static wire => wire.Decoded)
                : reply.Decoded(ComputeWire.Default.ScriptFaultWire).Match(Succ: fault => fault.Decoded<ScriptResult>(call.Language), Fail: _ => reply.Rejected)));

    // --- [POOL]

    public IO<ChildPoolResult> Children(ChildPoolAction action, Option<int> port = default, Option<RequestOptions> options = default)
        => IO.lift(Fault.Unless(port.IsNone || action != ChildPoolAction.Fill, RhinoReason.Unsupported, (action, port)))
            .Bind(_ => Send(HttpMethod.Post, Query(action.Key, port.Map(static held => ("port", held.ToString(CultureInfo.InvariantCulture))).ToSeq()), None, options))
            .Bind(static reply => IO.lift(reply.Read(ComputeWire.Default.PoolWire)))
            .Map(static wire => wire.Decoded);

    public IO<long> PurgeCache(Option<RequestOptions> options = default)
        => Send(HttpMethod.Post, "cache/purge", None, options).Bind(static reply => IO.lift(reply.Read(ComputeWire.Default.PurgeWire))).Map(static wire => wire.Purged);

    // --- [TRANSPORT]

    private IO<T> Get<T>(string path, JsonTypeInfo<T> shape, Option<RequestOptions> options, [CallerMemberName] string operation = "")
        => Send(HttpMethod.Get, path, None, options, operation).Bind(reply => IO.lift(reply.Read(shape)));

    private IO<Seq<(int Index, T Value)>> Answered<T>(
        Seq<(int Index, string Route, Option<(string Type, Seq<string> Members)> Projection, JsonElement[] Arguments)> calls, Option<RequestOptions> options) where T : notnull {
        return (calls is [var single]
                ? Posted(single.Arguments, ComputeWire.Default.JsonElementArray, [], ComputeWire.Default.JsonElement).Map(static answer => Seq(answer))
                : Posted([.. calls.Map(static call => call.Arguments)], ComputeWire.Default.JsonElementArrayArray, [("multiple", "true")], ComputeWire.Default.JsonElementArray)
                    .Map(static answers => toSeq(answers)))
            .Bind(answers => IO.lift(() => Fault.Unless(answers.Count == calls.Count, RhinoReason.Unreadable, (calls[0].Route, Asked: calls.Count, Answered: answers.Count))
                .Bind(_ => Calls.Each(calls.Zip(answers), static (row, _) => ComputeJson.Deserialize<T>(row.Second)
                    .Map(value => (row.First.Index, value)).MapFail(error => Placed(error, row.First.Index))))))
            | @catch(static error => error.Only(RhinoReason.Invalid, RhinoReason.Failed), error => calls is [var refused]
                ? IO.fail<Seq<(int Index, T Value)>>(Placed(error, refused.Index))
                : from first in Answered<T>(calls.Take(calls.Count / 2).Strict(), options)
                  from rest in Answered<T>(calls.Skip(calls.Count / 2).Strict(), options)
                  select first + rest);

        IO<TAnswer> Posted<TBody, TAnswer>(TBody body, JsonTypeInfo<TBody> sent, Seq<(string Key, string Value)> query, JsonTypeInfo<TAnswer> shape)
            => Send(HttpMethod.Post, Query(calls[0].Route, query + calls[0].Projection.Map(static held => ($"return.{held.Type}", string.Join(',', held.Members))).ToSeq()),
                    Some(JsonSerializer.SerializeToUtf8Bytes(body, sent)), options, calls[0].Route)
                .Bind(reply => IO.lift(reply.Expected.Bind(accepted => accepted.Body.Length is 0
                    ? Fault.Of(RhinoReason.Unfinished, calls[0].Route) : accepted.Decoded(shape))));
    }

    private static Error Placed(Error error, int index) => error.Faults<RhinoReason>().Head.Map<Error>(fault => fault.At(index)).IfNone(error);

    private IO<Reply> Send(HttpMethod method, string path, Option<byte[]> body, Option<RequestOptions> options, [CallerMemberName] string operation = "")
        => Traced(operation, options,
            from open in IO.lift(() => Fault.Unless(!IsClosed, RhinoReason.Unavailable, (Endpoint, operation)))
            from reply in IO.liftVAsync(env => ExchangeAsync(
                operation, method, path, body, options.Map(static held => held.Header), options.Bind(static held => held.Timeout) | _address.Timeout, env.Token))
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

    private IO<T> Traced<T>(string operation, Option<RequestOptions> options, IO<T> effect)
        => _address.Activities.Match(
            Some: source => options.Bind(static held => held.Trace).Match(
                Some: link => source.Span(operation, effect, link.Kind, link.Parent),
                None: () => source.Span(operation, effect, ActivityKind.Client)),
            None: () => effect);

    private IO<T> Sourced<T>(GrasshopperDefinition definition, Func<SolveWire, IO<T>> send)
        => IO.lift(definition.Validated)
            .Bind(_ => _contracts.ValueIO)
            .Bind(held => (definition.CacheKey || held.Find(definition).Bind(static contract => contract.CacheKey)).Filter(_ => definition.Source is ReadOnlyMemory<byte>).Match(
                Some: key => send(SolveWire.Of(definition, key))
                    | @catch(static error => error.Only(RhinoReason.Invalid, RhinoReason.Missing), _ => send(SolveWire.Of(definition, definition.Source))),
                None: () => send(SolveWire.Of(definition, definition.Source))));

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

    // --- [CLEANUP]

    public IO<Unit> Close => IO.liftAsync(() => _closing.GetValueAsync(CancellationToken.None)).Bind(static closed => IO.lift(closed)).Uninterrupted;

    public async ValueTask DisposeAsync()
        => _ = (await Close.RunSafeAsync().ConfigureAwait(false))
            .IfFail(error => _address.Logging.Map(static factory => factory.CreateLogger<ComputeSession>()).Iter(logger => logger.Failed(error)));
}
