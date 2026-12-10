using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Microsoft.IO;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using TinyEXR;

namespace Rasm.Core.Benchmarks.Imaging;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ExrRegime(string Name, ExrCompression Compression, OutputDepth Depth, bool Multipart, int Width, int Height) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Imaging", "Codec")]
public class ExrCodecBenchmarks : IDisposable {

    // --- [FIXTURES]

    private static readonly FileMetadata s_metadata = new("Rasm.Core.Benchmarks", DateTimeOffset.UnixEpoch, 72d, Empty);
    private static readonly Vector4 s_topLeft = new(0.75f, 0.5f, 1.25f, 0.5f);
    private static readonly Vector4 s_bottomLeft = new(-1f, 2f, 4f, 0f);
    private static readonly Vector4 s_bottomRight = new(1.5f, -0.5f, 2f, 0.25f);
    private static readonly PixelFrame s_mediumFrame = BuildFrame(1_024, 1_024, seed: 71u);
    private static readonly PixelFrame s_hdFrame = BuildFrame(1_920, 1_080, seed: 73u);
    private static readonly ImageFile.Tiff s_tiffMedium = new(s_mediumFrame, OutputDepth.UInt16, Some(ImageFile.ReadEncoding), Alpha: true);
    private static readonly ImageFile.Tiff s_tiffHd = new(s_hdFrame, OutputDepth.Float32, Some(new ColorEncoding(Gamut.Acescg, new Transfer.Linear())), Alpha: true);
    private static readonly ImageFile.Raster s_pngMedium = new(s_mediumFrame, Some(ImageFile.ReadEncoding), Alpha: true, new RasterCodec.Png(Wide: false));
    private static readonly ImageFile.Raster s_jpegHd = new(s_hdFrame, Some(ImageFile.ReadEncoding), Alpha: false, RasterCodec.Jpeg.Validated(90, JpegColor.Ratio444).ThrowIfFail());

    private readonly RecyclableMemoryStream _writeBuffer = ProceduralFixtures.Streams.GetStream(nameof(ExrCodecBenchmarks));
    private FrozenDictionary<string, (ImageFile.Exr File, byte[] Encoded, ulong ExpectedCornerDigest)> _exrFixtures = FrozenDictionary<string, (ImageFile.Exr, byte[], ulong)>.Empty;

    public static IEnumerable<ExrRegime> Regimes() => [
        new("Zip_F16_Single_1536x1024", ExrCompression.Zip, OutputDepth.Float16, Multipart: false, 1_536, 1_024),
        new("Piz_F16_Single_1536x1024", ExrCompression.Piz, OutputDepth.Float16, Multipart: false, 1_536, 1_024),
        new("Pxr24_F32_Single_1536x1024", ExrCompression.Pxr24, OutputDepth.Float32, Multipart: false, 1_536, 1_024),
        new("B44A_F16_Single_1536x1024", ExrCompression.B44A, OutputDepth.Float16, Multipart: false, 1_536, 1_024),
        new("Zip_F16_Multi4Aov_1920x1080", ExrCompression.Zip, OutputDepth.Float16, Multipart: true, 1_920, 1_080),
    ];

