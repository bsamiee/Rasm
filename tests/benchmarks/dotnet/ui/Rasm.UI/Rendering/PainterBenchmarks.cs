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

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rendering")]
public class PainterBenchmarks : IDisposable {
    private Mount? _mount;
    private SKSurface? _surface;
    private PaintCache? _cache;
    private SKRegion? _damage;
    private SKMatrix _transform;
    private ulong _expected;

    [ParamsAllValues]
    public PainterRegime Damage { get; init; }

    [Params(1f, 2f)]
    public float Scale { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Mount mount = MountFixtures.Mounted(40, TextCorpus.MixedBidi);
        _mount = mount;
        _transform = SKMatrix.CreateScale(Scale, Scale);
        SKImageInfo info = Capture.Info(mount.Scene.Layout.Frame.Size, Scale, mount.Scene.Extended, MountFixtures.Format);
        _surface = SKSurface.Create(info);
        try {
            _cache = new PaintCache(info, _surface.SurfaceProperties, MountFixtures.Shaping, None);
            _damage = new SKRegion(Damage switch {
                PainterRegime.Frame => info.Rect,
                PainterRegime.Region => SKRectI.Ceiling(_transform.MapRect(MountFixtures.Row(mount, 7u)), outwards: true),
            });
            _expected = Digest();
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public Fin<Unit> Paint() => Painter.Paint(ProceduralFixtures.Required(_surface).Canvas, _transform, ProceduralFixtures.Required(_cache),
        ProceduralFixtures.Required(_mount), ProceduralFixtures.Required(_damage), Duration.Zero, None);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Paint), _expected, Digest());
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _damage?.Dispose();
        _cache?.Dispose();
        _surface?.Dispose();
        (_damage, _cache, _surface) = (null, null, null);
    }

    private ulong Digest() {
        Paint().ThrowIfFail();
        using SKPixmap pixels = ProceduralFixtures.Required(_surface).PeekPixels();
        return MountFixtures.Digest(nameof(Paint), pixels);
    }
}
