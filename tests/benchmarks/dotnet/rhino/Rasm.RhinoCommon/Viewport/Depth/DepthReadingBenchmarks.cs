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

// --- [FIXTURES] ------------------------------------------------------------------------

public enum DepthRegion {
    Tile = 0,
    Frame = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Viewport", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class DepthReadingBenchmarks {
    private sealed record ExpectedDepth(Option<Rectangle> Crop, Rectangle Area, int HitX, int HitY, double Depth, ulong Digest) {
        public Unit Check(ReadOnlyMemory2D<double> image, Rectangle area) {
            DigestValidator.RequireEqual(nameof(DepthReading.Area), Area, area);
            DigestValidator.RequireEqual(nameof(Read), Area.Size, new Size(image.Width, image.Height));
            DigestValidator.RequireEqual(nameof(Read), Depth, image.Span[HitY, HitX]);
            DigestValidator.RequireEqual(nameof(Read), Digest, DigestValidator.HashSpan(Pixels(image).Span));
            return unit;
        }
    }

    private RhinoBenchHost.Scope? _scope;
    private IO<ReadOnlyMemory2D<double>>? _read;
    private IO<Unit>? _verify;

    [ParamsAllValues]
    public DepthRegion Region { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => ((_read, _verify), _scope) = RhinoBenchHost.OpenSession(
            DisplayBenchHarness.InDocument(document => IO.lift(environment =>
                    DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: 512, MeshResolution: 96), environment.Token))
                .Bind(scene => DisplayBenchHarness.InViewport(document, nameof(DepthReadingBenchmarks), new Size(1_920, 1_080), view => Prepared(document, view),
                    DisplayModeDescription.ShadedId, Some(scene.Bounds)))),
            cancellationToken: Cancellation);

    [Benchmark]
    public ReadOnlyMemory2D<double> Read() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, _verify);

    private IO<(IO<ReadOnlyMemory2D<double>> Read, IO<Unit> Verify)> Prepared(RhinoDoc document, RhinoView view)
        => from warmed in DisplayBenchHarness.WarmUp(view)
           let source = new DepthSource.Drawn(new ViewportTarget.Serial(view.RuntimeSerialNumber))
           from pixels in IO.lift(() => view.DisplayPipeline.FrameSize).OnMainThread
           from expected in DepthReading.Read(document, source, reading => reading.Depths.Map(depths => Expected(depths, pixels, reading.Area)))
           let request = source with { Region = expected.Crop }
           let read = DepthReading.Read(document, request, static reading => reading.Depths)
           let verify = DepthReading.Read(document, request, reading => reading.Depths.Map(depths => expected.Check(depths, reading.Area)))
           from checkedRead in verify
           select (read, DisplayBenchHarness.Audited(document, nameof(Read), verify));

    private ExpectedDepth Expected(ReadOnlyMemory2D<double> frame, Size pixels, Rectangle area) {
        DigestValidator.RequireEqual(nameof(DepthReading.Area), new Rectangle(default, pixels), area);
        DigestValidator.RequireEqual(nameof(Read), pixels, new Size(frame.Width, frame.Height));
        ReadOnlyMemory<double> samples = Pixels(frame);
        int hit = Enumerable.Range(0, samples.Length).FirstOrDefault(index => samples.Span[index] is >= 0d and < 1d, -1);
        _ = hit >= 0 ? unit : throw new InvalidDataException("The viewport contains no finite scene depths.");
        int x = hit % frame.Width;
        int y = hit / frame.Width;
        Option<Rectangle> crop = Region switch {
            DepthRegion.Tile => Tile(pixels, x, y),
            DepthRegion.Frame => None,
        };
        Rectangle requested = crop.IfNone(area);
        ulong digest = crop.Map(region => {
            double[] slice = GC.AllocateUninitializedArray<double>(checked(region.Width * region.Height));
            frame.Span.Slice(region.Y, region.X, region.Height, region.Width).CopyTo(slice);
            return DigestValidator.HashSpan(slice);
        }).IfNone(() => DigestValidator.HashSpan(samples.Span));
        return new ExpectedDepth(crop, requested, x - requested.X, y - requested.Y, samples.Span[hit], digest);
    }

    private static Rectangle Tile(Size frame, int x, int y) {
        const int Side = 64;
        return frame is { Width: >= Side, Height: >= Side }
            ? new Rectangle(int.Clamp(x - Side / 2, 0, frame.Width - Side), int.Clamp(y - Side / 2, 0, frame.Height - Side), Side, Side)
            : throw new InvalidDataException($"Depth frame {frame} cannot fit a {Side} × {Side} tile.");
    }

    private static ReadOnlyMemory<double> Pixels(ReadOnlyMemory2D<double> image)
        => image.TryGetMemory(out ReadOnlyMemory<double> samples)
            ? samples
            : throw new InvalidDataException("The depth image is not contiguous.");
}
