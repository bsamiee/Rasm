using System.Drawing;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using CommunityToolkit.HighPerformance;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Depth;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Benchmarks.Viewport.Depth;

public enum DepthRegion {
    Tile = 0,
    Frame = 1,
}

[BenchmarkCategory("Viewport", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class DepthReadingBenchmarks {
    private EnvIO? _scope;
    private IO<ReadOnlyMemory2D<double>>? _read;
    private IO<Unit>? _verify;

    [ParamsAllValues]
    public DepthRegion Region { get; init; }

    [GlobalSetup]
    public void Prepare()
        => ((_read, _verify), _scope) = RhinoBenchHost.OpenSession(
            DisplayBenchHarness.InDocument(document =>
                from scene in IO.lift(() => DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: 512, MeshResolution: 96)))
                from ready in DisplayBenchHarness.InViewport(document, nameof(DepthReadingBenchmarks), new Size(1_920, 1_080), view => Prepared(document, view),
                    DisplayModeDescription.ShadedId, Some(scene.Bounds))
                select ready));

    [Benchmark]
    public ReadOnlyMemory2D<double> Read() => RhinoBenchHost.Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() => DisplayBenchHarness.Verify(ref _scope, _verify);

    private IO<(IO<ReadOnlyMemory2D<double>> Read, IO<Unit> Verify)> Prepared(RhinoDoc document, RhinoView view)
        => from warmed in DisplayBenchHarness.WarmUp(view)
           let source = new DepthSource.Drawn(new ViewportTarget.Serial(view.RuntimeSerialNumber))
           from frame in DepthReading.Read(document, source, static reading => reading.Depths)
           let expected = Expected(frame, view.DisplayPipeline.FrameSize)
           let read = DepthReading.Read(document, source with { Region = expected.Crop }, static reading => reading.Depths)
           let verify = read.Map(expected.Check)
           from checkedRead in verify
           select (read, DisplayBenchHarness.Audited(document, nameof(Read), verify));

    private ExpectedDepth Expected(ReadOnlyMemory2D<double> frame, Size pixels) {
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
        Rectangle area = crop.IfNone(new Rectangle(default, pixels));
        ulong digest = crop.Map(region => {
            double[] slice = GC.AllocateUninitializedArray<double>(checked(region.Width * region.Height));
            frame.Span.Slice(region.Y, region.X, region.Height, region.Width).CopyTo(slice);
            return DigestValidator.HashSpan(slice);
        }).IfNone(() => DigestValidator.HashSpan(samples.Span));
        return new ExpectedDepth(crop, area, x - area.X, y - area.Y, samples.Span[hit], digest);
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

    private sealed record ExpectedDepth(Option<Rectangle> Crop, Rectangle Area, int HitX, int HitY, double Depth, ulong Digest) {
        public Unit Check(ReadOnlyMemory2D<double> image) {
            DigestValidator.RequireEqual(nameof(Read), Area.Size, new Size(image.Width, image.Height));
            DigestValidator.RequireEqual(nameof(Read), Depth, image.Span[HitY, HitX]);
            DigestValidator.RequireEqual(nameof(Read), Digest, DigestValidator.HashSpan(Pixels(image).Span));
            return unit;
        }
    }
}
