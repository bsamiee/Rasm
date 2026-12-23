using System.Drawing;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using CommunityToolkit.HighPerformance;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;
using Rhino.Render;

namespace Rasm.RhinoCommon.Benchmarks.Render.Frames;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum FrameRegion {
    Tile = 0,
    Frame = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Render", "Interface", "macOS")]
[SupportedOSPlatform("macos")]
public class RenderFrameBenchmarks {
    private const RenderWindow.StandardChannels Channel = RenderWindow.StandardChannels.RGBA;
    private const int SamplesPerPixel = 4;
    private RhinoBenchHost.Scope? _scope;
    private IO<Memory2D<float>>? _read;
    private IO<Unit>? _verify;

    [Params(1_920, 3_840)]
    public int Width { get; init; }

    [ParamsAllValues]
    public FrameRegion Region { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => ((_read, _verify), _scope) = RhinoBenchHost.OpenSession(
            DisplayBenchHarness.InDocument(document =>
                DisplayBenchHarness.InViewport(document, nameof(RenderFrameBenchmarks), new Size(1_280, 720), view => Prepared(document, view),
                    DisplayModeDescription.ShadedId)),
            cancellationToken: Cancellation);

    [Benchmark]
    public Memory2D<float> Read() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, _verify);

    private IO<(IO<Memory2D<float>> Read, IO<Unit> Verify)> Prepared(RhinoDoc document, RhinoView view)
        => from camera in new CameraSource.Port(new ViewportTarget.Serial(view.RuntimeSerialNumber)).Read(document)
           let pixels = new Size(Width, Width * 9 / 16)
           from sized in IO.lift(camera.Sized(pixels))
           from frame in RenderFrame.Create(document, sized)
           from extent in frame.Size
           from matched in IO.lift(() => DigestValidator.RequireEqual(nameof(RenderFrame.Size), pixels, extent))
           let written = new DeterministicLcg(DeterministicLcg.DefaultSeed)
               .Generate(checked(pixels.Width * pixels.Height * SamplesPerPixel), static (rng, _) => rng.NextSingle()).Items
               .AsMemory().AsMemory2D(pixels.Height, pixels.Width * SamplesPerPixel)
           from painted in frame.Write(Channel, new Rectangle(default, pixels), written)
           let crop = Region switch {
               FrameRegion.Tile => Some(new Rectangle(pixels.Width / 4, pixels.Height / 4, 256, 256)),
               FrameRegion.Frame => Option<Rectangle>.None,
           }
           let oracle = Expected(written, crop)
           let read = frame.Read(Channel, crop)
           let verify = read.Map(image => Check(image, oracle))
           from checkedRead in verify
           select (read, DisplayBenchHarness.Audited(document, nameof(Read), verify));

    private static (Size Size, ulong Digest) Expected(ReadOnlyMemory2D<float> written, Option<Rectangle> crop)
        => crop.Match(
            Some: area => {
                int samples = area.Width * SamplesPerPixel;
                float[] packed = GC.AllocateUninitializedArray<float>(checked(samples * area.Height));
                written.Span.Slice(area.Y, area.X * SamplesPerPixel, area.Height, samples).CopyTo(packed);
                return (new Size(samples, area.Height), DigestValidator.HashSpan(packed));
            },
            None: () => (new Size(written.Width, written.Height), DigestValidator.HashSpan(Pixels(written).Span)));

    private static Unit Check(ReadOnlyMemory2D<float> image, (Size Size, ulong Digest) expected) {
        DigestValidator.RequireEqual(nameof(Read), expected.Size, new Size(image.Width, image.Height));
        DigestValidator.RequireEqual(nameof(Read), expected.Digest, DigestValidator.HashSpan(Pixels(image).Span));
        return unit;
    }

    private static ReadOnlyMemory<float> Pixels(ReadOnlyMemory2D<float> image)
        => image.TryGetMemory(out ReadOnlyMemory<float> samples)
            ? samples
            : throw new InvalidDataException("The render channel is not contiguous.");
}
