using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO.Compression;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using Rasm.RhinoCommon.Compute;
using Rasm.RhinoCommon.Units;
using Rasm.Testing;
using Rasm.Traversals;
using Rhino;
using Rhino.Geometry;
using Rhino.Geometry.Intersect;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Compute;

// --- [FIXTURES] ------------------------------------------------------------------------

public static class WallFunctions {
    public static double Offset(double distance) => distance;
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ComputeServerTests {
    private sealed record Received(string Route, string Body, bool Compressed, Option<string> Key, Option<string> Metadata) {
        public JsonElement Json => JsonElement.Parse(Body);
    }

    private sealed class Server(Func<Received, (HttpStatusCode Status, string Body)> answer) : HttpMessageHandler {
        private readonly ConcurrentQueue<Received> _received = new();
        private ComputeServer? _client;

        public int? CompressAbove { get; init; }
        public string? ApiKey { get; init; }

        public ComputeServer Client => _client ??= new ComputeServer(s_endpoint) {
            ApiKey = Optional(ApiKey),
            Client = new HttpClient(this, disposeHandler: false),
            CompressAbove = Optional(CompressAbove),
        };

        public Seq<Received> Received => toSeq(_received).Strict();

        protected override void Dispose(bool disposing) {
            if (disposing)
                _client?.Client.Dispose();
            base.Dispose(disposing);
        }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
            bool compressed = request.Content is { Headers.ContentEncoding.Count: > 0 };
            await using Stream sent = request.Content is { } content ? await content.ReadAsStreamAsync(cancellationToken) : Stream.Null;
            await using GZipStream? decoded = compressed ? new GZipStream(sent, CompressionMode.Decompress, leaveOpen: true) : null;
            using StreamReader text = new(decoded ?? sent, leaveOpen: true);
            Received received = new(
                Assert.IsType<Uri>(request.RequestUri).PathAndQuery, await text.ReadToEndAsync(cancellationToken), compressed, Header("RhinoComputeKey"), Header("Rhino-Compute-Metadata"));
            _received.Enqueue(received);
            (HttpStatusCode status, string body) = answer(received);
            return new HttpResponseMessage(status) {
                Content = new StringContent(body),
                Headers = { { "Accept-Encoding", "gzip" }, { "Server-Timing", "decode;dur=12, solve;dur=48.5, noise, negative;dur=-3" } },
            };

            Option<string> Header(string name) => request.Headers.TryGetValues(name, out IEnumerable<string>? values) ? Some(string.Concat(values)) : None;
        }
    }

    private sealed class HangingServer : HttpMessageHandler {
        private readonly Channel<CancellationToken> _requests = Channel.CreateUnbounded<CancellationToken>();

