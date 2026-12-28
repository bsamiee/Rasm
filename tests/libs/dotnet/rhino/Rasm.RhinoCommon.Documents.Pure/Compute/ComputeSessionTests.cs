using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.IO.Compression;
using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Extensions.Time.Testing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Compute;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Testing;
using Rhino;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Compute;

// --- [FIXTURES] ------------------------------------------------------------------------

file sealed record RecordedRequest(Uri Uri, Option<string> ApiKey, Option<string> Metadata);

file sealed class StubHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> respond) : HttpMessageHandler {
    private readonly ConcurrentQueue<RecordedRequest> _requests = new();

    public IReadOnlyCollection<RecordedRequest> Requests => _requests;

    internal static StubHandler Synchronous(Func<HttpRequestMessage, HttpResponseMessage> respond)
        => new((request, _) => Task.FromResult(respond(request)));

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
        _requests.Enqueue(new RecordedRequest(
            request.RequestUri ?? throw new InvalidOperationException("Missing request URI"),
            Header(request, "RhinoComputeKey"),
            Header(request, "Rhino-Compute-Metadata")));
        return respond(request, cancellationToken);
    }

    private static Option<string> Header(HttpRequestMessage request, string name)
        => request.Headers.TryGetValues(name, out IEnumerable<string>? values) ? Optional(values.FirstOrDefault()) : None;
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ComputeSessionTests {
    private static readonly Uri s_endpoint = new("http://127.0.0.1:6500");
    private static readonly Tolerances s_tolerances = Tolerances.Validated(0.01d, 0.01d, double.DegreesToRadians(1.5d)).ThrowIfFail();

    private static HttpResponseMessage TextResponse(HttpStatusCode status, string text) => new(status) { Content = new StringContent(text, Encoding.UTF8, "text/plain") };

    private static HttpResponseMessage JsonResponse(HttpStatusCode status, [StringSyntax(StringSyntaxAttribute.Json)] string json)
        => new(status) { Content = new StringContent(json, Encoding.UTF8, "application/json") };

    private static HttpResponseMessage AdvertiseGzip(HttpResponseMessage response) {
        _ = response.Headers.TryAddWithoutValidation("Accept-Encoding", "gzip");
        return response;
    }

    // --- [SESSIONS]

    [Fact]
    public void ComputeTimingsParsesServerTimingHeaderAndIgnoresMalformedEntries() {
        ComputeTimings timings = ComputeTimings.Parse("decode;dur=544, solve;dur=459.5, encode;dur=105, noise, negative;dur=-3").IfNone(static () => throw new InvalidOperationException());

        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(544d)), timings.Decode);
        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(459.5d)), timings.Solve);
        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(105d)), timings.Encode);
        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(459.5d)), timings.Metric("SOLVE"));
        Assert.True(timings.Metric("negative").IsNone);
        Assert.True(ComputeTimings.Parse("").IsNone);
        Assert.True(ComputeTimings.Parse("malformed-entry").IsNone);
    }

    [Fact]
    public async Task ProxyOnlyProbeNeverHitsVersionAcceptsZeroChildrenAndRecordsInvalidKey() {
        FakeTimeProvider clock = new();
        StubHandler handler = StubHandler.Synchronous(static request => request.RequestUri?.AbsolutePath switch {
            "/healthcheck" => AdvertiseGzip(TextResponse(HttpStatusCode.OK, "healthy")),
            "/validate" => TextResponse(HttpStatusCode.Unauthorized, "bad key"),
            "/activechildren" => TextResponse(HttpStatusCode.OK, "0"),
            "/idlespan" => TextResponse(HttpStatusCode.OK, "3600"),
            var path => throw new InvalidOperationException($"Unexpected proxy probe route: {path}"),
        });
        using HttpClient client = new(handler);
        ComputeAddress address = ComputeAddress.From(s_endpoint).ThrowIfFail() with { Client = Some(client) };

        ComputeCapabilities caps = (await Expect.RunSafeAsync(
            ComputeSession.Use(address, clock, static session => session.Probe(ComputeProbe.None)))).ThrowIfFail();

        Assert.True(caps.Healthy);
        Assert.False(caps.KeyAccepted);
        Assert.Equal(Some(0), caps.ActiveChildren);
        Assert.Equal(Some(NodaTime.Duration.FromSeconds(3600d)), caps.IdleSpan);
        Assert.True(caps.AcceptsGzip);
        Assert.True(caps.Version.IsNone);
    }

    [Fact]
    public async Task FullNegotiationHandlesNullGitShaAndAccumulatesAllUnmetRequirements() {
        FakeTimeProvider clock = new();
        StubHandler handler = StubHandler.Synchronous(static request => (request.Method.Method, request.RequestUri?.AbsolutePath) switch {
            ("GET", "/healthcheck") => AdvertiseGzip(TextResponse(HttpStatusCode.OK, "healthy")),
            ("GET", "/validate") => TextResponse(HttpStatusCode.OK, "valid"),
            ("GET", "/activechildren") => TextResponse(HttpStatusCode.OK, "1"),
            ("GET", "/idlespan") => TextResponse(HttpStatusCode.OK, "1800"),
            ("GET", "/version") => JsonResponse(HttpStatusCode.OK, "{\"rhino\":\"9.4.26352.2002\",\"compute\":\"9.0.2.0\",\"git_sha\":null}"),
            ("GET", "/servertime") => JsonResponse(HttpStatusCode.OK, "\"2026-12-18T12:00:00Z\""),
            ("GET", "/plugins/rhino/installed") => JsonResponse(HttpStatusCode.OK, "{\"Hops\":\"9.0.2\"}"),
            ("GET", "/plugins/gh/installed") => JsonResponse(HttpStatusCode.OK, "{\"Kangaroo2\":\"2.5.0\"}"),
            ("GET", "/script/languages") => JsonResponse(HttpStatusCode.OK, "{\"enabled\":false,\"disabledReason\":\"disabled\",\"runtime\":\"ready\",\"languages\":[{\"name\":\"python3\",\"started\":false}]}"),
            _ => TextResponse(HttpStatusCode.NotFound, "not found"),
        });
        using HttpClient client = new(handler);
        ComputeAddress address = ComputeAddress.From(s_endpoint, apiKey: Some("secret-key")).ThrowIfFail() with { Client = Some(client) };

        ComputeCapabilities caps = (await Expect.RunSafeAsync(
            ComputeSession.Use(address, clock, static session => session.Probe(ComputeProbe.All)))).ThrowIfFail();

        Assert.Equal(new Version(9, 4, 26352, 2002), caps.Version.IfNone(static () => throw new InvalidOperationException()).Rhino);
        Assert.True(caps.Version.IfNone(static () => throw new InvalidOperationException()).Commit.IsNone);
        Assert.False(caps.Scripting.Exists(static runtime => runtime.Supports(ScriptLanguage.Python3)));
        Assert.All(handler.Requests, static recorded => Assert.Equal(Some("secret-key"), recorded.ApiKey));

        Error failure = caps.Meets(new ComputeRequirements {
            RhinoMinimum = Some(new Version(10, 0)),
            Languages = [ScriptLanguage.Python3],
            RhinoPlugIns = ["MissingRhinoPlugIn"],
            GrasshopperPlugIns = ["MissingGhPlugIn"],
        }).RequireFailure();
        Seq<Fault<RhinoReason>> faults = failure.Failures<Fault<RhinoReason>>();
        Assert.Equal(4, faults.Count);
        Assert.Contains(faults, static fault => fault.Reason == Some(RhinoReason.Unsupported));
        Assert.Contains(faults, static fault => fault.Reason == Some(RhinoReason.Mismatched));
        Assert.Contains(faults, static fault => fault.Reason == Some(RhinoReason.Missing));
    }

    [Fact]
    public async Task CallerCancellationDeadlinesAndClosingInterruptRequestsAndPreserveTheBorrowedClient() {
        FakeTimeProvider clock = new();
        CancellationToken testCancellation = TestContext.Current.CancellationToken;
        TaskCompletionSource<CancellationToken> entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        StubHandler handler = new(async (request, token) => request.RequestUri?.AbsolutePath switch {
            "/hang" => await WaitForCancellationAsync(token),
            "/healthcheck" => TextResponse(HttpStatusCode.OK, "healthy"),
            var path => throw new InvalidOperationException($"Unexpected transport route: {path}"),
        });
        using HttpClient borrowed = new(handler);
        ComputeAddress address = ComputeAddress.From(s_endpoint).ThrowIfFail() with { Client = Some(borrowed) };
        GeometryCall hang = new("hang");
        await using ComputeSession session = (await Expect.RunSafeAsync(ComputeSession.Open(address, clock))).ThrowIfFail();

        using (CancellationTokenSource callerCancel = CancellationTokenSource.CreateLinkedTokenSource(testCancellation)) {
            using EnvIO scope = EnvIO.New(token: callerCancel.Token);
            Task<OperationCanceledException> cancelled = Assert.ThrowsAnyAsync<OperationCanceledException>(() => session.Invoke<JsonElement>(hang).RunSafeAsync(scope).AsTask());
            CancellationToken transport = await entered.Task.WaitAsync(testCancellation);
            await callerCancel.CancelAsync();
            _ = await cancelled;
            Assert.True(transport.IsCancellationRequested);
        }

        entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        RequestOptions shortTimeout = RequestOptions.From(Guid.CreateVersion7(clock.GetUtcNow()), timeout: Some(NodaTime.Duration.FromSeconds(2))).ThrowIfFail();
        Task<Fin<JsonElement>> timedCall = Expect.RunSafeAsync(session.Invoke<JsonElement>(hang, Some(shortTimeout)));
        CancellationToken timedTransport = await entered.Task.WaitAsync(testCancellation);
        clock.Advance(TimeSpan.FromSeconds(1));
        Assert.False(timedTransport.IsCancellationRequested);
        clock.Advance(TimeSpan.FromSeconds(1));
        Error timeoutError = (await timedCall).RequireFailure();
        Assert.True(Errors.TimedOut.Is(timeoutError));

        entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Task<Fin<JsonElement>> inFlight = Expect.RunSafeAsync(session.Invoke<JsonElement>(hang));
        CancellationToken closingTransport = await entered.Task.WaitAsync(testCancellation);
        Task<Fin<Unit>> close1 = Expect.RunSafeAsync(session.Close);
        Task<Fin<Unit>> close2 = Expect.RunSafeAsync(session.Close);
        _ = (await close1).ThrowIfFail();
        _ = (await close2).ThrowIfFail();
        _ = Expect.FailedReason(await inFlight, RhinoReason.Unavailable);
        Assert.True(closingTransport.IsCancellationRequested);
        Assert.True(session.IsClosed);
        _ = await Expect.FailReasonAsync(session.Health(), RhinoReason.Unavailable);

        using HttpResponseMessage afterClose = await borrowed.GetAsync(new Uri(s_endpoint, "healthcheck"), testCancellation);
        Assert.Equal(HttpStatusCode.OK, afterClose.StatusCode);

        async Task<HttpResponseMessage> WaitForCancellationAsync(CancellationToken token) {
            Task wait = Task.Delay(Timeout.InfiniteTimeSpan, clock, token);
            entered.SetResult(token);
            await wait;
            return TextResponse(HttpStatusCode.OK, "never");
        }
    }

    [Fact]
    public async Task NoRhinoProcessIsReportedOutsideRhinoAndEndpointsRegisterOnlyValidRoutes() {
        Option<RhinoProcess> local = (await Expect.RunSafeAsync(RhinoProcess.Current)).ThrowIfFail();
        Assert.True(local.IsNone);

        _ = await Expect.FailReasonAsync(ComputeEndpoints.Register("http://bad", typeof(ComputeSessionTests)), RhinoReason.Unqualified);
        _ = await Expect.FailReasonAsync(ComputeEndpoints.Register("valid/prefix", typeof(IAsyncDisposable)), RhinoReason.Invalid);

        _ = (await Expect.RunSafeAsync(ComputeEndpoints.Register("/custom/test_endpoint", typeof(ComputeSessionTests)))).ThrowIfFail();
        Seq<(string Prefix, Type Operations)> registered = (await Expect.RunSafeAsync(ComputeEndpoints.Registered)).ThrowIfFail();
        Assert.Contains(registered, static row => row.Prefix is "custom/test_endpoint" && row.Operations == typeof(ComputeSessionTests));
    }

    // --- [REQUESTS]

    [Fact]
    public async Task GeometryCallsSupportProjectionAvoidSingleItemBatchBugCompressAdvertisedRequestsAndRejectEmpty200() {
        FakeTimeProvider clock = new();
        StubHandler handler = new(static async (request, token) => {
            string pathAndQuery = (request.RequestUri ?? throw new InvalidOperationException("Missing request URI")).PathAndQuery;
            if (pathAndQuery.StartsWith("/empty/route", StringComparison.Ordinal))
                return TextResponse(HttpStatusCode.OK, "");

            if (pathAndQuery.StartsWith("/compressed/echo", StringComparison.Ordinal)) {
                Assert.NotNull(request.Content);
                Assert.Contains(request.Content.Headers.ContentEncoding, static encoding => encoding is "gzip");
                await using Stream input = await request.Content.ReadAsStreamAsync(token);
                await using GZipStream gunzip = new(input, CompressionMode.Decompress, leaveOpen: true);
                using JsonDocument echoed = await JsonDocument.ParseAsync(gunzip, cancellationToken: token);
                Assert.Equal(1, echoed.RootElement.GetArrayLength());

                return AdvertiseGzip(JsonResponse(HttpStatusCode.OK, "{\"ok\":true}"));
            }

            return AdvertiseGzip(pathAndQuery.Contains("multiple=true", StringComparison.Ordinal)
                ? JsonResponse(HttpStatusCode.OK, "[10, 20]")
                : JsonResponse(HttpStatusCode.OK, "{\"X\":1,\"Z\":3}"));
        });
        using HttpClient client = new(handler);
        ComputeAddress address = ComputeAddress.From(s_endpoint, compressAbove: Some(0)).ThrowIfFail() with { Client = Some(client) };

        const string Length = "rhino/geometry/curve/getlength";
        GeometryCall projected = new GeometryCall("/rhino/geometry/point3d/add", new Point3d(1, 2, 3)).Returning<Point3d>(static point => point.X, static point => point.Z).ThrowIfFail();

        _ = (await Expect.RunSafeAsync(ComputeSession.Use(address, clock, session =>
            from single in session.Invoke<JsonElement>(projected)
            from singleBatch in session.Invoke<JsonElement>([new GeometryCall(Length, 1)])
            from multiBatch in session.Invoke<int>([new GeometryCall(Length, 1), new GeometryCall(Length, 2)])
            from compressedReply in session.Invoke<JsonElement>(new GeometryCall("compressed/echo", new string('z', 2048)))
            from emptyFault in IO.liftAsync(() => Expect.FailReasonAsync(session.Invoke<JsonElement>(new GeometryCall("empty/route")), RhinoReason.Unfinished))
            select IO.lift(() => {
                Assert.Equal(1, single.GetProperty("X").GetInt32());
                Assert.Single(singleBatch);
                Assert.Equal([10, 20], multiBatch);
                Assert.True(compressedReply.GetProperty("ok").GetBoolean());
                return unit;
            })).Bind(static inner => inner))).ThrowIfFail();

        Seq<string> queries = toSeq(handler.Requests.Select(static r => r.Uri.PathAndQuery)).Strict();
        Assert.Contains(queries, static query => query is "/rhino/geometry/point3d/add?return.Point3d=X%2CZ");
        Assert.Contains(queries, static query => query is "/rhino/geometry/curve/getlength");
        Assert.Contains(queries, static query => query is "/rhino/geometry/curve/getlength?multiple=true");
    }

    [Fact]
    public async Task ABatchNamesTheOneCallTheServerRefusesAndKeepsWhatFinishedBeforeIt() {
        FakeTimeProvider clock = new();
        StubHandler handler = new(static async (request, token) => {
            Assert.NotNull(request.Content);
            JsonElement body = JsonElement.Parse(await request.Content.ReadAsStringAsync(token));
            bool batch = request.RequestUri?.Query.Contains("multiple=true", StringComparison.Ordinal) ?? false;
            int[] sent = [.. (batch ? body.EnumerateArray().Select(static row => row[0]) : [body[0]]).Select(static value => value.GetInt32())];
            return sent.Contains(5)
                ? TextResponse(HttpStatusCode.BadRequest, "The arguments don't fit GetLength")
                : JsonResponse(HttpStatusCode.OK, batch ? JsonSerializer.Serialize(sent) : JsonSerializer.Serialize(sent[0]));
        });
        using HttpClient client = new(handler);
        ComputeAddress address = ComputeAddress.From(s_endpoint).ThrowIfFail() with { Client = Some(client) };
        Seq<GeometryCall> calls = toSeq(Enumerable.Range(0, 8)).Map(static value => new GeometryCall("rhino/geometry/curve/getlength", value)).Strict();
        Atom<Seq<int>> finished = Atom(Seq<int>());

        Fin<Seq<int>> refused = await Expect.RunSafeAsync(ComputeSession.Use(address, clock, session => session.Invoke<int>(calls, callsPerRequest: 4,
            finished: answers => finished.SwapIO(held => held + answers.Map(static answer => answer.Index)).Map(unit))));

        Assert.Equal(Some(5), Expect.FailedReason(refused, RhinoReason.Invalid).Index);
        Assert.Equal([0, 1, 2, 3], finished.Value);
    }

    [Fact]
    public async Task GrasshopperSolveValidatesContractConvertsDegreesFallsBackOnCacheMissAndPreservesNativeArchive() {
        FakeTimeProvider clock = new();
        byte[] nativePayload = Encoding.UTF8.GetBytes("GH_ARCHIVE_NATIVE_BYTES");
        await using MemoryStream compressedStream = new();
        await using (DeflateStream deflate = new(compressedStream, CompressionLevel.Optimal, leaveOpen: true))
            await deflate.WriteAsync(nativePayload, TestContext.Current.CancellationToken);
        string nativeBase64 = Convert.ToBase64String(compressedStream.ToArray());
        int solveAttempts = 0;

        StubHandler handler = new(async (request, token) => {
            string? path = request.RequestUri?.AbsolutePath;
            if (path is "/io") {
                return JsonResponse(HttpStatusCode.OK, """
                    {
                      "Description": "Parametric panel",
                      "FileName": "panel.ghx",
                      "CacheKey": "md5-cache-key",
                      "Inputs": [
                        { "Name": "width", "Nickname": "W", "ParamType": "Number", "AtLeast": 1, "AtMost": 1, "TreeAccess": false }
                      ],
                      "Outputs": [
                        { "Name": "pts", "Nickname": "P", "ParamType": "Point" }
                      ],
                      "supporteddataformats": [0, 1],
                      "Warnings": [],
                      "Errors": []
                    }
                    """);
            }

            Assert.NotNull(request.Content);
            string body = await request.Content.ReadAsStringAsync(token);
            JsonElement payload = JsonElement.Parse(body);
            int attempt = Interlocked.Increment(ref solveAttempts);
            if (attempt is 1) {
                Assert.Equal("md5-cache-key", payload.GetProperty("pointer").GetString());
                return TextResponse(HttpStatusCode.BadRequest, "Unable to load grasshopper definition.");
            }

            Assert.False(payload.TryGetProperty("pointer", out _));
            Assert.False(string.IsNullOrEmpty(payload.GetProperty("algo").GetString()));
            Assert.Equal(1.5d, payload.GetProperty("angletolerance").GetDouble(), precision: 9);
            Assert.Equal("Meters", payload.GetProperty("modelunits").GetString());
            Assert.Equal((int)GrasshopperDataFormat.Resthopper, payload.GetProperty("dataformat").GetInt32());

            HttpResponseMessage ok = JsonResponse(HttpStatusCode.OK, $$"""
                {
                  "pointer": "md5-cache-key",
                  "modelunits": "Millimeters",
                  "dataformat": 0,
                  "warnings": ["minor"],
                  "errors": [],
                  "values": [
                    {
                      "ParamName": "pts",
                      "InnerTree": {
                        "{0;0}": [],
                        "{0;1}": [
                          null,
                          { "type": "Rhino.Geometry.Point3d", "data": "{\"X\":10.0,\"Y\":20.0,\"Z\":30.0}" }
                        ]
                      }
                    }
                  ],
                  "values-grasshopper": {
                    "Data": "{{nativeBase64}}"
                  }
                }
                """);
            ok.Headers.TryAddWithoutValidation("Server-Timing", "decode;dur=12, solve;dur=48, encode;dur=5");
            return ok;
        });
        using HttpClient client = new(handler);
        ComputeAddress address = ComputeAddress.From(s_endpoint).ThrowIfFail() with { Client = Some(client) };
        SolveContext context = new(UnitSystem.Meters, s_tolerances) { DataVersion = 8, DataFormat = GrasshopperDataFormat.Resthopper };
        GrasshopperDefinition panel = new((ReadOnlyMemory<byte>)Encoding.UTF8.GetBytes("<ghx/>"), "panel.ghx");
        RequestOptions options = RequestOptions.Create(clock);

        DefinitionResult solved = (await Expect.RunSafeAsync(ComputeSession.Use(address, clock, session =>
            from rejected in session.Solve(panel, context, Map(("bogus", GrasshopperTree.Of<object>())), Some(options)).Try().Run().As()
            from rejectedUnknown in IO.lift(() => {
                Error bad = rejected.RequireFailure();
                Seq<Fault<RhinoReason>> faults = bad.Failures<Fault<RhinoReason>>();
                Assert.Contains(faults, static fault => fault.Reason == Some(RhinoReason.Unknown));
                Assert.Contains(faults, static fault => fault.Reason == Some(RhinoReason.Missing));
                return unit;
            })
            from result in session.Solve(panel, context, Map(("width", GrasshopperTree.Of<object>(4.5d))), Some(options))
            select result))).ThrowIfFail();

        Assert.Equal(Some(UnitSystem.Millimeters), solved.ReportedUnits);
        Assert.Equal(Some(GrasshopperDataFormat.Resthopper), solved.ReportedFormat);
        Assert.Equal(nativePayload, solved.NativeArchive.IfNone(static () => throw new InvalidOperationException()).Inflate(nativePayload.Length).ThrowIfFail().ToArray());
        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(48d)), solved.Timings.Bind(static t => t.Solve));

        GrasshopperTree<Point3d> points = solved.Output<Point3d>("pts").ThrowIfFail();
        Assert.True(points.Branch(GrasshopperPath.From(0, 0).ThrowIfFail()).Exists(static b => b.IsEmpty));
        Assert.True(points.Item(GrasshopperPath.From(0, 1).ThrowIfFail(), 0).IsNone);
        Assert.Equal(Some(new Point3d(10d, 20d, 30d)), points.Item(GrasshopperPath.From(0, 1).ThrowIfFail(), 1));

        Seq<RecordedRequest> solveRequests = toSeq(handler.Requests.Where(static r => r.Uri.AbsolutePath is "/grasshopper")).Strict();
        Assert.Collection(solveRequests,
            first => Assert.True(first.Metadata.IsSome),
            second => Assert.Equal(solveRequests[0].Metadata, second.Metadata));
    }

    [Fact]
    public async Task GrasshopperSolveSurfacesComponentErrorsOnBothHttp200AndHttp500() {
        FakeTimeProvider clock = new();
        int solves = 0;
        StubHandler handler = StubHandler.Synchronous(request => request.RequestUri?.AbsolutePath is "/io"
            ? JsonResponse(HttpStatusCode.OK, "{\"Inputs\":[],\"Outputs\":[]}")
            : JsonResponse(Interlocked.Increment(ref solves) is 1 ? HttpStatusCode.OK : HttpStatusCode.InternalServerError,
                "{\"errors\":[\"component failed\"],\"warnings\":[],\"values\":[]}"));
        using HttpClient client = new(handler);
        ComputeAddress address = ComputeAddress.From(s_endpoint).ThrowIfFail() with { Client = Some(client) };
        SolveContext context = new(UnitSystem.Millimeters, s_tolerances);
        GrasshopperDefinition definition = new((ReadOnlyMemory<byte>)new byte[] { 1, 2, 3 });

        _ = (await Expect.RunSafeAsync(ComputeSession.Use(address, clock, session =>
            from first in session.Solve(definition, context)
            from checkedFirst in IO.lift(() => {
                _ = Expect.FailedReason(first.Succeeded, RhinoReason.Raised);
                return unit;
            })
            from checkedSecond in IO.liftAsync(() => Expect.FailReasonAsync(session.Solve(definition, context), RhinoReason.Raised))
            select unit))).ThrowIfFail();
    }

    [Fact]
    public async Task ScriptingMapsSuccessDisabledAndScriptErrorsAndPoolReportsConflicts() {
        FakeTimeProvider clock = new();
        StubHandler handler = new(static async (request, token) => request.RequestUri?.PathAndQuery switch {
            "/script/evaluate" => await Assert.IsType<HttpContent>(request.Content, exactMatch: false).ReadAsStringAsync(token) switch {
                var body when body.Contains("raise", StringComparison.Ordinal) => JsonResponse(
                    HttpStatusCode.BadRequest, """{"error":"ScriptError","type":"ValueError","message":"bad input","traceback":"line 1","stdout":"o","stderr":"e"}"""),
                var body when body.Contains("disabled", StringComparison.Ordinal) => JsonResponse(
                    HttpStatusCode.Forbidden, """{"error":"ScriptingDisabled","message":"disabled"}"""),
                _ => JsonResponse(HttpStatusCode.OK, """{"outputs":{"area":12.5},"stdout":"ok","stderr":"","elapsedMs":14.2}"""),
            },
            "/launch-child?port=6005" => TextResponse(HttpStatusCode.Conflict, "port taken"),
            "/launch-child?port=6006" => JsonResponse(HttpStatusCode.OK, """{"spawned":[6006]}"""),
            "/recycle-children" => JsonResponse(HttpStatusCode.OK, """{"shutdown":[6006],"spawned":[6007],"active":1}"""),
            "/cache/purge" => JsonResponse(HttpStatusCode.OK, """{"purged":9}"""),
            _ => TextResponse(HttpStatusCode.NotFound, "missing"),
        });
        using HttpClient client = new(handler);
        ComputeAddress address = ComputeAddress.From(s_endpoint).ThrowIfFail() with { Client = Some(client) };

        _ = (await Expect.RunSafeAsync(ComputeSession.Use(address, clock, session =>
            from ok in session.Evaluate(new ScriptCall(ScriptLanguage.Python3, "area = 12.5") { Outputs = ["area"] })
            from area in IO.lift(ok.Output<double>("area"))
            from verifiedOk in IO.lift(() => {
                Assert.Equal(12.5d, area);
                Assert.Equal(Some("ok"), ok.Stdout);
                Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(14.2d)), ok.Elapsed);
                return unit;
            })
            from disabled in IO.liftAsync(() => Expect.FailReasonAsync(
                session.Evaluate(new ScriptCall(ScriptLanguage.Python3, "disabled")),
                RhinoReason.Unsupported))
            from scriptFail in IO.liftAsync(() => Expect.FailReasonAsync(
                session.Evaluate(new ScriptCall(ScriptLanguage.Python3, "raise ValueError()")),
                RhinoReason.Raised))
            from verifiedFail in IO.lift(() => {
                ScriptFailure detail = Assert.IsType<ScriptFailure>(scriptFail.Subject);
                Assert.Equal(Some("ValueError"), detail.Type);
                Assert.Equal(Some("line 1"), detail.Traceback);
                return unit;
            })
            from conflictPort in IO.liftAsync(() => Expect.FailReasonAsync(session.Children(ChildPoolAction.Launch, 6005), RhinoReason.Taken))
            from launched in session.Children(ChildPoolAction.Launch, 6006)
            from recycled in session.Children(ChildPoolAction.Recycle)
            from purged in session.PurgeCache()
            select IO.lift(() => {
                Assert.Equal([6006], launched.Spawned);
                Assert.Equal([6006], recycled.Shutdown);
                Assert.Equal([6007], recycled.Spawned);
                Assert.Equal(9L, purged);
                return unit;
            })).Bind(static inner => inner))).ThrowIfFail();
    }
}
