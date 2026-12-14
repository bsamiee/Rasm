using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageFileRegime {
    Exr = 0,
    FloatTiff = 1,
    PngIcc = 2,
    Jpeg420 = 3,
    Jpeg444 = 4,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Files", CpuCounterDiagnoser.ProcessCounters)]
public class ImageFileBenchmarks {
    private string _path = "";
    private ulong _expected;

    [Params(360, 1_080)]
    public int Lines { get; init; }

    [ParamsAllValues]
    public ImageFileRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        PixelExtent extent = FilesFixtures.Extent(Lines);
        ImageFile file = Regime switch {
            ImageFileRegime.Jpeg420 => FilesFixtures.Raster(RasterRegime.Jpeg420, extent),
            ImageFileRegime.Jpeg444 => FilesFixtures.Raster(RasterRegime.Jpeg444, extent),
            ImageFileRegime.Exr => new ImageFile.Exr(FilesFixtures.Render(extent, aovs: 5), OutputDepth.Float16, ExrCompression.Zip, Gamut.Acescg, Multipart: false),
            ImageFileRegime.FloatTiff => new ImageFile.Tiff(FilesFixtures.Frame(extent, seed: 331u), OutputDepth.Float32, new ColorEncoding(Gamut.Acescg, new Transfer.Linear()), Alpha: true),
            ImageFileRegime.PngIcc => new ImageFile.Raster(FilesFixtures.Frame(extent, seed: 331u), new ColorEncoding(Gamut.DisplayP3, Transfer.Gamma.Srgb), Alpha: true, new RasterCodec.Png(Wide: true)),
        };
        _path = Path.GetTempFileName();
        try {
            using (FileStream stream = File.Create(_path))
                file.Write(FilesFixtures.Metadata, stream).Run();
            DigestValidator.RequireEqual(nameof(Read), extent, Read().Size);
            _expected = Digest();
        } catch {
            File.Delete(_path);
            throw;
        }
    }

    [Benchmark]
    public PixelFrame Read() => ImageFile.Read(_path).Run();

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(_path, _expected, Digest());
        } finally {
            File.Delete(_path);
        }
    }

    private ulong Digest() => DigestValidator.RequireNonZeroDigest(_path, DigestValidator.HashSpan(Read().Block));
}
