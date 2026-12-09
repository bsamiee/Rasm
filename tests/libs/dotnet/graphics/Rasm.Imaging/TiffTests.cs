using System.Drawing;
using System.Runtime.InteropServices;
using BitMiracle.LibTiff.Classic;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TiffTests : IDisposable {

    // --- [WRITING]

    [Fact]
    public async Task CroppedTiffStoresStraightRgbaAtSixteenBits() {
        PixelExtent size = (PixelExtent)PixelExtent.Validated(2, 1);
        PixelExtent extent = (PixelExtent)PixelExtent.Validated(4, 3);
        float[] samples = [0.75f, 0.5f, 0.25f, 0.125f, 1f / 65536f, 0.875f, 0.0625f, 0f];
        PixelFrame frame = new(new Point(1, 1), size, extent, block => samples.CopyTo(block));
        ImageFile file = new ImageFile.Tiff(frame, OutputDepth.UInt16, None, Alpha: true);
        string path = Path.Combine(_folder.FullName, "crop.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await file.Write(new FileMetadata("Rasm.Imaging.Tests", DateTimeOffset.UnixEpoch, 72, Empty), stream).RunAsync(cancellation);
        await ImageProbe.RunAsync("inspect-tiff", path, cancellation);
    }

    // --- [READING]

    public static TheoryData<ExtraSample[], float[]> ExtraSamples { get; } = new() {
        { [], [0.25f, 0.125f, 0.0625f, 1f] },
        { [ExtraSample.UNSPECIFIED], [0.25f, 0.125f, 0.0625f, 1f] },
        { [ExtraSample.UNASSALPHA], [0.25f, 0.125f, 0.0625f, 0.5f] },
        { [ExtraSample.ASSOCALPHA], [0.5f, 0.25f, 0.125f, 0.5f] },
        { [ExtraSample.UNSPECIFIED, ExtraSample.ASSOCALPHA], [1f, 0.5f, 0.25f, 0.25f] },
    };

    [Theory]
    [MemberData(nameof(ExtraSamples))]
    public async Task FloatingTiffReadsOnlyDeclaredAlpha(ExtraSample[] extras, float[] expected) {
        string path = Path.Combine(_folder.FullName, "samples.tif");
        ReadOnlySpan<float> samples = [0.25f, 0.125f, 0.0625f, 0.5f, 0.25f];
        CreateTiff(path, extras, samples[..(3 + int.Max(1, extras.Length))]);

        PixelFrame frame = await ImageFile.Read(path).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(new Rectangle(0, 0, 1, 1), frame.Window);
        Assert.Equal(expected, frame.Block.ToArray());
    }

    // --- [FIXTURES]

    private readonly DirectoryInfo _folder = Directory.CreateTempSubdirectory();

    public void Dispose() => _folder.Delete(recursive: true);

    private static void CreateTiff(string path, ExtraSample[] extras, ReadOnlySpan<float> samples) {
        using Tiff? tiff = Tiff.Open(path, "w");
        Assert.NotNull(tiff);
        Assert.True(tiff.SetField(TiffTag.IMAGEWIDTH, 1));
        Assert.True(tiff.SetField(TiffTag.IMAGELENGTH, 1));
        Assert.True(tiff.SetField(TiffTag.BITSPERSAMPLE, 32));
        Assert.True(tiff.SetField(TiffTag.SAMPLEFORMAT, SampleFormat.IEEEFP));
        Assert.True(tiff.SetField(TiffTag.SAMPLESPERPIXEL, samples.Length));
        Assert.True(tiff.SetField(TiffTag.PHOTOMETRIC, Photometric.RGB));
        Assert.True(tiff.SetField(TiffTag.PLANARCONFIG, PlanarConfig.CONTIG));
        if (extras.Length > 0)
            Assert.True(tiff.SetField(TiffTag.EXTRASAMPLES, extras.Length, extras.Select(static kind => (short)kind).ToArray()));
        Assert.True(tiff.WriteScanline(MemoryMarshal.AsBytes(samples).ToArray(), 0));
    }
}
