using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using Microsoft.Extensions.Time.Testing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Testing;
using Rhino;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ComputeSessionTests {
    private static readonly Uri s_endpoint = new("http://127.0.0.1:6500");
    private static readonly Tolerances s_tolerances = Tolerances.Validated(0.01d, 0.01d, double.DegreesToRadians(1.5d)).ThrowIfFail();

    // --- [IDENTITY_AND_TIMINGS]

    [Fact]
    public void RequestMetadataEnforcesComputeLimitsAndIdentityMergesCorrelationAndCandidate() {
        _ = Expect.FailedReason(RequestMetadata.From([]), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(
            RequestMetadata.From(toSeq(Enumerable.Range(0, RequestMetadata.MaxKeys + 1).Select(static i => ($"k{i}", (MetadataValue)i)))),
            RhinoReason.OutOfRange);
        _ = Expect.FailedReason(RequestMetadata.From([(new string('k', RequestMetadata.MaxKeyLength + 1), (MetadataValue)"v")]), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(RequestMetadata.From([("key", (MetadataValue)new string('v', RequestMetadata.MaxValueLength + 1))]), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(RequestMetadata.From([("key", (MetadataValue)double.NaN)]), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(
            RequestMetadata.From(toSeq(Enumerable.Range(0, 10).Select(static i => ($"k{i}", (MetadataValue)new string('x', 490))))),
            RhinoReason.OutOfRange);

        RequestMetadata baseMeta = RequestMetadata.From([
            ("stage", (MetadataValue)"opt"),
            ("attempt", (MetadataValue)2L),
            ("weight", (MetadataValue)0.75d),
            ("cached", (MetadataValue)true),
        ]).ThrowIfFail();
        Guid correlation = Guid.Parse("01960000-0000-7000-8000-000000000042");
        _ = Expect.FailedReason(RequestIdentity.From(Guid.Empty), RhinoReason.Invalid);
        _ = Expect.FailedReason(RequestIdentity.From(correlation, candidate: Some("   ")), RhinoReason.Invalid);
        _ = Expect.FailedReason(RequestIdentity.From(correlation, timeout: Some(NodaTime.Duration.Zero)), RhinoReason.OutOfRange);

        RequestIdentity identity = RequestIdentity.From(
            correlation,
            candidate: Some("cand-17"),
            metadata: Some(baseMeta),
            timeout: Some(NodaTime.Duration.FromSeconds(5))).ThrowIfFail();
        RequestMetadata header = identity.HeaderMetadata().ThrowIfFail();
        JsonElement parsed = JsonElement.Parse(header.HeaderValue);

        Assert.Equal(correlation.ToString("D"), parsed.GetProperty("request_id").GetString());
        Assert.Equal("cand-17", parsed.GetProperty("candidate").GetString());
        Assert.Equal("opt", parsed.GetProperty("stage").GetString());
        Assert.Equal(2L, parsed.GetProperty("attempt").GetInt64());
        Assert.Equal(0.75d, parsed.GetProperty("weight").GetDouble());
        Assert.True(parsed.GetProperty("cached").GetBoolean());
    }

    [Fact]
    public void ComputeTimingsParsesServerTimingHeaderAndIgnoresMalformedEntries() {
        ComputeTimings timings = ComputeTimings.Parse("decode;dur=544, solve;dur=459.5, encode;dur=105, noise, negative;dur=-3").IfNone(() => throw new InvalidOperationException());

        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(544d)), timings.Decode);
        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(459.5d)), timings.Solve);
        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(105d)), timings.Encode);
        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(459.5d)), timings.Metric("SOLVE"));
        Assert.True(timings.Metric("negative").IsNone);
        Assert.True(ComputeTimings.Parse("").IsNone);
        Assert.True(ComputeTimings.Parse("malformed-entry").IsNone);
    }

    // --- [NEGOTIATION]

    [Fact]
    public async Task ProxyOnlyProbeNeverHitsVersionAcceptsZeroChildrenAndRecordsInvalidKey() {
        FakeTimeProvider clock = new();
        using StubHandler handler = new(static (request, _) => {
            string path = request.RequestUri?.AbsolutePath ?? "";
            HttpResponseMessage response = path switch {
                "/healthcheck" => TextResponse(HttpStatusCode.OK, "healthy", acceptEncodingGzip: true),
                "/validate" => TextResponse(HttpStatusCode.Unauthorized, "bad key"),
                "/activechildren" => TextResponse(HttpStatusCode.OK, "0"),
                "/idlespan" => TextResponse(HttpStatusCode.OK, "3600"),
                _ => throw new InvalidOperationException($"Unexpected proxy probe route: {path}"),
            };
            return Task.FromResult(response);
        });
        using HttpClient client = new(handler, disposeHandler: false);
        ComputeAddress address = ComputeAddress.Validated(s_endpoint, client: Some(client)).ThrowIfFail();

        ComputeCapabilities caps = (await Expect.RunSafeAsync(
            ComputeSession.Use(address, clock, static session => session.Probe(ComputeProbe.ProxyOnly)))).ThrowIfFail();

        Assert.True(caps.Proxy.Healthy);
        Assert.False(caps.Proxy.KeyValidated);
        Assert.Equal(0, caps.Proxy.ActiveChildren);
        Assert.Equal(Some(NodaTime.Duration.FromSeconds(3600d)), caps.Proxy.IdleSpan);
        Assert.True(caps.Proxy.CompressionAdvertised);
        Assert.True(caps.Version.IsNone);
        Assert.True(caps.Features.HasFlag(ComputeFeatures.ProxyHealth | ComputeFeatures.GzipCompression));
        Assert.False(caps.Features.HasFlag(ComputeFeatures.KeyValidated));
        Assert.DoesNotContain(handler.Requests, static recorded => string.Equals(recorded.Path, "/version", StringComparison.Ordinal));
    }

    [Fact]
    public async Task FullNegotiationHandlesNullGitShaProbesMcpAndAccumulatesAllUnmetRequirements() {
        FakeTimeProvider clock = new();
        using StubHandler handler = new(static (request, _) => {
            string path = request.RequestUri?.AbsolutePath ?? "";
            HttpResponseMessage response = (request.Method.Method, path) switch {
                ("GET", "/healthcheck") => TextResponse(HttpStatusCode.OK, "healthy", acceptEncodingGzip: true),
                ("GET", "/validate") => TextResponse(HttpStatusCode.OK, "valid"),
                ("GET", "/activechildren") => TextResponse(HttpStatusCode.OK, "1"),
                ("GET", "/idlespan") => TextResponse(HttpStatusCode.OK, "1800"),
                ("GET", "/version") => JsonResponse(HttpStatusCode.OK, "{\"rhino\":\"9.4.26352.2002\",\"compute\":\"9.0.2.0\",\"git_sha\":null}"),
                ("GET", "/servertime") => JsonResponse(HttpStatusCode.OK, "\"2026-12-18T12:00:00Z\""),
                ("GET", "/plugins/rhino/installed") => JsonResponse(HttpStatusCode.OK, "{\"Hops\":\"9.0.2\"}"),
                ("GET", "/plugins/gh/installed") => JsonResponse(HttpStatusCode.OK, "{\"Kangaroo2\":\"2.5.0\"}"),
                ("GET", "/script/languages") => JsonResponse(HttpStatusCode.OK, "{\"enabled\":false,\"disabledReason\":\"disabled\",\"runtime\":\"ready\",\"languages\":[{\"name\":\"python3\",\"started\":false}]}"),
                ("DELETE", "/mcp") => TextResponse(HttpStatusCode.BadRequest, "Missing Mcp-Session-Id"),
                _ => TextResponse(HttpStatusCode.NotFound, "not found"),
            };
            return Task.FromResult(response);
        });
        using HttpClient client = new(handler, disposeHandler: false);
        ComputeAddress address = ComputeAddress.Validated(s_endpoint, apiKey: Some("secret-key"), client: Some(client)).ThrowIfFail();

        ComputeCapabilities caps = (await Expect.RunSafeAsync(
            ComputeSession.Use(address, clock, static session => session.Probe(ComputeProbe.All)))).ThrowIfFail();

        Assert.Equal(new Version(9, 4, 26352, 2002), caps.Version.IfNone(() => throw new InvalidOperationException()).Rhino);
        Assert.True(caps.Version.IfNone(() => throw new InvalidOperationException()).GitSha.IsNone);
        Assert.Equal(Some(true), caps.McpEnabled);
        Assert.True(caps.Features.HasFlag(ComputeFeatures.Mcp | ComputeFeatures.Geometry | ComputeFeatures.Grasshopper | ComputeFeatures.NativeGrasshopperArchive));
        Assert.False(caps.Features.HasFlag(ComputeFeatures.Scripting));
        Assert.All(handler.Requests, static recorded => Assert.Equal(Some("secret-key"), recorded.ApiKey));

        ComputeRequirements unmet = new() {
            MinimumRhinoVersion = Some(new Version(10, 0)),
            RequiredFeatures = ComputeFeatures.ProxyHealth | ComputeFeatures.Scripting,
            RequiredLanguages = [ScriptLanguage.Python3],
            RequiredRhinoPlugIns = ["MissingRhinoPlugIn"],
            RequiredGrasshopperPlugIns = ["MissingGhPlugIn"],
        };
        Error failure = caps.Supports(unmet).RequireFailure();
        Seq<Fault<RhinoReason>> faults = failure.Failures<Fault<RhinoReason>>();
        Assert.Equal(5, faults.Count);
        Assert.Contains(faults, static fault => fault.Reason == Some(RhinoReason.Unsupported));
        Assert.Contains(faults, static fault => fault.Reason == Some(RhinoReason.Mismatched));
        Assert.Contains(faults, static fault => fault.Reason == Some(RhinoReason.Missing));
    }

    // --- [GEOMETRY]

    [Fact]
    public async Task GeometryCallsSupportProjectionAvoidSingleItemBatchBugHandleGzipAndRejectEmpty200() {
        FakeTimeProvider clock = new();
        using StubHandler handler = new(static async (request, token) => {
            string pathAndQuery = request.RequestUri?.PathAndQuery ?? "";
            if (pathAndQuery.StartsWith("/empty/route", StringComparison.Ordinal))
                return TextResponse(HttpStatusCode.OK, "");

            if (pathAndQuery.StartsWith("/compressed/echo", StringComparison.Ordinal)) {
                Assert.NotNull(request.Content);
                Assert.Contains("gzip", request.Content.Headers.ContentEncoding);
                byte[] raw = await request.Content.ReadAsByteArrayAsync(token);
                using MemoryStream input = new(raw);
                GZipStream gunzip = new(input, CompressionMode.Decompress, leaveOpen: true);
                await using (gunzip.ConfigureAwait(false)) {
                    using MemoryStream plain = new();
                    await gunzip.CopyToAsync(plain, token);
                    JsonElement echoed = JsonElement.Parse(plain.ToArray().AsSpan());
                    Assert.Equal(1, echoed.GetArrayLength());
                }

                byte[] replyBytes = Encoding.UTF8.GetBytes("{\"ok\":true}");
                using MemoryStream gzOut = new();
                GZipStream gz = new(gzOut, CompressionLevel.Optimal, leaveOpen: true);
                await using (gz.ConfigureAwait(false))
                    await gz.WriteAsync(replyBytes, token);
                HttpResponseMessage gzResponse = new(HttpStatusCode.OK) { Content = new ByteArrayContent(gzOut.ToArray()) };
                gzResponse.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
                gzResponse.Content.Headers.ContentEncoding.Add("gzip");
                return gzResponse;
            }

            return pathAndQuery.Contains("multiple=true", StringComparison.Ordinal)
                ? JsonResponse(HttpStatusCode.OK, "[10, 20]")
                : JsonResponse(HttpStatusCode.OK, "{\"X\":1,\"Z\":3}");
        });
        using HttpClient client = new(handler, disposeHandler: false);
        ComputeAddress address = ComputeAddress.Validated(s_endpoint, client: Some(client), compressRequests: true).ThrowIfFail();

        ReturnProjection projection = ReturnProjection.From("Point3d", "X", "Z").ThrowIfFail();
        GeometryCall singleCall = GeometryCall.From("/rhino/geometry/point3d/add", [ComputeJson.Element(new Point3d(1, 2, 3)).ThrowIfFail()], projection: Some(projection)).ThrowIfFail();
        GeometryBatch oneItemBatch = GeometryBatch.From("rhino/geometry/curve/getlength", [[ComputeJson.Element(1).ThrowIfFail()]]).ThrowIfFail();
        GeometryBatch twoItemBatch = GeometryBatch.From("rhino/geometry/curve/getlength", [[ComputeJson.Element(1).ThrowIfFail()], [ComputeJson.Element(2).ThrowIfFail()]]).ThrowIfFail();
        GeometryCall emptyCall = GeometryCall.From("empty/route", []).ThrowIfFail();
        GeometryCall largeCall = GeometryCall.From("compressed/echo", [ComputeJson.Element(new string('z', 2048)).ThrowIfFail()]).ThrowIfFail();

        _ = (await Expect.RunSafeAsync(ComputeSession.Use(address, clock, session =>
            from single in session.InvokeGeometry(singleCall)
            from singleBatch in session.InvokeGeometryBatch(oneItemBatch)
            from multiBatch in session.InvokeGeometryBatch(twoItemBatch)
            from compressedReply in session.InvokeGeometry(largeCall)
            from emptyFault in IO.liftAsync(() => Expect.FailReasonAsync(session.InvokeGeometry(emptyCall), RhinoReason.Unfinished))
            select IO.lift(() => {
                Assert.Equal(1, single.GetProperty("X").GetInt32());
                Assert.Single(singleBatch);
                Assert.Equal(2, multiBatch.Count);
                Assert.Equal(20, multiBatch[1].GetInt32());
                Assert.True(compressedReply.GetProperty("ok").GetBoolean());
                return unit;
            })).Bind(static inner => inner))).ThrowIfFail();

        Seq<string> queries = toSeq(handler.Requests.Select(static r => r.PathAndQuery)).Strict();
        Assert.Contains("/rhino/geometry/point3d/add?return.Point3d=X%2CZ", queries);
        Assert.Contains("/rhino/geometry/curve/getlength", queries);
        Assert.Contains("/rhino/geometry/curve/getlength?multiple=true", queries);
    }

    // --- [GRASSHOPPER]

    [Fact]
    public async Task GrasshopperSolveValidatesContractConvertsDegreesFallsBackOnCacheMissAndPreservesNativeArchive() {
        FakeTimeProvider clock = new();
        byte[] nativePayload = Encoding.UTF8.GetBytes("GH_ARCHIVE_NATIVE_BYTES");
        using MemoryStream compressedStream = new();
        using (DeflateStream deflate = new(compressedStream, CompressionLevel.Optimal, leaveOpen: true))
            deflate.Write(nativePayload.AsSpan());
        string nativeBase64 = Convert.ToBase64String(compressedStream.ToArray());
        int solveAttempts = 0;

        using StubHandler handler = new(async (request, token) => {
            string path = request.RequestUri?.AbsolutePath ?? "";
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
                return TextResponse(HttpStatusCode.NotFound, "cache miss");
            }

            Assert.Equal(JsonValueKind.Null, payload.GetProperty("pointer").ValueKind);
            Assert.False(string.IsNullOrEmpty(payload.GetProperty("algo").GetString()));
            Assert.Equal(1.5d, payload.GetProperty("angletolerance").GetDouble(), precision: 9);
            Assert.Equal("Meters", payload.GetProperty("modelunits").GetString());
            Assert.Equal(1, payload.GetProperty("dataformat").GetInt32());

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
        using HttpClient client = new(handler, disposeHandler: false);
        ComputeAddress address = ComputeAddress.Validated(s_endpoint, client: Some(client)).ThrowIfFail();
        SolveContext context = SolveContext.From(LengthUnit.Meters, s_tolerances, dataVersion: 8, dataFormat: GrasshopperDataFormat.Grasshopper).ThrowIfFail();
        byte[] definitionBytes = Encoding.UTF8.GetBytes("<ghx/>");
        RequestIdentity identity = RequestIdentity.Create(clock);

        DefinitionSolveResult solved = (await Expect.RunSafeAsync(ComputeSession.Use(address, clock, session =>
            from contract in session.InspectDefinition(new DefinitionSource.Inline(definitionBytes, Some("panel.ghx")), Some(identity))
            from rejectedUnknown in IO.lift(() => {
                Error bad = contract.ValidateInputs(Map(("bogus", GrasshopperTree<GrasshopperItem>.Empty))).RequireFailure();
                Seq<Fault<RhinoReason>> faults = bad.Failures<Fault<RhinoReason>>();
                Assert.Contains(faults, static fault => fault.Reason == Some(RhinoReason.Unknown));
                Assert.Contains(faults, static fault => fault.Reason == Some(RhinoReason.Missing));
                return unit;
            })
            from encodedWidth in IO.lift(GrasshopperCodecs.EncodeTree(GrasshopperTree<double>.OfItem(4.5d), GrasshopperCodecs.Number))
            from result in session.SolveDefinition(new DefinitionSolveRequest(
                new DefinitionSource.Cached(contract.CacheKey.IfNone(""), definitionBytes, Some("panel.ghx")),
                context,
                Map(("width", encodedWidth))) {
                Contract = Some(contract),
                Identity = Some(identity),
            })
            select result))).ThrowIfFail();

        Assert.Equal(2, solveAttempts);
        Assert.Equal(UnitSystem.Meters, solved.RequestedContext.Units);
        Assert.Equal(Some(UnitSystem.Millimeters), solved.ReportedUnits);
        Assert.Equal(GrasshopperDataFormat.Resthopper, solved.ReportedFormat);
        Assert.Equal(nativePayload, solved.NativeArchive.IfNone(() => throw new InvalidOperationException()).Inflate().ThrowIfFail().ToArray());
        Assert.Equal(Some(NodaTime.Duration.FromMilliseconds(48d)), solved.Timings.Bind(static t => t.Solve));

        GrasshopperTree<Point3d> points = solved.Output("pts", GrasshopperCodecs.Point).ThrowIfFail();
        Assert.True(points.Branch(GrasshopperPath.From(0, 0).ThrowIfFail()).Exists(static b => b.IsEmpty));
        Assert.True(points.Item(GrasshopperPath.From(0, 1).ThrowIfFail(), 0).IsNone);
        Assert.Equal(Some(new Point3d(10d, 20d, 30d)), points.Item(GrasshopperPath.From(0, 1).ThrowIfFail(), 1));

        Seq<RecordedRequest> solveRequests = toSeq(handler.Requests.Where(static r => r.Path is "/grasshopper")).Strict();
        Assert.Equal(2, solveRequests.Count);
        Assert.Equal(solveRequests[0].Metadata, solveRequests[1].Metadata);
    }

    [Fact]
    public async Task GrasshopperSolveSurfacesComponentErrorsOnBothHttp200AndHttp500() {
        FakeTimeProvider clock = new();
        int step = 0;
        using StubHandler handler = new((_, _) => {
            int current = Interlocked.Increment(ref step);
            return Task.FromResult(JsonResponse(
                current is 1 ? HttpStatusCode.OK : HttpStatusCode.InternalServerError,
                "{\"errors\":[\"component failed\"],\"warnings\":[],\"values\":[]}"));
        });
        using HttpClient client = new(handler, disposeHandler: false);
        ComputeAddress address = ComputeAddress.Validated(s_endpoint, client: Some(client)).ThrowIfFail();
        SolveContext context = SolveContext.From(UnitSystem.Millimeters, s_tolerances).ThrowIfFail();
        DefinitionSolveRequest request = new(new DefinitionSource.Inline([1, 2, 3]), context, []);

        _ = (await Expect.RunSafeAsync(ComputeSession.Use(address, clock, session =>
            from first in session.SolveDefinition(request)
            from checkedFirst in IO.lift(() => {
                _ = Expect.FailedReason(first.Succeeded, RhinoReason.Raised);
                return unit;
            })
            from checkedSecond in IO.liftAsync(() => Expect.FailReasonAsync(session.SolveDefinition(request), RhinoReason.Raised))
            select unit))).ThrowIfFail();
    }

    // --- [SCRIPTING_AND_POOL]

    [Fact]
    public async Task ScriptingMapsSuccessDisabledAndScriptErrorsAndPoolValidatesPorts() {
        FakeTimeProvider clock = new();
        using StubHandler handler = new(static async (request, token) => {
            string pathAndQuery = request.RequestUri?.PathAndQuery ?? "";
            if (pathAndQuery is "/script/python3") {
                Assert.NotNull(request.Content);
                string body = await request.Content.ReadAsStringAsync(token);
                if (body.Contains("raise", StringComparison.Ordinal))
                    return JsonResponse(HttpStatusCode.BadRequest, "{\"error\":\"ScriptError\",\"type\":\"ValueError\",\"message\":\"bad input\",\"traceback\":\"line 1\",\"stdout\":\"o\",\"stderr\":\"e\"}");
                if (body.Contains("disabled", StringComparison.Ordinal))
                    return JsonResponse(HttpStatusCode.Forbidden, "{\"error\":\"ScriptingDisabled\",\"message\":\"disabled\"}");

                return JsonResponse(HttpStatusCode.OK, "{\"outputs\":{\"area\":12.5},\"stdout\":\"ok\",\"stderr\":\"\",\"elapsedMs\":14.2}");
            }

            return pathAndQuery switch {
                "/launch-child?port=6005" => TextResponse(HttpStatusCode.Conflict, "port taken"),
                "/launch-child?port=6006" => JsonResponse(HttpStatusCode.OK, "{\"spawned\":[6006],\"active\":1}"),
                "/recycle-children" => JsonResponse(HttpStatusCode.OK, "{\"shutdown\":[6006],\"spawned\":[6007],\"active\":1}"),
                "/cache/purge" => JsonResponse(HttpStatusCode.OK, "{\"purged\":9}"),
                _ => TextResponse(HttpStatusCode.NotFound, "missing"),
            };
        });
        using HttpClient client = new(handler, disposeHandler: false);
        ComputeAddress address = ComputeAddress.Validated(s_endpoint, client: Some(client)).ThrowIfFail();

        _ = (await Expect.RunSafeAsync(ComputeSession.Use(address, clock, session =>
            from ok in session.EvaluateScript(ScriptEvaluationRequest.From(ScriptLanguage.Python3, "area = 12.5", outputs: ["area"]).ThrowIfFail())
            from verifiedOk in IO.lift(() => {
                Assert.Equal(12.5d, ok.Output<double>("area").ThrowIfFail());
                Assert.Equal("ok", ok.Stdout);
                Assert.Equal(NodaTime.Duration.FromMilliseconds(14.2d), ok.Elapsed);
                return unit;
            })
            from disabled in IO.liftAsync(() => Expect.FailReasonAsync(
                session.EvaluateScript(ScriptEvaluationRequest.From(ScriptLanguage.Python3, "disabled").ThrowIfFail()),
                RhinoReason.Unsupported))
            from scriptFail in IO.liftAsync(() => Expect.FailReasonAsync(
                session.EvaluateScript(ScriptEvaluationRequest.From(ScriptLanguage.Python3, "raise ValueError()").ThrowIfFail()),
                RhinoReason.Raised))
            from verifiedFail in IO.lift(() => {
                ScriptFailure detail = Assert.IsType<ScriptFailure>(scriptFail.Subject);
                Assert.Equal("ValueError", detail.ErrorType);
                Assert.Equal(Some("line 1"), detail.Traceback);
                return unit;
            })
            from badPort in IO.liftAsync(() => Expect.FailReasonAsync(session.LaunchChild(Some(80)), RhinoReason.OutOfRange))
            from conflictPort in IO.liftAsync(() => Expect.FailReasonAsync(session.LaunchChild(Some(6005)), RhinoReason.Taken))
            from launchedPort in session.LaunchChild(Some(6006))
            from recycled in session.RecycleChildren()
            from purged in session.PurgeCache()
            select IO.lift(() => {
                Assert.Equal(6006, launchedPort);
                Assert.Equal([6006], recycled.Shutdown);
                Assert.Equal([6007], recycled.Spawned);
                Assert.Equal(9L, purged);
                return unit;
            })).Bind(static inner => inner))).ThrowIfFail();
    }

    // --- [CANCELLATION_AND_LIFECYCLE]

    [Fact]
    public async Task CallerCancellationTimeProviderDeadlineAndCloseDrainBehaveDeterministically() {
        FakeTimeProvider clock = new();
        TaskCompletionSource<Unit> entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        using StubHandler handler = new(async (request, token) => {
            string path = request.RequestUri?.AbsolutePath ?? "";
            _ = entered.TrySetResult(unit);
            if (path is "/hang") {
                await Task.Delay(Timeout.InfiniteTimeSpan, token);
                return TextResponse(HttpStatusCode.OK, "never");
            }

            return TextResponse(HttpStatusCode.OK, "healthy");
        });
        using HttpClient borrowed = new(handler, disposeHandler: false);
        ComputeAddress address = ComputeAddress.Validated(s_endpoint, client: Some(borrowed)).ThrowIfFail();
        await using ComputeSession session = (await Expect.RunSafeAsync(ComputeSession.Open(address, clock))).ThrowIfFail();

        using (CancellationTokenSource callerCancel = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken)) {
            using EnvIO scope = EnvIO.New(token: callerCancel.Token);
            Task<Fin<JsonElement>> pending = session.InvokeGeometry(GeometryCall.From("hang", []).ThrowIfFail()).RunSafeAsync(scope).AsTask();
            _ = await entered.Task;
            await callerCancel.CancelAsync();
            Error cancelError = (await pending).RequireFailure();
            Assert.True(Errors.Cancelled.Is(cancelError));
        }

        entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        RequestIdentity shortTimeout = RequestIdentity.From(Guid.CreateVersion7(clock.GetUtcNow()), timeout: Some(NodaTime.Duration.FromSeconds(2))).ThrowIfFail();
        Task<Fin<JsonElement>> timedCall = Expect.RunSafeAsync(session.InvokeGeometry(GeometryCall.From("hang", [], identity: Some(shortTimeout)).ThrowIfFail()));
        _ = await entered.Task;
        clock.Advance(TimeSpan.FromSeconds(3));
        Error timeoutError = (await timedCall).RequireFailure();
        Assert.True(Errors.TimedOut.Is(timeoutError));

        entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Task<Fin<JsonElement>> inFlight = Expect.RunSafeAsync(session.InvokeGeometry(GeometryCall.From("hang", []).ThrowIfFail()));
        _ = await entered.Task;
        Task<Fin<Unit>> close1 = Expect.RunSafeAsync(session.Close);
        Task<Fin<Unit>> close2 = Expect.RunSafeAsync(session.Close);
        _ = (await close1).ThrowIfFail();
        _ = (await close2).ThrowIfFail();
        _ = Expect.FailedReason(await inFlight, RhinoReason.Unavailable);
        Assert.True(session.IsClosed);
        _ = await Expect.FailReasonAsync(session.Health(), RhinoReason.Unavailable);

        using HttpResponseMessage afterClose = await borrowed.GetAsync(new Uri(s_endpoint, "healthcheck"), TestContext.Current.CancellationToken);
        Assert.Equal(HttpStatusCode.OK, afterClose.StatusCode);
    }

    // --- [MCP_SESSIONS]

    [Fact]
    public async Task RemoteDocumentSessionForwardsHeadersHandlesRecycleClosesOnceAndCascadesOnParentClose() {
        FakeTimeProvider clock = new();
        int nextId = 0;
        ConcurrentDictionary<string, int> deleteCounts = new(StringComparer.Ordinal);
        bool expireFirst = false;

        using StubHandler handler = new((request, _) => {
            string? sessionId = request.Headers.TryGetValues("Mcp-Session-Id", out IEnumerable<string>? values) ? values.FirstOrDefault() : null;
            if (request.Method == HttpMethod.Delete && sessionId is { Length: > 0 }) {
                _ = deleteCounts.AddOrUpdate(sessionId, 1, static (_, count) => count + 1);
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, $"{{\"closed\":\"{sessionId}\"}}"));
            }

            if (sessionId is null) {
                string created = string.Create(CultureInfo.InvariantCulture, $"sess-{Interlocked.Increment(ref nextId)}");
                HttpResponseMessage init = JsonResponse(HttpStatusCode.OK, "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{\"protocolVersion\":\"2025-03-26\"}}");
                init.Headers.TryAddWithoutValidation("Mcp-Session-Id", created);
                return Task.FromResult(init);
            }

            if (expireFirst && string.Equals(sessionId, "sess-1", StringComparison.Ordinal))
                return Task.FromResult(TextResponse(HttpStatusCode.NotFound, "session expired"));

            return Task.FromResult(JsonResponse(HttpStatusCode.OK, "{\"jsonrpc\":\"2.0\",\"id\":\"2\",\"result\":{\"tools\":[\"create_box\"]}}"));
        });
        using HttpClient client = new(handler, disposeHandler: false);
        ComputeAddress address = ComputeAddress.Validated(s_endpoint, client: Some(client)).ThrowIfFail();
        JsonElement initParams = JsonElement.Parse("{\"protocolVersion\":\"2025-03-26\"}");
        RequestIdentity identity = RequestIdentity.Create(clock);

        await using ComputeSession compute = (await Expect.RunSafeAsync(ComputeSession.Open(address, clock))).ThrowIfFail();
        await using RemoteDocumentSession first = (await Expect.RunSafeAsync(compute.OpenDocumentSession(initParams, Some(identity)))).ThrowIfFail();
        Assert.Equal("sess-1", first.SessionId);

        JsonElement tools = (await Expect.RunSafeAsync(first.ListTools(Some(identity)))).ThrowIfFail();
        Assert.Equal("create_box", tools.GetProperty("tools")[0].GetString());

        expireFirst = true;
        _ = await Expect.FailReasonAsync(first.CallTool("create_box"), RhinoReason.Unavailable);
        Assert.True(first.IsClosed);
        int countAfterExpiry = handler.Requests.Count;
        _ = await Expect.FailReasonAsync(first.ListTools(), RhinoReason.Unavailable);
        Assert.Equal(countAfterExpiry, handler.Requests.Count);

        await using RemoteDocumentSession second = (await Expect.RunSafeAsync(compute.OpenDocumentSession(initParams))).ThrowIfFail();
        _ = (await Expect.RunSafeAsync(second.Close)).ThrowIfFail();
        _ = (await Expect.RunSafeAsync(second.Close)).ThrowIfFail();
        Assert.Equal(1, deleteCounts["sess-2"]);

        _ = await Expect.FailReasonAsync(
            compute.UseDocumentSession<Unit>(initParams, static _ => IO.fail<Unit>(Fault.Of(RhinoReason.Failed, "boom"))),
            RhinoReason.Failed);
        Assert.Equal(1, deleteCounts["sess-3"]);

        await using RemoteDocumentSession cascaded = (await Expect.RunSafeAsync(compute.OpenDocumentSession(initParams))).ThrowIfFail();
        _ = (await Expect.RunSafeAsync(compute.Close)).ThrowIfFail();
        Assert.Equal(1, deleteCounts[cascaded.SessionId]);
    }

    // --- [LOCAL_HOST]

    [Fact]
    public async Task HeadlessHostReturnsNoneOutsideRhinoAndRegistersValidatedCustomEndpoints() {
        Option<LocalHostInfo> local = (await Expect.RunSafeAsync(HeadlessHost.Current)).ThrowIfFail();
        Assert.True(local.IsNone);

        _ = await Expect.FailReasonAsync(HeadlessHost.RegisterEndpoint("http://bad", typeof(ComputeSessionTests)), RhinoReason.Unqualified);
        _ = await Expect.FailReasonAsync(HeadlessHost.RegisterEndpoint("valid/prefix", typeof(IAsyncDisposable)), RhinoReason.Invalid);

        _ = (await Expect.RunSafeAsync(HeadlessHost.RegisterEndpoint("/custom/test_endpoint", typeof(ComputeSessionTests)))).ThrowIfFail();
        Seq<(string Prefix, Type Operations)> registered = (await Expect.RunSafeAsync(HeadlessHost.CustomEndpoints)).ThrowIfFail();
        Assert.Contains(registered, static row => row.Prefix is "custom/test_endpoint" && row.Operations == typeof(ComputeSessionTests));
    }

    // --- [STUBS]

    private static HttpResponseMessage TextResponse(HttpStatusCode status, string text, bool acceptEncodingGzip = false) {
        HttpResponseMessage response = new(status) { Content = new StringContent(text, Encoding.UTF8, "text/plain") };
        if (acceptEncodingGzip)
            response.Headers.TryAddWithoutValidation("Accept-Encoding", "gzip");
        return response;
    }

    private static HttpResponseMessage JsonResponse(HttpStatusCode status, string json)
        => new(status) { Content = new StringContent(json, Encoding.UTF8, "application/json") };
}

file sealed record RecordedRequest(string Method, string Path, string PathAndQuery, Option<string> ApiKey, Option<string> Metadata, Option<string> McpSessionId);

file sealed class StubHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> respond) : HttpMessageHandler {
    private readonly ConcurrentQueue<RecordedRequest> _requests = new();

    public IReadOnlyCollection<RecordedRequest> Requests => _requests;

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
        _requests.Enqueue(new RecordedRequest(
            request.Method.Method,
            request.RequestUri?.AbsolutePath ?? "",
            request.RequestUri?.PathAndQuery ?? "",
            Header(request, "RhinoComputeKey"),
            Header(request, "Rhino-Compute-Metadata"),
            Header(request, "Mcp-Session-Id")));
        return respond(request, cancellationToken);
    }

    private static Option<string> Header(HttpRequestMessage request, string name)
        => request.Headers.TryGetValues(name, out IEnumerable<string>? values) ? Optional(values.FirstOrDefault()) : None;
}
