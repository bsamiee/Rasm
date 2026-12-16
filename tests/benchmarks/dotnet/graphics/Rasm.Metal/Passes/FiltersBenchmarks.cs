using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Metal.Benchmarks.Passes;

public sealed record FilterCase(string Operation, int Size, Func<PixelExtent, int, PixelPass> Create) {
    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{Operation}({Size})");
}

[BenchmarkCategory("Filters")]
public class FiltersBenchmarks : FramePassBenchmarks {
    [ParamsSource(nameof(Cases))]
    public FilterCase Case { get; init; } = Cases.First();

    public static IEnumerable<FilterCase> Cases => [
        .. new[] { 3, 7 }.Select(static levels => new FilterCase(nameof(ImageFilter.Bloom), levels,
            static (_, count) => new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Bloom(count)))),
        .. new[] { 3, 24 }.Select(static sigma => new FilterCase(nameof(ImageFilter.Gaussian), sigma,
            static (_, width) => new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Gaussian(width, WrapMode.Clamp)))),
        .. new[] { 32, 128 }.Select(static cell => new FilterCase(nameof(ImageFilter.LocalTone), cell,
            static (_, pitch) => new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.LocalTone(0.75f, 1.15f, 1.1f, pitch, 160d, Gamut.Acescg)))),
        .. new[] { 4, 16 }.Select(static radius => new FilterCase(nameof(Bokeh.Focal), radius,
            static (extent, cap) => Bokeh.Focal(new PixelPass.Frame(), Iris.Create(6, 0d, 0.2d, 0d, 1d), 0.05d, extent,
                new DistanceField.Box(new Vector2(0.25f, 0.125f), 0.25f), FieldPlacement.Default.Frame(extent), extent.ShortSide * 0.1f, 2, cap).ThrowIfFail())),
    ];

    private protected override PixelPass Pass => Case.Create(Extent, Case.Size);
}
