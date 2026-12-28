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
        Assert.Equal(Stored(2), (await AnsweredAsync(ComputeCall.Of(() => stored.As<Brep>().DuplicateBrep()).As<RhinoArchive>(), Stored(2).ToJson())).ThrowIfFail());
        _ = Expect.FailedReason(await AnsweredAsync(nearest, "null"), RhinoReason.Unreadable);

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

    // --- [SEVERAL_SERVERS]

    [Fact]
    public async Task EachCallGoesWhereItCanBeAnsweredAndTwoFailuresLeaveTheOthersStanding() {
        Server older = Measuring("8.15.25019.0", lacksVolume: true);
        Server newer = Measuring("9.4.26357.0");
        Server unlicensed = new(static _ => (HttpStatusCode.Unauthorized, "Unauthorized client."));
        ComputeServers servers = new(unlicensed.Client, older.Client, newer.Client);
        Seq<ComputeCall<double>> calls = Volumes(200);

        Seq<Fin<double>> answers = (await Expect.RunSafeAsync(servers.Run(calls, callsPerRequest: 16))).ThrowIfFail();

        Assert.Equal([17, 142], toSeq(answers.Index()).Filter(static row => row.Item.IsFail).Map(static row => row.Index));
        Assert.All(toSeq(answers.Index()).Filter(static row => row.Item.IsSucc), static row => Assert.Equal((double)row.Index, row.Item.ThrowIfFail()));
        Assert.Contains("brep 17 is open", Expect.FailedReason(answers[17], RhinoReason.Failed).Inner.Map(static inner => inner.Message).IfNone(""), StringComparison.Ordinal);
        Assert.Equal([Volume, $"{Volume}&multiple=true"], (older.Received + newer.Received).Map(static request => request.Route).AsEnumerable().Distinct().Order(StringComparer.Ordinal));
        Assert.True(older.Received.Count <= 16);
    }

    [Fact]
    public async Task GeometryOfANewerRhinoIsNeverSentToAnOlderOne() {
        Server older = Measuring("8.15.25019.0");
        Server newer = Measuring("9.4.26357.0");
        ComputeServers servers = new(older.Client, newer.Client);
        RhinoArchive recent = RhinoArchive.From(90, 2382394509u, [3, 0]).ThrowIfFail();

        double volume = (await Expect.RunSafeAsync(servers.Run(ComputeCall.Of(() => VolumeMassProperties.Compute(recent.As<Brep>()).Volume)))).ThrowIfFail();
        Fin<double> alone = await Expect.RunSafeAsync(older.Alone.Run(ComputeCall.Of(() => VolumeMassProperties.Compute(recent.As<Brep>()).Volume)));

        Assert.Equal(3d, volume);
        _ = Expect.FailedReason(alone, RhinoReason.Mismatched);
        Assert.All(older.Received, static request => Assert.Equal("/version", request.Route));
        Assert.Equal(-1912572787, newer.Received.Last.Map(static request => request.Json[0].GetProperty("opennurbs").GetInt32()).IfNone(0));
    }

    [Fact]
    public async Task AStoppedRunGoesOnInAnotherProcessWithWhatIsLeft() {
        ConcurrentDictionary<string, JsonElement> disk = new(StringComparer.Ordinal);
        AnswerStore store = new(
            key => IO.lift(() => disk.TryGetValue(key, out JsonElement held) ? Some(held) : None),
            (key, answer) => IO.lift(() => ignore(disk.TryAdd(key, answer))));
        using CancellationTokenSource evening = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        Server first = Measuring("9.4.26357.0");
        Server second = Measuring("9.4.26357.0");

        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => first.Alone
            .Run(Volumes(40), store: store, answered: (_, _) => IO.liftAsync(() => disk.Count >= 20 ? evening.CancelAsync().ToUnit() : Task.FromResult(unit))).RunAsync(evening.Token).AsTask());
        int saved = disk.Count;
        Seq<Fin<double>> answers = (await Expect.RunSafeAsync(second.Alone.Run(Volumes(40), store: store))).ThrowIfFail();

        Assert.InRange(saved, 20, 39);
        Assert.Equal(40 - saved, second.Received.Count);
        Assert.Equal([17], toSeq(answers.Index()).Filter(static row => row.Item.IsFail).Map(static row => row.Index));
        Assert.Equal(39d * 40d / 2d - 17d, answers.Sum(static answer => answer.IfFail(0d)));
    }

    [Fact]
    public async Task AScriptThatWasLostOnTheWayIsNotSentAgain() {
        Server losing = Scripting(static () => throw new HttpRequestException("reset", inner: null, statusCode: null));
        Server ready = Scripting(static () => (HttpStatusCode.OK, """{"outputs":{"area":12.5},"stdout":"ok","stderr":"","elapsedMs":14}"""));
        Server disabled = new(static request => request.Route is "/script/languages"
            ? (HttpStatusCode.OK, """{"enabled":false,"disabledReason":"Set RHINO_COMPUTE_ENABLE_SCRIPTING"}""")
            : (HttpStatusCode.Forbidden, ""));
        ComputeCall<ScriptResult> script = ScriptLanguage.Python3.Call("area = w * 2.5", Map(("w", (object)5d)), ["area"]);

        Fin<ScriptResult> lost = await Expect.RunSafeAsync(new ComputeServers(losing.Client, ready.Client).Run(script));
        ScriptResult ran = (await Expect.RunSafeAsync(new ComputeServers(disabled.Client, ready.Client).Run(script))).ThrowIfFail();

        _ = Expect.FailedReason(lost, RhinoReason.Unfinished);
        Assert.Equal(12.5d, ran.Output<double>("area").ThrowIfFail());
        Assert.Equal((Some("ok"), Some(NodaTime.Duration.FromMilliseconds(14d))), (ran.Stdout, ran.Elapsed));
        Assert.Equal(["/script/languages", "/script/evaluate"], ready.Received.Map(static request => request.Route));

        static Server Scripting(Func<(HttpStatusCode, string)> evaluated)
            => new(request => request.Route is "/script/languages"
                ? (HttpStatusCode.OK, """{"enabled":true,"runtime":"ready","languages":[{"name":"python3","started":true}]}""")
                : evaluated());
    }

    [Fact]
    public async Task WhatAScriptRaisedIsTheSubjectOfItsFailure() {
        Server server = new(static request => request.Route is "/script/languages"
            ? (HttpStatusCode.OK, """{"enabled":true,"runtime":"ready","languages":[{"name":"csharp","started":false}]}""")
            : (HttpStatusCode.BadRequest, """{"error":"ScriptError","type":"CompileException","message":"CS0103","traceback":"line 1","stdout":"","stderr":"e"}"""));

        Fin<ScriptResult> raised = await Expect.RunSafeAsync(server.Alone.Run(ScriptLanguage.CSharp.Call("area = w;")));

        Assert.Equal(new ScriptFailure("CompileException", "CS0103", "line 1", None, "e"), Expect.FailedReason(raised, RhinoReason.Raised).Subject);
    }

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
    public async Task EveryUnknownMissingAndUnfitInputIsNamedBeforeASolveIsSent() {
        Server server = new(static _ => Ports);
        GrasshopperDefinition panel = (await Expect.RunSafeAsync(server.Alone.Run(GrasshopperDefinition.Read("panel.gh")))).ThrowIfFail();

        Fin<DefinitionResult> refused = await Expect.RunSafeAsync(server.Alone.Run(panel.Solve(s_context, ("bogus", GrasshopperTree.Of(1)))));
        Fin<DefinitionResult> wide = await Expect.RunSafeAsync(server.Alone.Run(panel.Solve(s_context, ("width", GrasshopperTree.Of(11d)))));

        Assert.Equal([RhinoReason.Missing, RhinoReason.Unsupported], refused.RequireFailure().Failures<Fault<RhinoReason>>().Choose(static fault => fault.Reason));
        _ = Expect.FailedReason(wide, RhinoReason.OutOfRange);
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

    private static Seq<ComputeCall<double>> Volumes(int count)
        => toSeq(Enumerable.Range(0, count)).Map(static volume => Stored(volume)).Map(static stored => ComputeCall.Of(() => VolumeMassProperties.Compute(stored.As<Brep>()).Volume)).Strict();

    private static Server Measuring(string rhino, bool lacksVolume = false)
        => new(request => request.Route switch {
            "/version" => (HttpStatusCode.OK, $$"""{"rhino":"{{rhino}}","compute":"9.0.2.0","git_sha":null}"""),
            "/activechildren" => (HttpStatusCode.OK, "4"),
            _ when lacksVolume => (HttpStatusCode.NotFound, ""),
            var route => Measured(request.Json, route.EndsWith("multiple=true", StringComparison.Ordinal)),
        });

    private static (HttpStatusCode Status, string Body) Measured(JsonElement body, bool several) {
        Seq<int> volumes = (several ? toSeq(body.EnumerateArray()) : Seq(body)).Map(static call => (int)call[0].GetProperty("data").GetBytesFromBase64()[0]).Strict();
        return volumes.Find(static volume => volume is 17 or 142).Match(
            Some: static open => (HttpStatusCode.InternalServerError, $$"""{"error":"Internal Server Error","message":"brep {{open}} is open"}"""),
            None: () => (HttpStatusCode.OK, several ? $"[{string.Join(',', volumes)}]" : $"{volumes[0]}"));
    }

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

        public Seq<Received> Received => toSeq(_received).Filter(static request => request.Route is not "/activechildren").Strict();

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
