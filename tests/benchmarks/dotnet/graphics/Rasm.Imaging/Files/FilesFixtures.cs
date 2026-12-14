using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FilesFixtures {

    private static readonly Seq<(Option<string> Name, ExrChannels Channels)> s_aovs = [
        (None, ExrChannels.Rgba), ("albedo", ExrChannels.Rgb), ("normal", ExrChannels.Xyz), ("depth", ExrChannels.Z), ("position", ExrChannels.Xyz),
    ];

    internal static FileMetadata Metadata { get; } = new("Rasm.Imaging.Benchmarks", DateTimeOffset.UnixEpoch, 72d, default);

    internal static ColorEncoding Scene { get; } = new(Gamut.Acescg, new Transfer.Linear());

    internal static PixelExtent Extent(int lines) => PixelExtent.Validated(lines * 16 / 9, lines).ThrowIfFail();

    internal static PixelFrame Frame(PixelExtent extent, uint seed, ColorEncoding encoding)
        => new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, encoding), block => ProceduralFixtures.CreateHdrPlate(extent.Width, extent.Height, seed).CopyTo(MemoryMarshal.Cast<float, Vector4>(block)));

    internal static ImageFile Raster(RasterRegime format, PixelExtent extent)
        => new ImageFile.Raster(Frame(extent, 331u, ColorEncoding.Srgb), format is RasterRegime.Png8 or RasterRegime.Png16, format switch {
            RasterRegime.Png8 or RasterRegime.Png16 => new RasterCodec.Png(format is RasterRegime.Png16),
            RasterRegime.Jpeg420 or RasterRegime.Jpeg444 =>
                RasterCodec.Jpeg.Validated(90, format is RasterRegime.Jpeg420 ? JpegColor.Ratio420 : JpegColor.Ratio444).ThrowIfFail(),
        });

    internal static Seq<ExrLayer<PixelFrame>> Render(PixelExtent extent, int aovs)
        => s_aovs.Take(aovs).Map((aov, index) => new ExrLayer<PixelFrame>(aov.Name, Frame(extent, (uint)(301 + index), Scene), aov.Channels)).Strict();
}
