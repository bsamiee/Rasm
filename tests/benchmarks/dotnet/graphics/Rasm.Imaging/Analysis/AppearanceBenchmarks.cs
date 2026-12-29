using System.Drawing;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Benchmarks.Analysis;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Analysis", CpuCounterDiagnoser.ProcessCounters)]
public class AppearanceSearchBenchmarks {

    // --- [MEASURING]

    private PixelFrame? _photo;
    private PictureRegion? _region;
    private PictureAppearance? _look;

    [GlobalSetup(Target = nameof(Measured))]
    public void PreparePhoto() {
        PixelExtent extent = Plates.Extent(PictureSize.Delivery4K);
        _photo = Plates.Hdr(extent, new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.Srgb), map: static sample => Vector4.Clamp(sample, Vector4.Zero, Vector4.One));
        _region = PictureRegion.Straightened(FrameQuad.Validated(
            extent.Point(new(0.1f, 0.15f)), extent.Point(new(0.85f, 0.05f)), extent.Point(new(0.9f, 0.95f)), extent.Point(new(0.15f, 0.8f))).ThrowIfFail(), extent);
        _look = Measured();
        DigestValidator.Require(nameof(Measured), _look.Texture.Exists(static texture => texture.Octaves.Count > 0));
        DigestValidator.RequireFiniteInRange(nameof(Measured), _look.Palette.Colors.Sum(static color => (double)color.Share), 1d - 1e-5d, 1d + 1e-5d);
    }

    [Benchmark]
    public PictureAppearance Measured() => PictureAppearance.Measured(DigestValidator.Required(_photo), DigestValidator.Required(_region)).ThrowIfFail();

    [GlobalCleanup(Target = nameof(Measured))]
    public void VerifyPhoto() => DigestValidator.RequireEqual(nameof(Measured), DigestValidator.Required(_look), Measured());

    // --- [RANKING]

    private PictureAppearance? _query;
    private Seq<(int Index, PictureAppearance Look)> _presets;

    [Params(125, 500, 2000)]
    public int Presets { get; init; }

    [GlobalSetup(Target = nameof(Rank))]
    public void PreparePresets() {
        PixelExtent extent = Plates.Extent(PictureSize.Proxy480);
        PixelContent.Colors content = new(AlphaConvention.Opaque, ColorEncoding.LinearSrgb);
        Seq<PictureAppearance> looks = toSeq(Range(0, 25)).Map(at => PictureAppearance.Measured(
            Plates.Hdr(extent, content, at + 1, sample => sample * new Vector4(0.2f + 0.03f * at, 0.9f - 0.03f * at, 0.5f, 1f)),
            PictureRegion.Of(new RectangleF(8f * at, 4f * at, 400f, 300f)).ThrowIfFail() with { Width = Some(UnitsNet.Length.FromMeters(0.5d + 0.1d * at)) }).ThrowIfFail()).Strict();
        _presets = toSeq(Range(0, Presets)).Map(at => (at, looks[at % looks.Count])).Strict();
        _query = looks[^1];
        VerifyRanking();
    }

    [Benchmark]
    public Seq<((int Index, PictureAppearance Look) Item, AppearanceDifference Difference)> Rank()
        => AppearanceSearch.Default.Rank(DigestValidator.Required(_query), _presets, static preset => preset.Look);

    [GlobalCleanup(Target = nameof(Rank))]
    public void VerifyRanking() {
        Seq<((int Index, PictureAppearance Look) Item, AppearanceDifference Difference)> ranked = Rank();
        DigestValidator.RequireEqual(nameof(Rank), Presets, ranked.Map(static row => row.Item.Index).Distinct().Count);
        DigestValidator.RequireEqual(nameof(Rank), 24, ranked[0].Item.Index % 25);
        DigestValidator.Require(nameof(Rank), ranked.Zip(ranked.Tail).ForAll(static pair => pair.First.Difference.Distance <= pair.Second.Difference.Distance));
    }
}
