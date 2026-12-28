using System.Collections.Concurrent;
using System.IO.Compression;
using System.Net;
using System.Text;
using System.Text.Json;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Compute;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Testing;
using Rhino;
using Rhino.Geometry;
using Rhino.Geometry.Intersect;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Compute;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ComputeServersTests {
    private const string Volume = "/Rhino/Geometry/VolumeMassProperties/Compute-Brep?return.VolumeMassProperties=Volume";

    private static readonly SolveContext s_context = new(UnitSystem.Meters, Tolerances.Validated(0.01d, 0.01d, double.DegreesToRadians(1.5d)).ThrowIfFail());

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
        await SentAsync(ComputeCall.Of<Mesh>(() => stored.As<Mesh>().Flip(true, true, true)), "/Rhino/Geometry/Mesh/Flip-Mesh_Bool_Bool_Bool", 4);
        await SentAsync(ComputeCall.Of<double>("/walls/offset", 1, 2d), "/walls/offset", 2);
        await SentAsync(ComputeCall.Of(() => WallFunctions.Offset(0.2d)), "/Rasm/RhinoCommon/Documents/Pure/Tests/Compute/WallFunctions/Offset-Double", 1);
        await SentAsync(ComputeCall.Of(() => WallFunctions.Offset(0.2d), "office.walls"), "/office/walls/Offset-Double", 1);

        static async Task SentAsync<T>(ComputeCall<T> call, string route, int arguments) where T : notnull {
            Server server = new(static _ => (HttpStatusCode.OK, "null"));
            _ = await Expect.RunSafeAsync(server.Alone.Run(call));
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
        Assert.Equal(new { Volume = 8d, Centroid = new Point3d(1d, 1d, 1d) },
            (await AnsweredAsync(ComputeCall.Of(() => VolumeMassProperties.Compute(stored.As<Brep>())).Select(static mass => new { mass.Volume, mass.Centroid }), """[8, {"X":1,"Y":1,"Z":1}]"""))
            .ThrowIfFail());

        static Task<Fin<T>> AnsweredAsync<T>(ComputeCall<T> call, string answer) where T : notnull
            => Expect.RunSafeAsync(new Server(_ => (HttpStatusCode.OK, answer)).Alone.Run(call));
    }

    [Fact]
    public async Task ABodyIsCompressedPastItsFloorOnceTheServerOffersGzip() {
        Server server = new(static _ => (HttpStatusCode.OK, "1")) { CompressAbove = 1024 };
        ComputeServers servers = server.Alone;
        string text = new('z', 2048);

        _ = (await Expect.RunSafeAsync(Seq(text, text, "z").MapM(sent => servers.Run(ComputeCall.Of<int>("echo", sent))))).ThrowIfFail();

        Assert.Equal([($"[\"{text}\"]", false), ($"[\"{text}\"]", true), ("[\"z\"]", false)], server.Received.Map(static request => (request.Body, request.Compressed)));
    }

    [Fact]
    public async Task OnlySeveralCallsAreSentTogetherAndAnEmptyAnswerIsUnfinished() {
        Server server = new(static request => (HttpStatusCode.OK, request.Route switch {
            "/Rhino/Geometry/Curve/GetLength-Curve" => "10",
            "/Rhino/Geometry/Curve/GetLength-Curve?multiple=true" => "[10, 20]",
            _ => "",
        }));
        Seq<ComputeCall<double>> lengths = Seq(Stored(1), Stored(2)).Map(static stored => ComputeCall.Of(() => stored.As<Curve>().GetLength()));

        Seq<Fin<double>> one = (await Expect.RunSafeAsync(server.Alone.Run(lengths.Take(1), callsPerRequest: 2))).ThrowIfFail();
        Seq<Fin<double>> two = (await Expect.RunSafeAsync(server.Alone.Run(lengths, callsPerRequest: 2))).ThrowIfFail();
        _ = await Expect.FailReasonAsync(server.Alone.Run(ComputeCall.Of<JsonElement>("empty/route")), RhinoReason.Unfinished);

        Assert.Equal([10d], one.Map(static length => length.ThrowIfFail()));
        Assert.Equal([10d, 20d], two.Map(static length => length.ThrowIfFail()));
        Assert.Equal(-1912572787, server.Received[0].Json[0].GetProperty("opennurbs").GetInt32());
    }

    // --- [SCRIPTS]

    [Fact]
    public async Task AScriptGivesItsOutputsOrWhatItRaisedOrWhyTheServerRefusedIt() {
        ScriptResult ran = (await EvaluatedAsync(enabled: true, HttpStatusCode.OK, """{"outputs":{"area":12.5},"stdout":"ok","stderr":"","elapsedMs":14}""")).ThrowIfFail();
        Fin<ScriptResult> raised = await EvaluatedAsync(enabled: true, HttpStatusCode.BadRequest,
            """{"error":"ScriptError","type":"ValueError","message":"bad input","traceback":"line 1","stdout":"","stderr":"e"}""");

        Assert.Equal(12.5d, ran.Output<double>("area").ThrowIfFail());
        Assert.Equal((Some("ok"), Some(NodaTime.Duration.FromMilliseconds(14d))), (ran.Stdout, ran.Elapsed));
        Assert.Equal(new ScriptFailure("ValueError", "bad input", "line 1", None, "e"), Expect.FailedReason(raised, RhinoReason.Raised).Subject);
        _ = Expect.FailedReason(await EvaluatedAsync(enabled: false, HttpStatusCode.Forbidden, ""), RhinoReason.Unsupported);

        static Task<Fin<ScriptResult>> EvaluatedAsync(bool enabled, HttpStatusCode status, string body)
            => Expect.RunSafeAsync(new Server(request => request.Route is "/script/languages"
                ? (HttpStatusCode.OK, enabled ? """{"enabled":true,"runtime":"ready","languages":[{"name":"python3","started":false}]}""" : """{"enabled":false,"disabledReason":"disabled"}""")
                : (status, body)).Alone.Run(ScriptLanguage.Python3.Call("area = 12.5", outputs: ["area"])));
    }

    // --- [SERVERS]

    [Fact]
    public async Task AServerShortOfWhatACallerNeedsNamesEveryShortcoming() {
        Server server = new(static request => request.Route switch {
            "/version" => (HttpStatusCode.OK, """{"rhino":"9.4.26352.2002","compute":"9.0.2.0","git_sha":null}"""),
            "/plugins/rhino/installed" => (HttpStatusCode.OK, """{"Hops":"9.0.2"}"""),
            "/plugins/gh/installed" => (HttpStatusCode.OK, """{"Kangaroo2":"2.5.0"}"""),
            _ => (HttpStatusCode.NotFound, ""),
        });

        Fin<Unit> met = await Expect.RunSafeAsync(server.Client.Meets(new ComputeRequirements {
            RhinoMinimum = Some(new Version(10, 0)),
            RhinoPlugIns = ["hops", "Absent"],
            GrasshopperPlugIns = ["Absent"],
        }));

        Assert.Equal([RhinoReason.Mismatched, RhinoReason.Missing, RhinoReason.Missing], met.RequireFailure().Failures<Fault<RhinoReason>>().Choose(static fault => fault.Reason));
    }

    // --- [DEFINITIONS]

    [Fact]
    public async Task ASolveSendsTheKeyOfADefinitionAndItsBytesOnceTheServerForgotThem() {
        Server server = new(static request => (request.Route, Keyed: request.Body.Contains("\"Pointer\"", StringComparison.Ordinal)) switch {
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

        DefinitionResult solved = (await Expect.RunSafeAsync(
            from panel in server.Alone.Run(GrasshopperDefinition.Read(Encoding.UTF8.GetBytes("<ghx/>"), "panel.ghx"))
            from made in server.Alone.Run(panel.Solve(s_context, ("width", GrasshopperTree.Of(4.5d))))
            select made)).ThrowIfFail();

        Assert.Equal(["/io", "/grasshopper", "/grasshopper"], server.Received.Map(static request => request.Route));
        Assert.Equal("md5_KEY", server.Received[1].Json.GetProperty("Pointer").GetString());
        JsonElement sent = server.Received[2].Json;
        Assert.Equal("<ghx/>"u8.ToArray(), sent.GetProperty("Algo").GetBytesFromBase64());
        Assert.Equal(1.5d, sent.GetProperty("AngleTolerance").GetDouble(), precision: 9);
        Assert.Equal("Meters", sent.GetProperty("ModelUnits").GetString());
        Assert.Equal("4.5", sent.GetProperty("Values")[0].GetProperty("InnerTree").GetProperty("{0}")[0].GetProperty("Data").GetString());

        Assert.Equal(["minor"], solved.Warnings);
        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(48.5d)), solved.Timings.Find("solve"));
        Assert.True(solved.Archive.IsNone);
        Assert.Equal([new Point3d(10d, 20d, 30d)], solved.Output<Point3d>("pts").ThrowIfFail());
        Assert.Equal(
            [(Seq(0, 0), Seq<Option<Point3d>>()), (Seq(0, 1), Seq(Option<Point3d>.None, Some(new Point3d(10d, 20d, 30d))))],
            solved.Outputs["pts"].Branches<Point3d>().ThrowIfFail());
    }

    [Fact]
    public async Task EveryUnknownAndMissingInputIsNamedBeforeASolveIsSent() {
        Server server = new(static _ => Ports);
        GrasshopperDefinition panel = (await Expect.RunSafeAsync(server.Alone.Run(GrasshopperDefinition.Read("panel.gh")))).ThrowIfFail();

        Fin<DefinitionResult> refused = await Expect.RunSafeAsync(server.Alone.Run(panel.Solve(s_context, ("bogus", GrasshopperTree.Of(1)))));

        Assert.Equal([RhinoReason.Missing, RhinoReason.Unsupported], refused.RequireFailure().Failures<Fault<RhinoReason>>().Choose(static fault => fault.Reason));
        Assert.Equal(["/io"], server.Received.Map(static request => request.Route));
    }

    [Theory]
    [InlineData(HttpStatusCode.OK)]
    [InlineData(HttpStatusCode.InternalServerError)]
    public async Task AComponentErrorFailsASolveUnderEitherStatusAndKeepsItsOtherOutputs(HttpStatusCode status) {
        Server server = new(request => request.Route is "/io"
            ? (HttpStatusCode.OK, """{"Inputs":[],"Outputs":[]}""")
            : (status, """{"errors":["component failed"],"values":[{"ParamName":"count","InnerTree":{"{0}":[{"type":"System.Int32","data":"3"}]}}]}"""));

        Fin<DefinitionResult> solved = await Expect.RunSafeAsync(server.Alone.Run(GrasshopperDefinition.Read("panel.gh")).Bind(panel => server.Alone.Run(panel.Solve(s_context))));

        DefinitionResult partial = Assert.IsType<DefinitionResult>(Expect.FailedReason(solved, RhinoReason.Raised).Subject);
        Assert.Equal([3], partial.Output<int>("count").ThrowIfFail());
    }

    // --- [HOSTS]

    [Fact]
    public async Task AChildPoolReportsWhatItStoppedAndStartedAndRefusesATakenPort() {
        Server server = new(static request => request.Route switch {
            "/launch-child?port=6005" => (HttpStatusCode.Conflict, "port taken"),
            "/recycle-children" => (HttpStatusCode.OK, """{"shutdown":[6006],"spawned":[6007],"active":1}"""),
            _ => (HttpStatusCode.NotFound, ""),
        });

        Assert.Equal((Seq(6006), Seq(6007), Some(1)), (await Expect.RunSafeAsync(server.Client.Children(ChildPoolAction.Recycle))).ThrowIfFail());
        _ = await Expect.FailReasonAsync(server.Client.Children(ChildPoolAction.Launch, 6005), RhinoReason.Taken);
    }

    [Fact]
    public async Task AnEndpointKeepsItsRouteForOneTypeOfFunctions() {
        _ = (await Expect.RunSafeAsync(ComputeEndpoints.Register(typeof(WallFunctions), "/custom.walls"))).ThrowIfFail();
        _ = (await Expect.RunSafeAsync(ComputeEndpoints.Register(typeof(WallFunctions), "custom/walls"))).ThrowIfFail();
        _ = await Expect.FailReasonAsync(ComputeEndpoints.Register(typeof(ComputeServersTests), "custom/walls"), RhinoReason.Taken);
        _ = await Expect.FailReasonAsync(ComputeEndpoints.Register(typeof(IAsyncDisposable)), RhinoReason.Invalid);

        Assert.Equal([("custom/walls", typeof(WallFunctions))], (await Expect.RunSafeAsync(ComputeEndpoints.Registered)).ThrowIfFail());
    }

    // --- [FIXTURES]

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

    private sealed record Received(string Route, string Body, bool Compressed) {
        public JsonElement Json => JsonElement.Parse(Body);
    }

    private sealed class Server(Func<Received, (HttpStatusCode Status, string Body)> answer) : HttpMessageHandler {
        private readonly ConcurrentQueue<Received> _received = new();

        public int? CompressAbove { get; init; }

        public ComputeServer Client => field ??= new ComputeServer(new Uri("http://127.0.0.1:6500")) {
            Client = new HttpClient(this),
            CompressAbove = Optional(CompressAbove),
        };

        public ComputeServers Alone => new(Client);

        public Seq<Received> Received => toSeq(_received).Strict();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
            bool compressed = request.Content is { Headers.ContentEncoding.Count: > 0 };
            await using Stream sent = request.Content is { } content ? await content.ReadAsStreamAsync(cancellationToken) : Stream.Null;
            using StreamReader text = new(compressed ? new GZipStream(sent, CompressionMode.Decompress) : sent);
            Received received = new(Assert.IsType<Uri>(request.RequestUri).PathAndQuery, await text.ReadToEndAsync(cancellationToken), compressed);
            _received.Enqueue(received);
            (HttpStatusCode status, string body) = answer(received);
            return new HttpResponseMessage(status) {
                Content = new StringContent(body),
                Headers = { { "Accept-Encoding", "gzip" }, { "Server-Timing", "decode;dur=12, solve;dur=48.5" } },
            };
        }
    }
}

public static class WallFunctions {
    public static double Offset(double distance) => distance;
}
