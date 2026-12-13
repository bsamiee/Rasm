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

internal sealed class PaintTarget : IDisposable {
    private readonly Mount _mount;
    private readonly SKMatrix _transform;
    private readonly SKSurface _surface;
    private readonly PaintCache _cache;
    private readonly SKRegion _damage;

    internal PaintTarget(Mount mount, float scale, PainterRegime damage) {
        _mount = mount;
        _transform = SKMatrix.CreateScale(scale, scale);
        SKImageInfo info = Capture.Info(mount.Scene.Layout.Frame.Size, scale, mount.Scene.Extended, MountFixtures.Format);
        _surface = SKSurface.Create(info) ?? throw new InvalidOperationException("Skia refused the paint surface.");
        try {
            _cache = new PaintCache(info, _surface.SurfaceProperties, MountFixtures.Shaping, None);
            _damage = new SKRegion(damage switch {
                PainterRegime.Frame => info.Rect,
                PainterRegime.Region => SKRectI.Ceiling(_transform.MapRect(MountFixtures.Row(mount, 7u)), outwards: true),
            });
        } catch {
            _cache?.Dispose();
            _surface.Dispose();
            throw;
        }
    }

    internal SKPixmap Pixels => _surface.PeekPixels();

    internal Fin<Unit> Paint() => Painter.Paint(_surface.Canvas, _transform, _cache, _mount, _damage, Duration.Zero, None);

    public void Dispose() => Seq<IDisposable>(_damage, _cache, _surface).Iter(static held => held.Dispose());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rendering")]
public class PainterBenchmarks {
    private PaintTarget? _target;
    private ulong _expected;

    [ParamsAllValues]
    public PainterRegime Damage { get; init; }

    [Params(1f, 2f)]
    public float Scale { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _target = new PaintTarget(MountFixtures.Mounted(40, TextCorpus.MixedBidi), Scale, Damage);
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
