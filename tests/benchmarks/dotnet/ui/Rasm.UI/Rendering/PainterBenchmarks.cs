using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Rendering;
using SkiaSharp;

namespace Rasm.UI.Benchmarks.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PainterRegime {
    Frame = 0,
    Region = 1,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PaintTarget(Mount mount, SKSurface surface, PaintCache cache, SKRegion damage, float scale) : IDisposable {
    internal SKPixmap Pixels => surface.PeekPixels();

    internal static PaintTarget Of(Mount mount, float scale, Func<SKImageInfo, SKRectI> damaged) {
        SKImageInfo info = Capture.Info(mount.Scene.Layout.Frame.Size, scale, mount.Scene.Extended, MountFixtures.Format);
        SKSurface surface = Optional(SKSurface.Create(info)).IfNone(static () => throw new InvalidOperationException("Skia refused the paint surface."));
        return new(mount, surface, new PaintCache(info, surface.SurfaceProperties, MountFixtures.Shaping, None), new SKRegion(damaged(info)), scale);
    }

    internal Fin<Unit> Paint() {
        surface.Canvas.ResetMatrix();
        surface.Canvas.Scale(scale);
        return Painter.Paint(surface.Canvas, cache, mount, damage, Duration.Zero, None);
    }

    public void Dispose() => Seq<IDisposable>(damage, cache, surface).Iter(static held => held.Dispose());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rendering")]
public class PainterBenchmarks {
    private const int Rows = 40;
    private PaintTarget? _target;
    private ulong _expected;

    [ParamsAllValues]
    public PainterRegime Damage { get; init; }

    [Params(1f, 2f)]
    public float Scale { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Mount mount = MountFixtures.Mounted(Rows, TextCorpus.MixedBidi);
        _target = PaintTarget.Of(mount, Scale, info => Damage switch {
            PainterRegime.Frame => info.Rect,
            PainterRegime.Region => SKRectI.Ceiling(SKMatrix.CreateScale(Scale, Scale).MapRect(MountFixtures.Row(mount, 7u)), outwards: true),
        });
        _expected = Digest();
    }

    [Benchmark]
    public Fin<Unit> Paint() => ProceduralFixtures.Required(_target).Paint();

    [GlobalCleanup]
    public void Verify() {
        using PaintTarget released = ProceduralFixtures.Required(_target);
        DigestValidator.RequireEqual(nameof(Paint), _expected, Digest());
    }

    private ulong Digest() {
        Paint().ThrowIfFail();
        using SKPixmap pixels = ProceduralFixtures.Required(_target).Pixels;
        return MountFixtures.Digest(nameof(Paint), pixels);
    }
}
