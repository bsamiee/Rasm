using System.Drawing;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using CommunityToolkit.HighPerformance;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Depth;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Benchmarks.Viewport.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DepthRegion {
    Pointer = 0,
    Tile = 1,
    Frame = 2,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Viewport", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class DepthReadingBenchmarks {
    private EnvIO? _scope;
    private RhinoDoc? _document;
    private IO<ReadOnlyMemory2D<double>>? _read;
    private Size _extent;
    private (int X, int Y, double Depth) _hit;
    private ulong _expected;

    [ParamsAllValues]
    public DepthRegion Region { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (RhinoDoc document, _scope) = RhinoBenchHost.OpenSession(
            RhinoBenchHost.Native >> Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Interface), RhinoProcess.Closed));
        _document = document;
        try {
            SceneSummary scene = RhinoBenchHost.OnMainThread(() => DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: 512, MeshResolution: 96)));
            RhinoView view = DisplayBenchHarness.OpenViewport(
                document, new ViewportSpec(nameof(DepthReadingBenchmarks), new Size(1_920, 1_080), ViewportDisplayMode.Shaded), scene.Bounds);
            _ = DisplayBenchHarness.WarmUp(view);
            DepthSource.Drawn source = RhinoBenchHost.OnMainThread(() => new DepthSource.Drawn(new ViewportTarget.Serial(view.RuntimeSerialNumber)));
            ReadOnlyMemory2D<double> frame = RhinoBenchHost.Run(DepthReading.Read(document, source, static reading => reading.Depths));
            _extent = Region switch {
                DepthRegion.Pointer => new Size(1, 1),
                DepthRegion.Tile => new Size(64, 64),
                DepthRegion.Frame => new Size(frame.Width, frame.Height),
            };
            DigestValidator.Require(nameof(Read), frame.TryGetMemory(out ReadOnlyMemory<double> pixels));
            int hit = Enumerable.Range(0, pixels.Length).First(index => pixels.Span[index] is >= 0d and < 1d);
            (int x, int y) = (hit % frame.Width, hit / frame.Width);
            Rectangle area = new(int.Clamp(x - _extent.Width / 2, 0, frame.Width - _extent.Width),
                int.Clamp(y - _extent.Height / 2, 0, frame.Height - _extent.Height), _extent.Width, _extent.Height);
            _hit = (x - area.X, y - area.Y, pixels.Span[hit]);
            double[] slice = new double[checked(area.Width * area.Height)];
            frame.Span.Slice(area.Y, area.X, area.Height, area.Width).CopyTo(slice);
            _expected = DigestValidator.RequireNonZeroDigest(nameof(Read), DigestValidator.HashSpan<double>(slice));
            _read = DepthReading.Read(document, source with { Region = Some(area) }, static reading => reading.Depths);
            Validate();
        } catch {
            _ = Optional(Interlocked.Exchange(ref _scope, value: null)).Map(static scope => RhinoBenchHost.OnMainThread(scope.Dispose));
            throw;
        }
    }

    [Benchmark]
    public ReadOnlyMemory2D<double> Read() => RhinoBenchHost.Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
            _ = DisplayBenchHarness.RequireCleanAudit(DigestValidator.Required(_document), nameof(Read));
        } finally {
            _ = Optional(Interlocked.Exchange(ref _scope, value: null)).Map(static scope => RhinoBenchHost.OnMainThread(scope.Dispose));
        }
    }

    private void Validate() {
        ReadOnlyMemory2D<double> image = Read();
        DigestValidator.Require(nameof(Read), (image.Width, image.Height) == (_extent.Width, _extent.Height) && image.Span[_hit.Y, _hit.X] == _hit.Depth);
        DigestValidator.RequireEqual(nameof(Read), _expected, image.TryGetMemory(out ReadOnlyMemory<double> pixels)
            ? DigestValidator.HashSpan(pixels.Span)
            : throw new InvalidDataException("The depth image is not contiguous."));
    }
}