    [GlobalSetup]
    public void PrepareFixtures() {
        Dictionary<string, (ImageFile.Exr, byte[], ulong)> built = [with(StringComparer.Ordinal)];
        foreach (ExrRegime regime in Regimes()) {
            ImageFile.Exr exr = BuildExr(regime);
            using RecyclableMemoryStream encodedStream = ProceduralFixtures.Streams.GetStream(regime.Name);
            _ = exr.Write(s_metadata, encodedStream).Run();
            byte[] encoded = encodedStream.ToArray();
            ulong cornerDigest = DecodeExrBytes(encoded);
            DigestValidator.RequireNonZeroDigest(regime.Name, cornerDigest);
            built[regime.Name] = (exr, encoded, cornerDigest);
        }
        _exrFixtures = built.ToFrozenDictionary(StringComparer.Ordinal);

        long mediumTiffBytes = WriteTiff(highRes: false);
        long hdTiffBytes = WriteTiff(highRes: true);
        DigestValidator.Require("Imaging.Tiff.Sensitivity", hdTiffBytes > mediumTiffBytes * 2L);
        DigestValidator.Require("Imaging.Raster.Png", WriteRaster(useJpeg: false) > 10_000L);
        DigestValidator.Require("Imaging.Raster.Jpeg", WriteRaster(useJpeg: true) > 10_000L);
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (disposing)
            _writeBuffer.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [ArgumentsSource(nameof(Regimes))]
    public long WriteExrToMemory(ExrRegime regime) {
        _writeBuffer.Position = 0L;
        _writeBuffer.SetLength(0L);
        _ = _exrFixtures[regime.Name].File.Write(s_metadata, _writeBuffer).Run();
        return _writeBuffer.Length;
    }

    [Benchmark]
    [ArgumentsSource(nameof(Regimes))]
    public ulong DecodeExrFromMemory(ExrRegime regime) {
        (ImageFile.Exr _, byte[] encoded, ulong expected) = _exrFixtures[regime.Name];
        ulong digest = DecodeExrBytes(encoded);
        DigestValidator.RequireEqual(regime.Name, expected, digest);
        return digest;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public long WriteTiff(bool highRes) {
        _writeBuffer.Position = 0L;
        _writeBuffer.SetLength(0L);
        ImageFile.Tiff target = highRes ? s_tiffHd : s_tiffMedium;
        _ = target.Write(s_metadata, _writeBuffer).Run();
        return _writeBuffer.Length;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public long WriteRaster(bool useJpeg) {
        _writeBuffer.Position = 0L;
        _writeBuffer.SetLength(0L);
        ImageFile.Raster target = useJpeg ? s_jpegHd : s_pngMedium;
        _ = target.Write(s_metadata, _writeBuffer).Run();
        return _writeBuffer.Length;
    }

    // --- [GENERATORS]

    private static ImageFile.Exr BuildExr(ExrRegime regime) {
        PixelFrame beauty = BuildFrame(regime.Width, regime.Height, seed: 42u);
        if (!regime.Multipart)
            return new ImageFile.Exr([new("beauty", beauty, ExrChannels.Rgba)], regime.Depth, regime.Compression, Some(Gamut.Acescg), Multipart: false);
        PixelFrame albedo = BuildFrame(regime.Width, regime.Height, seed: 43u);
        PixelFrame normal = BuildFrame(regime.Width, regime.Height, seed: 44u);
        PixelFrame depth = BuildFrame(regime.Width, regime.Height, seed: 45u);
        return new ImageFile.Exr(
            [
                new("beauty", beauty, ExrChannels.Rgba),
                new("albedo", albedo, ExrChannels.Rgb),
                new("normal", normal, ExrChannels.Xyz),
                new("depth", depth, ExrChannels.Z),
            ],
            regime.Depth,
            regime.Compression,
            Some(Gamut.Acescg),
            Multipart: true);
    }

    private static PixelFrame BuildFrame(int width, int height, uint seed) {
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        Vector4[] plate = ProceduralFixtures.CreateHdrPlate(width, height, seed);
        plate[0] = s_topLeft;
        plate[^width] = s_bottomLeft;
        plate[^1] = s_bottomRight;
        return new PixelFrame(Point.Empty, extent, extent, block => plate.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block)));
    }

    private static ulong DecodeExrBytes(byte[] encoded) {
        ReaderResult<Image> loaded = ExrFile.LoadFromMemory(encoded);
        DigestValidator.Require("TinyEXR.LoadFromMemory", loaded.IsSuccess);
        Image image = Optional(loaded.Value).ToFin(Error.New("TinyEXR returned null image")).ThrowIfFail();
        Part first = image.Parts[0];
        ChannelBuffer firstChannel = first.Levels[0].Channels[0];
        return DigestValidator.HashBytes(firstChannel.Data[..int.Min(4_096, firstChannel.Data.Length)]);
    }
}
