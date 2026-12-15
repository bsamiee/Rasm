using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Depth;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Benchmarks.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ZBufferCase(string Name, ViewportDisplayMode Mode, int Samples) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Viewport", "Interface")]
public class ZBufferBenchmarks {
    private static readonly Size s_extent = new(1_920, 1_080);
    private static readonly Seq<Step<ZBufferCapture>> s_steps = [
        Step.Write<ZBufferCapture>(static capture => IO.lift(() => capture.ShowCurves(on: true))),
        Step.Write<ZBufferCapture>(static capture => IO.lift(() => capture.ShowIsocurves(on: false))),
        Step.Write<ZBufferCapture>(static capture => IO.lift(() => capture.ShowMeshWires(on: false))),
    ];
    private static readonly SceneSpec s_scene = new(LayerCount: 16, CurveCount: 250, SurfaceCount: 16, BrepCount: 40, MeshResolution: 120, BlockDefinitionCount: 8, InstancesPerBlock: 2, Seed: 351u);
    private RhinoDoc? _document;
    private RhinoView? _view;
    private Seq<System.Drawing.Point> _pixels = [];
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public ZBufferCase Case { get; init; } = Cases().First();

    public static IEnumerable<ZBufferCase> Cases()
        => from mode in Seq(ViewportDisplayMode.Wireframe, ViewportDisplayMode.Shaded, ViewportDisplayMode.Rendered)
           from samples in Seq(10, 1_000)
           select new ZBufferCase(string.Create(CultureInfo.InvariantCulture, $"{JsonNamingPolicy.KebabCaseLower.ConvertName(mode.ToString())}-{samples}"), mode, samples);

    [GlobalSetup]
    public void Prepare() {
        RhinoDoc document = RhinoBenchHost.OpenDocument();
        _document = document;
        SceneSummary summary = RhinoBenchHost.OnMainThread(() => DeterministicFixtures.PopulateScene(document, s_scene));
        RhinoView view = DisplayBenchHarness.OpenViewport(document, new ViewportSpec("RasmBenchZBuffer", s_extent, Case.Mode), summary.Bounds);
        _view = view;
        _ = DisplayBenchHarness.WarmUp(view, warmupFrames: 24);
        _pixels = toSeq(new DeterministicLcg(352u).Generate(Case.Samples, static (rng, _) => {
            (int x, DeterministicLcg s1) = rng.NextInt(0, s_extent.Width);
            (int y, DeterministicLcg s2) = s1.NextInt(0, s_extent.Height);
            return (new System.Drawing.Point(x, y), s2);
        }).Items);
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Digest(Capture()));
    }

    [Benchmark]
    public Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)> Capture()
        => RhinoBenchHost.Run(DepthReading.Read(
            ProceduralFixtures.Required(_document),
            new DepthSource.Captured(new ViewportTarget.Serial(ProceduralFixtures.Required(_view).RuntimeSerialNumber), s_steps),
            reading => reading.Samples(_pixels)).OnMainThread);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, Digest(Capture()));
            _ = DisplayBenchHarness.RequireCleanAudit(ProceduralFixtures.Required(_document), Case.Name);
        } finally {
            _ = Optional(_document).Map(RhinoBenchHost.CloseDocument);
        }
    }

    private ulong Digest(Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)> samples) {
        DigestValidator.Require(Case.Name, samples.Select(static sample => sample.Pixel).SequenceEqual(_pixels));
        return DigestValidator.HashSpan([.. samples.Map(static sample => sample.Depth)])
            ^ DigestValidator.HashSpan([.. samples.Map(static sample => sample.World)]);
    }
}