        public ChannelReader<CancellationToken> Requests => _requests.Reader;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
            await _requests.Writer.WriteAsync(cancellationToken, CancellationToken.None);
            await Task.Delay(Timeout.InfiniteTimeSpan, TimeProvider.System, cancellationToken);
            return new HttpResponseMessage(HttpStatusCode.OK);
        }
    }

    private const string Volume = "/Rhino/Geometry/VolumeMassProperties/Compute-Brep?return.VolumeMassProperties=Volume";

    private static readonly Uri s_endpoint = new("http://127.0.0.1:6500");
    private static readonly SolveContext s_context = new(UnitSystem.Meters, Tolerances.Validated(0.01d, 0.01d, double.DegreesToRadians(1.5d)).ThrowIfFail());

    private static (HttpStatusCode Status, string Body) Ports
        => (HttpStatusCode.OK, """
            {
              "CacheKey": "md5_KEY",
              "Inputs": [{ "Name": "width", "Nickname": null, "ParamType": "Number", "Description": "", "AtLeast": 1, "AtMost": 1, "TreeAccess": false, "Default": null, "Minimum": 0, "Maximum": 10 }],
              "Outputs": [{ "Name": "pts", "Nickname": "P", "ParamType": "Point" }],
              "supporteddataformats": [0, 1]
            }
            """);

    private static RhinoArchive Stored(int volume) => RhinoArchive.From(70, 2382394509u, BitConverter.GetBytes(volume)).ThrowIfFail();

    private static async Task<Fin<T>> AnsweredAsync<T>(ComputeCall<T> call, string body, HttpStatusCode status = HttpStatusCode.OK) where T : notnull {
        using Server server = new(_ => (status, body));
        return await Expect.RunSafeAsync(server.Client.Run(call));
    }

    // --- [CALLS]

    [Fact]
    public async Task ACallIsPostedToTheRouteItsFunctionHasOnAServer() {
        RhinoArchive stored = Stored(1);
        Point3d point = new(1d, 2d, 3d);
        double parameter = 0d;
        Curve[]? overlaps = null;
        Point3d[]? points = null;

        await SentAsync(ComputeCall.Of(() => stored.As<Curve>().GetLength()), "/Rhino/Geometry/Curve/GetLength-Curve", 1);
        await SentAsync(ComputeCall.Of(() => stored.As<Brep>().IsSolid), "/Rhino/Geometry/Brep/GetIsSolid-Brep", 1);
        await SentAsync(ComputeCall.Of(() => VolumeMassProperties.Compute(stored.As<Brep>()).Volume), Volume, 1);
        await SentAsync(ComputeCall.Of(() => VolumeMassProperties.Compute(stored.As<Brep>())).Select(static mass => new { mass.Volume, mass.Centroid }),
            "/Rhino/Geometry/VolumeMassProperties/Compute-Brep?return.VolumeMassProperties=Volume%2CCentroid", 1);
        await SentAsync(ComputeCall.Of(() => Curve.JoinCurves(Seq(stored, stored).As<Curve>(), 0.01d)), "/Rhino/Geometry/Curve/JoinCurves-CurveArray_Double", 2);
        await SentAsync(ComputeCall.Of(() => stored.As<Curve>().ClosestPoint(point, out parameter)), "/Rhino/Geometry/Curve/ClosestPoint-Curve_Point3d_Double", 2);
        await SentAsync(ComputeCall.Of(() => Intersection.CurveBrep(stored.As<Curve>(), stored.As<Brep>(), 0.01d, out overlaps, out points)),
            "/Rhino/Geometry/Intersect/Intersection/CurveBrep-Curve_Brep_Double_CurveArray_Point3dArray", 3);
        await SentAsync(ComputeCall.Of<Mesh>(() => stored.As<Mesh>().Flip(vertexNormals: true, faceNormals: true, faceOrientation: true)), "/Rhino/Geometry/Mesh/Flip-Mesh_Bool_Bool_Bool", 4);
        await SentAsync(ComputeCall.Of<double>("/walls/offset", 1, 2d), "/walls/offset", 2);
        await SentAsync(ComputeCall.Of(() => WallFunctions.Offset(0.2d)), $"/{typeof(WallFunctions).FullName?.Replace('.', '/')}/{nameof(WallFunctions.Offset)}-Double", 1);
        await SentAsync(ComputeCall.Of(() => WallFunctions.Offset(0.2d), "office.walls"), "/office/walls/Offset-Double", 1);

        static async Task SentAsync<T>(ComputeCall<T> call, string route, int arguments) where T : notnull {
            using Server server = new(static _ => (HttpStatusCode.OK, "null"));
            _ = await Expect.RunSafeAsync(server.Client.Run(call));
            Received request = Assert.Single(server.Received);
            Assert.Equal((route, arguments), (request.Route, request.Json.GetArrayLength()));
        }
    }

    [Fact]
    public async Task AnAnswerIsReadByWhatTheFunctionGivesBack() {
        RhinoArchive stored = Stored(1);
        double parameter = 0d;
        ComputeCall<bool> nearest = ComputeCall.Of(() => stored.As<Curve>().ClosestPoint(Point3d.Origin, out parameter));

        Assert.True((await AnsweredAsync(nearest, "[true, 0.25]")).ThrowIfFail());
        Assert.Equal((true, 0.25d), (await AnsweredAsync(nearest.As<(bool Found, double At)>(), "[true, 0.25]")).ThrowIfFail());
        ComputeCall<(bool Found, double At)> both = ComputeCall.Of<(bool Found, double At)>(() => stored.As<Curve>().ClosestPoint(Point3d.Origin, out parameter));
        Assert.Equal((true, 0.25d), (await AnsweredAsync(both, "[true, 0.25]")).ThrowIfFail());
        Assert.Equal(new { Volume = 8d, Centroid = new Point3d(1d, 1d, 1d) },
            (await AnsweredAsync(ComputeCall.Of(() => VolumeMassProperties.Compute(stored.As<Brep>())).Select(static mass => new { mass.Volume, mass.Centroid }), """[8, {"X":1,"Y":1,"Z":1}]"""))
            .ThrowIfFail());
    }

    [Fact]
    public async Task ABodyIsCompressedPastItsFloorOnceTheServerOffersGzip() {
        using Server server = new(static _ => (HttpStatusCode.OK, "1")) { CompressAbove = 1024 };
        string text = new('z', 2048);

        _ = await Seq(text, text, "z").MapM(sent => server.Client.Run(ComputeCall.Of<int>("echo", sent))).RunTestAsync();

        Assert.Equal([($"[\"{text}\"]", false), ($"[\"{text}\"]", true), ("[\"z\"]", false)], server.Received.Map(static request => (request.Body, request.Compressed)));
    }

    [Fact]
    public async Task OnlySeveralCallsAreSentTogetherAndAnEmptyAnswerIsUnfinished() {
        using Server server = new(static request => (HttpStatusCode.OK, request.Route switch {
            "/Rhino/Geometry/Curve/GetLength-Curve" => "10",
            "/Rhino/Geometry/Curve/GetLength-Curve?multiple=true" => "[10, 20]",
            _ => "",
        }));
        Seq<ComputeCall<double>> lengths = Seq(Stored(1), Stored(2)).Map(static stored => ComputeCall.Of(() => stored.As<Curve>().GetLength()));

        Seq<Fin<double>> one = await server.Client.Run(lengths.Take(1), callsPerRequest: 2).RunTestAsync();
        Seq<Fin<double>> two = await server.Client.Run(lengths, callsPerRequest: 2).RunTestAsync();
        _ = await Expect.FailReasonAsync(server.Client.Run(ComputeCall.Of<JsonElement>("empty/route")), RhinoReason.Unfinished);

        Assert.Equal([10d], one.Map(static length => length.ThrowIfFail()));
        Assert.Equal([10d, 20d], two.Map(static length => length.ThrowIfFail()));
        Assert.Equal(-1912572787, server.Received[0].Json[0].GetProperty("opennurbs").GetInt32());
    }

    // --- [SCRIPTS]

    [Fact]
    public async Task AScriptGivesItsOutputsOrWhatItRaisedOrWhyTheServerRefusedIt() {
        ComputeCall<ScriptResult> script = ScriptLanguage.Python3.Call("area = 12.5", outputs: ["area"]);
        ScriptResult ran = (await AnsweredAsync(script, """{"outputs":{"area":12.5},"stdout":"ok","stderr":"","elapsedMs":14.2}""")).ThrowIfFail();
        Fin<ScriptResult> raised = await AnsweredAsync(script,
            """{"error":"ScriptError","type":"ValueError","message":"bad input","traceback":"line 1","stdout":"o","stderr":"e"}""", HttpStatusCode.BadRequest);

        Assert.Equal(12.5d, ran.Output<double>("area").ThrowIfFail());
        Assert.Equal((Some("ok"), Some(NodaTime.Duration.FromMilliseconds(14.2d))), (ran.Stdout, ran.Elapsed));
        Assert.Equal(new ScriptFailure("ValueError", "bad input", "line 1", "o", "e"), Expect.FailedReason(raised, RhinoReason.Raised).Subject);
        _ = Expect.FailedReason(await AnsweredAsync(script, """{"error":"ScriptingDisabled","message":"disabled"}""", HttpStatusCode.Forbidden), RhinoReason.Unsupported);
    }

    // --- [SERVERS]

    [Fact]
    public async Task AProxyIsReadByTheRoutesItAnswersWithoutARhinoChild() {
        using Server server = new(static request => request.Route switch {
            "/healthcheck" => (HttpStatusCode.OK, "healthy"),
            "/validate" => (HttpStatusCode.Unauthorized, "bad key"),
            "/activechildren?initialize=false" => (HttpStatusCode.OK, "0"),
            "/idlespan" => (HttpStatusCode.OK, "3600"),
            _ => (HttpStatusCode.InternalServerError, ""),
        });

        (bool, bool, int, NodaTime.Duration) facts = await (
            from healthy in server.Client.Healthy
            from accepted in server.Client.KeyAccepted
            from children in server.Client.ActiveChildren
            from idle in server.Client.IdleSpan
            select (healthy, accepted, children, idle)).RunTestAsync();

        Assert.Equal((true, false, 0, NodaTime.Duration.FromSeconds(3600d)), facts);
        Assert.Equal(["/healthcheck", "/validate", "/activechildren?initialize=false", "/idlespan"], server.Received.Map(static request => request.Route));
    }

    [Fact]
    public async Task ScriptingRetainsAdditionalLanguagesOfferedByTheWorker() {
        using Server server = new(static _ => (HttpStatusCode.OK, """{"enabled":true,"runtime":"ready","languages":[{"name":"custom","started":true}]}"""));
        Assert.True((await server.Client.Scripting.RunTestAsync())[new ScriptLanguage("custom")]);
    }

    [Fact]
    public async Task AServerShortOfWhatACallerNeedsNamesEveryShortcoming() {
        using Server server = new(static request => request.Route switch {
            "/version" => (HttpStatusCode.OK, """{"rhino":"9.4.26352.2002","compute":"9.0.2.0","git_sha":null}"""),
            "/plugins/rhino/installed" => (HttpStatusCode.OK, """{"Hops":"9.0.2"}"""),
            "/plugins/gh/installed" => (HttpStatusCode.OK, """{"Kangaroo2":"2.5.0"}"""),
            "/script/languages" => (HttpStatusCode.OK, """{"enabled":false,"disabledReason":"disabled","runtime":"ready","languages":[{"name":"python3","started":false}]}"""),
            _ => (HttpStatusCode.NotFound, ""),
        }) { ApiKey = "secret-key" };

        Fin<Unit> met = await Expect.RunSafeAsync(server.Client.Meets(new ComputeRequirements {
            RhinoMinimum = Some(new Version(10, 0)),
            Languages = [ScriptLanguage.Python3],
            RhinoPlugIns = ["hops", "Absent"],
            GrasshopperPlugIns = ["Absent"],
        }));

        Assert.Equal([RhinoReason.Mismatched, RhinoReason.Unsupported, RhinoReason.Missing, RhinoReason.Missing],
            met.RequireFailure().Failures<Fault<RhinoReason>>().Choose(static fault => fault.Reason));
        Assert.Equal((new Version(9, 4, 26352, 2002), new Version(9, 0, 2, 0), Option<string>.None), await server.Client.Version.RunTestAsync());
        Assert.All(server.Received, static request => Assert.Equal(Some("secret-key"), request.Key));
    }

    [Fact]
    public async Task AStoppedCallAndOnePastTheTimeoutOfItsClientEndTheirRequest() {
        CancellationToken token = TestContext.Current.CancellationToken;
        HangingServer hanging = new();
        using HttpClient patient = new(hanging);
        using HttpClient limited = new(hanging, disposeHandler: false) { Timeout = TimeSpan.FromMilliseconds(50) };
        using CancellationTokenSource caller = CancellationTokenSource.CreateLinkedTokenSource(token);
        using EnvIO scope = EnvIO.New(token: caller.Token);

        Task<OperationCanceledException> stopped = Assert.ThrowsAnyAsync<OperationCanceledException>(() => Hang(patient).RunSafeAsync(scope).AsTask());
        CancellationToken stoppedRequest = await hanging.Requests.ReadAsync(token);
        await caller.CancelAsync();
        _ = await stopped;
        Task<Fin<JsonElement>> late = Expect.RunSafeAsync(Hang(limited));
        CancellationToken lateRequest = await hanging.Requests.ReadAsync(token);

        Assert.True(Errors.TimedOut.Is((await late).RequireFailure()));
        Assert.Equal((true, true), (stoppedRequest.IsCancellationRequested, lateRequest.IsCancellationRequested));

        static IO<JsonElement> Hang(HttpClient client) => new ComputeServer(s_endpoint) { Client = client }.Run(ComputeCall.Of<JsonElement>("hang"));
    }

    // --- [DEFINITIONS]

    [Fact]
    public async Task ASolveSendsTheKeyOfADefinitionAndItsBytesOnceTheServerForgotThem() {
        using Server server = new(static request => (request.Route, Keyed: request.Body.Contains("\"Pointer\"", StringComparison.Ordinal)) switch {
            ("/io", _) => Ports,
            (_, true) => (HttpStatusCode.BadRequest, """{"error":"Bad Request","message":"Unable to load grasshopper definition"}"""),
            _ => (HttpStatusCode.OK, """
                {
                  "modelunits": "Millimeters", "dataformat": 0, "warnings": ["minor"],
                  "values": [{ "ParamName": "pts", "InnerTree": {
                    "{0;0}": [],
                    "{0;1}": [null, { "type": "Rhino.Geometry.Point3d", "data": "{\"X\":10.0,\"Y\":20.0,\"Z\":30.0}" }]
                  } }],
                  "values-grasshopper": { "Data": "AAAA" }
                }
                """),
        });

        DefinitionResult solved = await server.Client.Run(GrasshopperDefinition.Read(Encoding.UTF8.GetBytes("<ghx/>"), "panel.ghx"))
            .Bind(panel => server.Client.Run(panel.Solve(s_context, ("width", GrasshopperTree.Of(4.5d))) with { Metadata = Map(("project", (object)"panel")) })).RunTestAsync();

        Assert.Equal(["/io", "/grasshopper", "/grasshopper"], server.Received.Map(static request => request.Route));
        Assert.Equal("md5_KEY", server.Received[1].Json.GetProperty("Pointer").GetString());
        JsonElement sent = server.Received[2].Json;
        Assert.Equal(typeof(RhinoDoc).Assembly.GetName().Version?.Major, sent.GetProperty("DataVersion").GetInt32());
        Assert.Equal("<ghx/>"u8.ToArray(), sent.GetProperty("Algo").GetBytesFromBase64());
        Assert.Equal(1.5d, sent.GetProperty("AngleTolerance").GetDouble(), precision: 9);
        Assert.Equal(("Meters", 0), (sent.GetProperty("ModelUnits").GetString(), sent.GetProperty("DataFormat").GetInt32()));
        Assert.Equal("4.5", sent.GetProperty("Values")[0].GetProperty("InnerTree").GetProperty("{0}")[0].GetProperty("Data").GetString());
        Assert.Equal([Some("""{"project":"panel"}"""), Some("""{"project":"panel"}""")], server.Received.Tail.Map(static request => request.Metadata));

        Assert.Equal(["minor"], solved.Warnings);
        Assert.Equal(Map(("decode", NodaTime.Duration.FromMilliseconds(12d)), ("solve", NodaTime.Duration.FromMilliseconds(48.5d))), solved.Timings);
        Assert.Equal(Convert.FromBase64String("AAAA"), Assert.Single(solved.Archive.ToSeq()).ToArray());
        Assert.Equal([new Point3d(10d, 20d, 30d)], solved.Output<Point3d>("pts").ThrowIfFail());
        Assert.Equal(
            [(Seq(0, 0), Seq<Option<Point3d>>()), (Seq(0, 1), Seq(Option<Point3d>.None, Some(new Point3d(10d, 20d, 30d))))],
            solved.Outputs["pts"].Branches<Point3d>().ThrowIfFail());
    }

    [Fact]
    public async Task AnArchiveOfGrasshopperIsSentAndGivenBackByteForByte() {
        byte[] stored = [0, 255, 10, 13];
        byte[] native = [.. "GH_ARCHIVE_NATIVE_BYTES"u8];
        using Server server = new(request => request.Route is "/io"
            ? Ports
            : (HttpStatusCode.OK, $$$"""{"dataformat":1,"values":[],"values-grasshopper":{"Data":"{{{Convert.ToBase64String(native)}}}"}}"""));

        DefinitionResult solved = await server.Client.Run(GrasshopperDefinition.Read("panel.gh")).Bind(panel => server.Client.Run(panel.Solve(s_context, stored))).RunTestAsync();

        JsonElement sent = server.Received[1].Json;
        Assert.Equal(1, sent.GetProperty("DataFormat").GetInt32());
        Assert.Equal(stored, sent.GetProperty("values-grasshopper").GetProperty("Data").GetBytesFromBase64());
        Assert.Equal(native, Assert.Single(solved.Archive.ToSeq()).ToArray());
    }

    [Fact]
    public async Task EveryUnknownAndMissingInputIsNamedBeforeASolveIsSent() {
        using Server server = new(static _ => Ports);
        GrasshopperDefinition panel = await server.Client.Run(GrasshopperDefinition.Read("panel.gh")).RunTestAsync();

        Fin<DefinitionResult> refused = await Expect.RunSafeAsync(server.Client.Run(panel.Solve(s_context, ("bogus", GrasshopperTree.Of(1)))));

        Assert.Equal([RhinoReason.Missing, RhinoReason.Unsupported], refused.RequireFailure().Failures<Fault<RhinoReason>>().Choose(static fault => fault.Reason));
        Assert.Equal(["/io"], server.Received.Map(static request => request.Route));
    }

    [Fact]
    public async Task AScalarPortRejectsBadCountsAndIntegralBoundsBeforePostingAndSendsOneItemPerBranch() {
        using Server server = new(static _ => Ports);
        GrasshopperDefinition panel = await server.Client.Run(GrasshopperDefinition.Read("panel.gh")).RunTestAsync();
        GrasshopperTree crowded = GrasshopperTree.OfBranches<int>([(Seq(0), Seq(Some(1), Some(2))), (Seq(1), Seq(Some(3)))]);
        foreach (GrasshopperTree tree in Seq(GrasshopperTree.Of<int>(), GrasshopperTree.Of(1, 2), crowded))
            _ = await Expect.FailReasonAsync(server.Client.Run(panel.Solve(s_context, ("width", tree))), RhinoReason.OutOfRange);
        _ = await Expect.FailReasonAsync(server.Client.Run(panel.Solve(s_context, ("width", GrasshopperTree.Of(11L)))), RhinoReason.Unwritable);
        Assert.Equal(["/io"], server.Received.Map(static request => request.Route));

        GrasshopperTree branches = GrasshopperTree.OfBranches<int>([(Seq(0), Seq(Some(1))), (Seq(1), Seq(Some(2)))]);
        _ = await server.Client.Run(panel.Solve(s_context, ("width", branches))).RunTestAsync();
        Assert.Equal(["{0}", "{1}"], server.Received[1].Json.GetProperty("Values")[0].GetProperty("InnerTree").EnumerateObject().Select(static branch => branch.Name), StringComparer.Ordinal);
    }

    [Theory]
    [InlineData(HttpStatusCode.OK)]
    [InlineData(HttpStatusCode.InternalServerError)]
    public async Task AComponentErrorFailsASolveUnderEitherStatusAndKeepsItsOtherOutputs(HttpStatusCode status) {
        using Server server = new(request => request.Route is "/io"
            ? (HttpStatusCode.OK, """{"Inputs":[],"Outputs":[]}""")
            : (status, """{"errors":["component failed"],"values":[{"ParamName":"count","InnerTree":{"{0}":[{"type":"System.Int32","data":"3"}]}}]}"""));

        Fin<DefinitionResult> solved = await Expect.RunSafeAsync(server.Client.Run(GrasshopperDefinition.Read("panel.gh")).Bind(panel => server.Client.Run(panel.Solve(s_context))));

        DefinitionResult partial = Assert.IsType<DefinitionResult>(Expect.FailedReason(solved, RhinoReason.Raised).Subject);
        Assert.True(partial.Archive.IsNone);
        Assert.Equal([3], partial.Output<int>("count").ThrowIfFail());
    }

    // --- [HOSTS]

    [Fact]
    public async Task AChildPoolReportsWhatItStoppedAndStartedAndRefusesATakenPort() {
        using Server server = new(static request => request.Route switch {
            "/launch-child?port=6005" => (HttpStatusCode.Conflict, "port taken"),
            "/launch-child?port=6006" => (HttpStatusCode.OK, """{"spawned":[6006]}"""),
            "/recycle-children" => (HttpStatusCode.OK, """{"shutdown":[6006],"spawned":[6007],"active":1}"""),
            "/cache/purge" => (HttpStatusCode.OK, """{"purged":9}"""),
            _ => (HttpStatusCode.NotFound, ""),
        });

        _ = await Expect.FailReasonAsync(server.Client.Children(ChildPoolAction.Launch, 6005), RhinoReason.Taken);
        Assert.Equal((Seq<int>(), Seq(6006), Option<int>.None), await server.Client.Children(ChildPoolAction.Launch, 6006).RunTestAsync());
        Assert.Equal((Seq(6006), Seq(6007), Some(1)), await server.Client.Children(ChildPoolAction.Recycle).RunTestAsync());
        Assert.Equal(9L, await server.Client.PurgeCache.RunTestAsync());
    }

    [Fact]
    public async Task OnlyAClassUnderARouteIsRegisteredAsAnEndpoint() {
        _ = await Expect.FailReasonAsync(ComputeEndpoints.Register(typeof(WallFunctions), "http://bad"), RhinoReason.Unqualified);
        _ = await Expect.FailReasonAsync(ComputeEndpoints.Register(typeof(IAsyncDisposable), "valid/prefix"), RhinoReason.Invalid);
        await ComputeEndpoints.Register(typeof(WallFunctions), "/custom/walls").RunTestAsync();

        Assert.Equal([("custom/walls", typeof(WallFunctions))], await ComputeEndpoints.Registered.RunTestAsync());
    }
}
