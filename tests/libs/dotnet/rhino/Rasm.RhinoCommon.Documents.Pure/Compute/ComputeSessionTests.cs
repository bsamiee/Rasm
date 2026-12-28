using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO.Compression;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using Microsoft.Extensions.Time.Testing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Compute;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Testing;
using Rhino;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Compute;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ComputeSessionTests {
    private const string Length = "rhino/geometry/curve/getlength";

    private static readonly Uri s_endpoint = new("http://127.0.0.1:6500");
    private static readonly SolveContext s_context = new(UnitSystem.Meters, Tolerances.Validated(0.01d, 0.01d, double.DegreesToRadians(1.5d)).ThrowIfFail());
    private static readonly GrasshopperDefinition s_panel = new((ReadOnlyMemory<byte>)Encoding.UTF8.GetBytes("<ghx/>"), "panel.ghx");

    // --- [SESSIONS]

    [Fact]
    public void ServerTimingKeepsEachNamedDurationAndDropsEntriesWithout() {
        Assert.Equal(
            Some(Map(("decode", NodaTime.Duration.FromMilliseconds(544d)), ("solve", NodaTime.Duration.FromMilliseconds(459.5d)))),
            ComputeTimings.Parse("decode;dur=544, solve;desc=run;dur=459.5, noise, negative;dur=-3").Map(static timings => timings.Metrics));
        Assert.True(ComputeTimings.Parse("noise").IsNone);
    }

    [Fact]
    public async Task AProxyIsProbedByTheRoutesItAnswersWithoutARhinoChild() {
        (Fin<ComputeCapabilities> probed, _) = await AskedAsync(static request => request.Route switch {
            "/healthcheck" => (HttpStatusCode.OK, "healthy"),
            "/validate" => (HttpStatusCode.Unauthorized, "bad key"),
            "/activechildren" => (HttpStatusCode.OK, "0"),
            "/idlespan" => (HttpStatusCode.OK, "3600"),
            _ => (HttpStatusCode.InternalServerError, ""),
        }, static session => session.Probe(ComputeProbe.None));

        Assert.Equal(
            new ComputeCapabilities(Healthy: true, KeyAccepted: false, AcceptsGzip: true) { ActiveChildren = Some(0), IdleSpan = Some(NodaTime.Duration.FromSeconds(3600d)) },
            probed.ThrowIfFail());
    }

    [Fact]
    public async Task AServerShortOfWhatACallerNeedsNamesEveryShortcoming() {
        (Fin<ComputeCapabilities> negotiated, Seq<Received> requests) = await AskedAsync(static request => request.Route switch {
            "/healthcheck" or "/validate" => (HttpStatusCode.OK, ""),
            "/version" => (HttpStatusCode.OK, """{"rhino":"9.4.26352.2002","compute":"9.0.2.0","git_sha":null}"""),
            "/plugins/rhino/installed" => (HttpStatusCode.OK, """{"Hops":"9.0.2"}"""),
            "/plugins/gh/installed" => (HttpStatusCode.OK, """{"Kangaroo2":"2.5.0"}"""),
            "/script/languages" => (HttpStatusCode.OK, """{"enabled":false,"disabledReason":"disabled","runtime":"ready","languages":[{"name":"python3","started":false}]}"""),
            _ => (HttpStatusCode.NotFound, ""),
        }, static session => session.Negotiate(new ComputeRequirements {
            RhinoMinimum = Some(new Version(10, 0)),
            Languages = [ScriptLanguage.Python3],
            RhinoPlugIns = ["hops", "Absent"],
            GrasshopperPlugIns = ["Absent"],
        }), apiKey: Some("secret-key"));

        Seq<Fault<RhinoReason>> faults = negotiated.RequireFailure().Failures<Fault<RhinoReason>>();
        Assert.Equal([RhinoReason.Mismatched, RhinoReason.Unsupported, RhinoReason.Missing, RhinoReason.Missing], faults.Choose(static fault => fault.Reason));
        Assert.Equal(
            (nameof(ComputeRequirements.RhinoMinimum), new Version(10, 0), new ComputeVersion(new Version(9, 4, 26352, 2002), new Version(9, 0, 2, 0), None)),
            Assert.IsType<(string, Version, ComputeVersion)>(faults[0].Subject));
        Assert.All(requests, static request => Assert.Equal(Some("secret-key"), request.Key));
    }

    [Fact]
    public async Task AStoppedCallADeadlineAndAClosedSessionEachEndTheirRequestAndLeaveABorrowedClientOpen() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FakeTimeProvider clock = new();
        HangingServer server = new();
        using HttpClient borrowed = new(server);
        GeometryCall hang = new("hang");
        await using ComputeSession session = (await Expect.RunSafeAsync(
            ComputeSession.Open(ComputeAddress.From(s_endpoint).ThrowIfFail() with { Client = Some(borrowed) }, clock))).ThrowIfFail();

        using CancellationTokenSource caller = CancellationTokenSource.CreateLinkedTokenSource(token);
        using EnvIO scope = EnvIO.New(token: caller.Token);
        Task<OperationCanceledException> stopped = Assert.ThrowsAnyAsync<OperationCanceledException>(() => session.Invoke<JsonElement>(hang).RunSafeAsync(scope).AsTask());
        CancellationToken stoppedRequest = await server.Hanging.ReadAsync(token);
        await caller.CancelAsync();
        _ = await stopped;
        Assert.True(stoppedRequest.IsCancellationRequested);

        RequestOptions limited = RequestOptions.From(Guid.CreateVersion7(clock.GetUtcNow()), timeout: Some(NodaTime.Duration.FromSeconds(2))).ThrowIfFail();
        Task<Fin<JsonElement>> late = Expect.RunSafeAsync(session.Invoke<JsonElement>(hang, Some(limited)));
        CancellationToken lateRequest = await server.Hanging.ReadAsync(token);
        clock.Advance(TimeSpan.FromSeconds(1));
        Assert.False(lateRequest.IsCancellationRequested);
        clock.Advance(TimeSpan.FromSeconds(1));
        Assert.True(Errors.TimedOut.Is((await late).RequireFailure()));

        Task<Fin<JsonElement>> open = Expect.RunSafeAsync(session.Invoke<JsonElement>(hang));
        CancellationToken openRequest = await server.Hanging.ReadAsync(token);
        Fin<Unit>[] closed = await Task.WhenAll(Expect.RunSafeAsync(session.Close), Expect.RunSafeAsync(session.Close));
        Assert.All(closed, static result => Assert.True(result.IsSucc));
        _ = Expect.FailedReason(await open, RhinoReason.Unavailable);
        Assert.True(openRequest.IsCancellationRequested);
        _ = await Expect.FailReasonAsync(session.Health(), RhinoReason.Unavailable);

        using HttpResponseMessage afterwards = await borrowed.GetAsync(new Uri(s_endpoint, "healthcheck"), token);
        Assert.Equal(HttpStatusCode.OK, afterwards.StatusCode);
    }

    // --- [REQUESTS]

    [Fact]
    public async Task AProjectedCallNamesItsMembersAndOnlySeveralCallsAreSentAsABatch() {
        GeometryCall projected = new GeometryCall("/rhino/geometry/point3d/add", new Point3d(1, 2, 3)).Returning<Point3d>(static point => point.X, static point => point.Z).ThrowIfFail();

        (Fin<(int, Seq<int>, Seq<int>)> answers, _) = await AskedAsync(static request => request.Route switch {
            "/rhino/geometry/point3d/add?return.Point3d=X%2CZ" => (HttpStatusCode.OK, """{"X":1,"Z":3}"""),
            $"/{Length}" => (HttpStatusCode.OK, "10"),
            $"/{Length}?multiple=true" => (HttpStatusCode.OK, "[10, 20]"),
            _ => (HttpStatusCode.NotFound, ""),
        }, session =>
            from point in session.Invoke<JsonElement>(projected)
            from one in session.Invoke<int>([new GeometryCall(Length, 1)])
            from two in session.Invoke<int>([new GeometryCall(Length, 1), new GeometryCall(Length, 2)])
            select (point.GetProperty("X").GetInt32(), one, two));

        Assert.Equal((1, Seq(10), Seq(10, 20)), answers.ThrowIfFail());
    }

    [Fact]
    public async Task ABodyIsCompressedPastItsFloorOnceTheServerOffersGzip() {
        string text = new('z', 2048);

        (_, Seq<Received> requests) = await AskedAsync(static _ => (HttpStatusCode.OK, "1"), session =>
            from unoffered in session.Invoke<int>(new GeometryCall("echo", text))
            from offered in session.Invoke<int>(new GeometryCall("echo", text))
            from small in session.Invoke<int>(new GeometryCall("echo", "z"))
            select small, compressAbove: Some(1024));

        Assert.Equal([($"[\"{text}\"]", false), ($"[\"{text}\"]", true), ("[\"z\"]", false)], requests.Map(static request => (request.Body, request.Compressed)));
    }

    [Fact]
    public async Task AnAcceptedCallWithoutAnAnswerIsUnfinished()
        => _ = Expect.FailedReason(
            (await AskedAsync(static _ => (HttpStatusCode.OK, ""), static session => session.Invoke<JsonElement>(new GeometryCall(Length, 1)))).Answer, RhinoReason.Unfinished);

    [Fact]
    public async Task ABatchNamesTheOneCallTheServerRefusesAndKeepsWhatFinishedBeforeIt() {
        Seq<GeometryCall> calls = toSeq(Enumerable.Range(0, 8)).Map(static value => new GeometryCall(Length, value)).Strict();
        Atom<Seq<int>> finished = Atom(Seq<int>());

        (Fin<Seq<int>> refused, _) = await AskedAsync(static request => string.Concat(request.Body.Where(static mark => mark is not ('[' or ']'))) switch {
            var values when values.Contains('5', StringComparison.Ordinal) => (HttpStatusCode.BadRequest, "The arguments don't fit GetLength"),
            var values => (HttpStatusCode.OK, request.Route.EndsWith("?multiple=true", StringComparison.Ordinal) ? $"[{values}]" : values),
        }, session => session.Invoke<int>(calls, callsPerRequest: 4, finished: answers => finished.SwapIO(held => held + answers.Map(static answer => answer.Index)).Map(unit)));

        Assert.Equal(Some(5), Expect.FailedReason(refused, RhinoReason.Invalid).Index);
        Assert.Equal([0, 1, 2, 3], finished.Value);
    }

    // --- [DEFINITIONS]

    [Fact]
    public async Task ASolveSendsTheKeyOfADefinitionAndItsBytesOnceTheServerForgotThem() {
        byte[] native = Encoding.UTF8.GetBytes("GH_ARCHIVE_NATIVE_BYTES");
        await using MemoryStream compressed = new();
        await using (DeflateStream deflate = new(compressed, CompressionLevel.Optimal, leaveOpen: true))
            await deflate.WriteAsync(native, TestContext.Current.CancellationToken);
        string solution = $$"""
            {
              "modelunits": "Millimeters", "dataformat": 0, "warnings": ["minor"], "errors": [],
              "values": [{ "ParamName": "pts", "InnerTree": {
                "{0;0}": [],
                "{0;1}": [null, { "type": "Rhino.Geometry.Point3d", "data": "{\"X\":10.0,\"Y\":20.0,\"Z\":30.0}" }]
              } }],
              "values-grasshopper": { "Data": "{{Convert.ToBase64String(compressed.ToArray())}}" }
            }
            """;

        (Fin<DefinitionResult> answer, Seq<Received> requests) = await AskedAsync(request => (request.Route, Keyed: request.Body.Contains("\"pointer\"", StringComparison.Ordinal)) switch {
            ("/io", _) => Panel,
            (_, true) => (HttpStatusCode.BadRequest, "Unable to load grasshopper definition."),
            _ => (HttpStatusCode.OK, solution),
        }, static session => session.Solve(
            s_panel, s_context with { DataFormat = GrasshopperDataFormat.Resthopper }, Map(("width", GrasshopperTree.Of<object>(4.5d))), Some(RequestOptions.Create(TimeProvider.System))));

        Assert.Equal(["/io", "/grasshopper", "/grasshopper"], requests.Map(static request => request.Route));
        Assert.Equal("md5-cache-key", requests[1].Json.GetProperty("pointer").GetString());
        JsonElement sent = requests[2].Json;
        Assert.Equal("<ghx/>"u8.ToArray(), sent.GetProperty("algo").GetBytesFromBase64());
        Assert.Equal(1.5d, sent.GetProperty("angletolerance").GetDouble(), precision: 9);
        Assert.Equal(("Meters", 0), (sent.GetProperty("modelunits").GetString(), sent.GetProperty("dataformat").GetInt32()));
        Assert.True(requests[1].Metadata.IsSome);
        Assert.Equal(requests[1].Metadata, requests[2].Metadata);

        DefinitionResult solved = answer.ThrowIfFail();
        Assert.Equal((Some(UnitSystem.Millimeters), Some(GrasshopperDataFormat.Resthopper)), (solved.ReportedUnits, solved.ReportedFormat));
        Assert.Equal(["minor"], solved.Warnings);
        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(48.5d)), solved.Timings.Bind(static timings => timings.Solve));
        Assert.Equal(native, Assert.Single(solved.NativeArchive.ToSeq()).Inflate(native.Length).ThrowIfFail().ToArray());
        Assert.Equal(
            GrasshopperTree.OfBranches<Point3d>([
                (GrasshopperPath.From(0, 0).ThrowIfFail(), []),
                (GrasshopperPath.From(0, 1).ThrowIfFail(), [None, Some(new Point3d(10d, 20d, 30d))]),
            ]).ThrowIfFail(),
            solved.Output<Point3d>("pts").ThrowIfFail());
    }

    [Fact]
    public async Task ASolveNamesEveryUnknownAndMissingInputBeforeItIsSent() {
        (Fin<DefinitionResult> refused, Seq<Received> requests) = await AskedAsync(static _ => Panel,
            static session => session.Solve(s_panel, s_context, Map(("bogus", GrasshopperTree.Of<object>()))));

        Assert.Equal([RhinoReason.Missing, RhinoReason.Unknown], refused.RequireFailure().Failures<Fault<RhinoReason>>().Choose(static fault => fault.Reason));
        Assert.Equal(["/io"], requests.Map(static request => request.Route));
    }

    [Theory]
    [InlineData(HttpStatusCode.OK)]
    [InlineData(HttpStatusCode.InternalServerError)]
    public async Task AComponentErrorFailsASolveUnderEitherStatusAServerReportsItWith(HttpStatusCode status) {
        (Fin<DefinitionResult> solved, _) = await AskedAsync(
            request => request.Route is "/io" ? (HttpStatusCode.OK, """{"Inputs":[],"Outputs":[]}""") : (status, """{"errors":["component failed"],"warnings":[],"values":[]}"""),
            static session => session.Solve(s_panel, s_context).Bind(static result => IO.lift(result.Succeeded)));

        _ = Expect.FailedReason(solved, RhinoReason.Raised);
    }

    // --- [SCRIPTS]

    [Fact]
    public async Task AScriptReturnsItsOutputsOrWhatPythonRaised() {
        (Fin<ScriptResult> ran, _) = await EvaluatedAsync(HttpStatusCode.OK, """{"outputs":{"area":12.5},"stdout":"ok","stderr":"","elapsedMs":14.2}""");
        (Fin<ScriptResult> raised, _) = await EvaluatedAsync(
            HttpStatusCode.BadRequest, """{"error":"ScriptError","type":"ValueError","message":"bad input","traceback":"line 1","stdout":"o","stderr":"e"}""");
        (Fin<ScriptResult> disabled, _) = await EvaluatedAsync(HttpStatusCode.Forbidden, """{"error":"ScriptingDisabled","message":"disabled"}""");

        ScriptResult result = ran.ThrowIfFail();
        Assert.Equal(12.5d, result.Output<double>("area").ThrowIfFail());
        Assert.Equal((Some("ok"), Some(NodaTime.Duration.FromMilliseconds(14.2d))), (result.Stdout, result.Elapsed));
        Assert.Equal(new ScriptFailure("ValueError", "bad input", "line 1", "o", "e"), Expect.FailedReason(raised, RhinoReason.Raised).Subject);
        _ = Expect.FailedReason(disabled, RhinoReason.Unsupported);

        static Task<(Fin<ScriptResult> Answer, Seq<Received> Requests)> EvaluatedAsync(HttpStatusCode status, string body)
            => AskedAsync(_ => (status, body), static session => session.Evaluate(new ScriptCall(ScriptLanguage.Python3, "area = 12.5") { Outputs = ["area"] }));
    }

    // --- [HOSTS]

    [Fact]
    public async Task AChildPoolReportsWhatItStoppedAndStartedAndRefusesATakenPort() {
        (Fin<ChildPoolResult> recycled, _) = await AskedAsync(Answered, static session => session.Children(ChildPoolAction.Recycle));
        (Fin<ChildPoolResult> taken, _) = await AskedAsync(Answered, static session => session.Children(ChildPoolAction.Launch, 6005));

        Assert.Equal(new ChildPoolResult([6006], [6007], Some(1)), recycled.ThrowIfFail());
        _ = Expect.FailedReason(taken, RhinoReason.Taken);

        static (HttpStatusCode Status, string Body) Answered(Received request)
            => request.Route switch {
                "/launch-child?port=6005" => (HttpStatusCode.Conflict, "port taken"),
                "/recycle-children" => (HttpStatusCode.OK, """{"shutdown":[6006],"spawned":[6007],"active":1}"""),
                _ => (HttpStatusCode.NotFound, ""),
            };
    }

    [Fact]
    public async Task AnEndpointKeepsItsRouteForOneTypeOfOperations() {
        _ = (await Expect.RunSafeAsync(ComputeEndpoints.Register("/custom/test_endpoint", typeof(ComputeSessionTests)))).ThrowIfFail();
        _ = (await Expect.RunSafeAsync(ComputeEndpoints.Register("custom/test_endpoint", typeof(ComputeSessionTests)))).ThrowIfFail();
        _ = await Expect.FailReasonAsync(ComputeEndpoints.Register("custom/test_endpoint", typeof(ComputeTimings)), RhinoReason.Taken);
        _ = await Expect.FailReasonAsync(ComputeEndpoints.Register("http://bad", typeof(ComputeSessionTests)), RhinoReason.Unqualified);
        _ = await Expect.FailReasonAsync(ComputeEndpoints.Register("valid/prefix", typeof(IAsyncDisposable)), RhinoReason.Invalid);

        Seq<(string Prefix, Type Operations)> registered = (await Expect.RunSafeAsync(ComputeEndpoints.Registered)).ThrowIfFail();
        Assert.Equal([("custom/test_endpoint", typeof(ComputeSessionTests))], registered);
    }

    // --- [FIXTURES]

    private static (HttpStatusCode Status, string Body) Panel
        => (HttpStatusCode.OK, """
            {
              "CacheKey": "md5-cache-key",
              "Inputs": [{ "Name": "width", "Nickname": "W", "ParamType": "Number", "AtLeast": 1, "AtMost": 1, "TreeAccess": false }],
              "Outputs": [{ "Name": "pts", "Nickname": "P", "ParamType": "Point" }],
              "supporteddataformats": [0, 1]
            }
            """);

    private static async Task<(Fin<T> Answer, Seq<Received> Requests)> AskedAsync<T>(
        Func<Received, (HttpStatusCode Status, string Body)> answer, Func<ComputeSession, IO<T>> ask, Option<string> apiKey = default, Option<int> compressAbove = default) {
        AnsweringServer server = new(answer);
        using HttpClient client = new(server);
        ComputeAddress address = ComputeAddress.From(s_endpoint, apiKey, compressAbove: compressAbove).ThrowIfFail() with { Client = Some(client) };
        return (await Expect.RunSafeAsync(ComputeSession.Use(address, TimeProvider.System, ask)), server.Requests);
    }

    private sealed record Received(string Route, string Body, bool Compressed, Option<string> Key, Option<string> Metadata) {
        public JsonElement Json => JsonElement.Parse(Body);
    }

    private sealed class AnsweringServer(Func<Received, (HttpStatusCode Status, string Body)> answer) : HttpMessageHandler {
        private readonly ConcurrentQueue<Received> _received = new();

        public Seq<Received> Requests => toSeq(_received).Strict();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
            bool compressed = request.Content is { Headers.ContentEncoding.Count: > 0 };
            await using Stream sent = request.Content is { } content ? await content.ReadAsStreamAsync(cancellationToken) : Stream.Null;
            using StreamReader text = new(compressed ? new GZipStream(sent, CompressionMode.Decompress) : sent);
            Received received = new(
                Assert.IsType<Uri>(request.RequestUri).PathAndQuery, await text.ReadToEndAsync(cancellationToken), compressed, Header("RhinoComputeKey"), Header("Rhino-Compute-Metadata"));
            _received.Enqueue(received);
            (HttpStatusCode status, string body) = answer(received);
            return new HttpResponseMessage(status) {
                Content = new StringContent(body),
                Headers = { { "Accept-Encoding", "gzip" }, { "Server-Timing", "decode;dur=12, solve;dur=48.5" } },
            };

            Option<string> Header(string name) => request.Headers.TryGetValues(name, out IEnumerable<string>? values) ? Some(string.Concat(values)) : None;
        }
    }

    private sealed class HangingServer : HttpMessageHandler {
        private readonly Channel<CancellationToken> _hanging = Channel.CreateUnbounded<CancellationToken>();

        public ChannelReader<CancellationToken> Hanging => _hanging.Reader;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
            await (request.RequestUri is { AbsolutePath: "/healthcheck" } ? Task.CompletedTask : HangAsync());
            return new HttpResponseMessage(HttpStatusCode.OK);

            async Task HangAsync() {
                await _hanging.Writer.WriteAsync(cancellationToken, CancellationToken.None);
                await Task.Delay(Timeout.InfiniteTimeSpan, TimeProvider.System, cancellationToken);
            }
        }
    }
}
