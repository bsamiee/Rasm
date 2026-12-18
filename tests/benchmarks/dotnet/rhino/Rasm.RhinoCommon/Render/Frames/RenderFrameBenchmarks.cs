using System.Drawing;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using CommunityToolkit.HighPerformance;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;
using Rhino.Render;

namespace Rasm.RhinoCommon.Benchmarks.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FrameRegion {
    Tile = 0,
    Frame = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Render", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class RenderFrameBenchmarks {
    private EnvIO? _documentScope;
    private EnvIO? _frameScope;
    private RhinoDoc? _document;
    private IO<Memory2D<float>>? _read;
    private Rectangle _area;
    private float[] _expected = [];

    [Params(1_920, 3_840)]
    public int Width { get; init; }

    [ParamsAllValues]
    public FrameRegion Region { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (RhinoDoc document, _documentScope) = RhinoBenchHost.OpenSession(
            RhinoBenchHost.Native >> Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Interface), RhinoProcess.Closed));
        _document = document;
        try {
            Size pixels = new(Width, Width * 9 / 16);
            RhinoView view = DisplayBenchHarness.OpenViewport(
                document, new ViewportSpec(nameof(RenderFrameBenchmarks), new Size(1_280, 720), ViewportDisplayMode.Shaded), BoundingBox.Empty);
            uint serial = RhinoBenchHost.OnMainThread(() => view.RuntimeSerialNumber);
            ReadOnlyMemory2D<float> written = new DeterministicLcg(DeterministicLcg.DefaultSeed)
                .Generate(checked(pixels.Width * pixels.Height * 4), static (rng, _) => rng.NextSingle()).Items.AsMemory().AsMemory2D(pixels.Height, pixels.Width * 4);
            Option<Rectangle> region = Region switch {
                FrameRegion.Tile => new Rectangle(pixels.Width / 4, pixels.Height / 4, 256, 256),
                FrameRegion.Frame => None,
            };
            _area = region.IfNone(new Rectangle(default, pixels));
            _expected = new float[checked(_area.Width * _area.Height * 4)];
            written.Span.Slice(_area.Y, _area.X * 4, _area.Height, _area.Width * 4).CopyTo(_expected);
            (RenderFrame frame, _frameScope) = RhinoBenchHost.OpenSession(
                from camera in new CameraSource.Port(new ViewportTarget.Serial(serial)).Read(document)
                from sized in IO.lift(camera.Sized(pixels))
                from created in RenderFrame.Create(document, sized)
                from painted in created.Write(RenderWindow.StandardChannels.RGBA, new Rectangle(default, pixels), written)
                select created);
            _read = frame.Read(RenderWindow.StandardChannels.RGBA, region);
            Validate();
        } catch {
            CloseScopes();
            throw;
        }
    }

    [Benchmark]
    public Memory2D<float> Read() => RhinoBenchHost.Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
            _ = DisplayBenchHarness.RequireCleanAudit(DigestValidator.Required(_document), nameof(Read));
        } finally {
            CloseScopes();
        }
    }

    private void Validate() {
        Memory2D<float> read = Read();
        DigestValidator.Require(nameof(Read), read.Width == _area.Width * 4 && read.Height == _area.Height
            && read.TryGetMemory(out Memory<float> samples) && samples.Span.SequenceEqual(_expected));
    }

    private void CloseScopes() {
        _ = Optional(Interlocked.Exchange(ref _frameScope, value: null)).Map(static frame => RhinoBenchHost.OnMainThread(frame.Dispose));
        _ = Optional(Interlocked.Exchange(ref _documentScope, value: null)).Map(static document => RhinoBenchHost.OnMainThread(document.Dispose));
    }
}
