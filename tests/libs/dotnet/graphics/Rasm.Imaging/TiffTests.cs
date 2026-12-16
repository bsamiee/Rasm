using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using BitMiracle.LibTiff.Classic;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Testing;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Imaging.Tests;


[Collection<ImageProbeGroup>]
public sealed class TiffTests(ImageProbeFixture probe, Fixtures fixtures) {
    private static readonly FileMetadata s_metadata = new("Studio", DateTimeOffset.UnixEpoch, 72, Empty);
    private static readonly Lock s_tagRegistration = new();


    [Fact]
    public async Task CroppedTiffStoresStraightRgbaAtSixteenBits() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PixelExtent size = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(4, 3).ThrowIfFail();
        float[] samples = [0.75f, 0.5f, 0.25f, 0.125f, 1f / 65536f, 0.875f, 0.0625f, 0f];
        PixelFrame frame = new(new Point(1, 1), size, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb), block => samples.CopyTo(block));
        ImageFile file = new ImageFile.Tiff(frame, OutputDepth.UInt16, Alpha: true);
        string path = Path.Combine(folder.FullName, "crop.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await file.Write(s_metadata, stream).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: true, cancellation);
        Assert.Equal("tiff", report.Format);
        Assert.Equal(4, report.Width);
        Assert.Equal(3, report.Height);
        Assert.Equal(["R", "G", "B", "A"], report.ChannelNames);
        Assert.Equal(16, report.BitsPerSample);
        Assert.Equal(1, report.UnassociatedAlpha);
        Assert.Equal("uint16", report.Dtype);

        double[] expected = new double[3 * 4 * 4];
        double[] row1 = [0, 0, 0, 0, 49151, 32768, 16384, 8192, 1, 57343, 4096, 0, 0, 0, 0, 0];
        row1.CopyTo(expected, 16);
        Assert.Equal(expected, report.Pixels);
    }

    [Theory]
    [InlineData(8, "uint8")]
    [InlineData(10, "uint16")]
    [InlineData(12, "uint16")]
    [InlineData(14, "uint16")]
    [InlineData(16, "uint16")]
    [InlineData(32, "float32")]
    public async Task TiffWritesAllSupportedBitDepthsAndOpenImageIoDecodesThem(int bits, string expectedDtype) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputDepth depth = OutputDepth.Items.First(item => item.Bits == bits);
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        float[] samples = [.. Enumerable.Range(0, extent.Width * extent.Height).SelectMany(static i => new[] { i / 8f, 1f - i / 8f, 0.5f, 1f })];
        PixelFrame frame = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight), block => samples.CopyTo(block));
        string path = Path.Combine(folder.FullName, string.Create(CultureInfo.InvariantCulture, $"depth-{bits}.tif"));
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Tiff(frame, depth, Alpha: false).Write(s_metadata, stream).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal("tiff", report.Format);
        Assert.Equal(bits, report.BitsPerSample);
        Assert.Equal(expectedDtype, report.Dtype);
        double scale = report.Dtype switch { "uint8" => byte.MaxValue, "uint16" => ushort.MaxValue, _ => 1d };
        double step = 1d / ((1L << int.Min(bits, 16)) - 1);
        Assert.Equal(samples.Length / 4 * 3, report.Pixels.Length);
        Assert.All(samples.Where(static (_, at) => at % 4 is not 3).Zip(report.Pixels), pair => Assert.Equal(pair.First, pair.Second / scale, step));
    }

    [Fact]
    public async Task DngWritesLinearRawTagsAndRejectsOutOfRangeOptics() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(Gamut.Acescg, new Transfer.Linear())), static block => ((float[])[0.25f, 0.5f, 0.75f, 1f, 0.1f, 0.2f, 0.3f, 1f, 0.4f, 0.5f, 0.6f, 1f, 0.7f, 0.8f, 0.9f, 1f]).CopyTo(block));
        string path = Path.Combine(folder.FullName, "raw.dng");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Dng(frame, "Camera", Some(1.5f), Some(UnitsNet.Length.FromMillimeters(50d)), Some(2.8f)).Write(s_metadata, stream).RunAsync(cancellation);

        using Tiff tiff = OpenTagged(path, [.. Seq(TiffTag.EXIF_FNUMBER, TiffTag.EXIF_FOCALLENGTH)
            .Map(static tag => new TiffFieldInfo(tag, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: false, passCount: false, tag.ToString()))]);
        Assert.Equal(32, tiff.GetField(TiffTag.BITSPERSAMPLE)[0].ToInt());
        Assert.Equal((int)SampleFormat.IEEEFP, tiff.GetField(TiffTag.SAMPLEFORMAT)[0].ToInt());
        Assert.Equal("Camera", tiff.GetField(TiffTag.UNIQUECAMERAMODEL)[0].ToString());
        Assert.Equal([1, 4, 0, 0], tiff.GetField(TiffTag.DNGVERSION)[0].ToByteArray());
        Assert.Equal(21, tiff.GetField(TiffTag.CALIBRATIONILLUMINANT1)[0].ToInt());
        Assert.Equal(1.5f, tiff.GetField(TiffTag.BASELINEEXPOSURE)[0].ToFloat(), 1e-5f);
        Assert.Equal(2.8f, Assert.Single(tiff.GetField(TiffTag.EXIF_FNUMBER)).ToFloat(), 1e-5f);
        Assert.Equal(50f, Assert.Single(tiff.GetField(TiffTag.EXIF_FOCALLENGTH)).ToFloat(), 1e-5f);

        await using MemoryStream sink = new();
        _ = await Expect.FailReasonAsync(new ImageFile.Dng(frame, "Cam", Some(float.PositiveInfinity), None, None).Write(s_metadata, sink), ImagingReason.Range);
        _ = await Expect.FailReasonAsync(new ImageFile.Dng(frame, "Cam", None, Some(UnitsNet.Length.FromMillimeters(-1d)), None).Write(s_metadata, sink), ImagingReason.Range);
        _ = await Expect.FailReasonAsync(new ImageFile.Dng(frame, "Cam", None, None, Some(-2f)).Write(s_metadata, sink), ImagingReason.Range);
    }


    [Theory]
    [InlineData("w8", "large.tif", Photometric.RGB)]
    [InlineData("w", "camera.dng", (Photometric)34892)]
    public async Task MetadataSurvivesFormatsOutsideTheRasterDecoder(string mode, string name, Photometric interpretation) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string path = Path.Combine(folder.FullName, name);
        using (Tiff file = Tiff.Open(path, mode)) {
            Assert.True(file.SetField(TiffTag.IMAGEWIDTH, 1));
            Assert.True(file.SetField(TiffTag.IMAGELENGTH, 1));
            Assert.True(file.SetField(TiffTag.BITSPERSAMPLE, 8));
            Assert.True(file.SetField(TiffTag.SAMPLESPERPIXEL, 3));
            Assert.True(file.SetField(TiffTag.PHOTOMETRIC, interpretation));
            Assert.True(file.SetField(TiffTag.PLANARCONFIG, PlanarConfig.CONTIG));
            Assert.True(file.SetField(TiffTag.SOFTWARE, "Press"));
            Assert.True(file.SetField(TiffTag.IMAGEDESCRIPTION, "Caption: North: winter\nfree text\nView: West"));
            Assert.True(file.WriteScanline([0, 127, 255], 0));
        }
        FileMetadata metadata = await ImageFile.Metadata(path).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(Some("Press"), metadata.Software);
        Assert.Equal("North: winter", metadata.Fields["Caption"]);
        Assert.Equal("West", metadata.Fields["View"]);
    }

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
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string path = Path.Combine(folder.FullName, "samples.tif");
        ReadOnlySpan<float> samples = [0.25f, 0.125f, 0.0625f, 0.5f, 0.25f];
        CreateTiff(path, extras, samples[..(3 + int.Max(1, extras.Length))]);

        PixelFrame frame = await ImageFile.Read(path).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(new Rectangle(0, 0, 1, 1), frame.Window);
        Vector4[] straight = new Vector4[1];
        frame.CopyTo(straight, AlphaConvention.Straight);
        Assert.Equal([new(expected)], straight);
    }

    [Theory]
    [InlineData(16)]
    [InlineData(32)]
    [InlineData(64)]
    public async Task FloatingTiffDecodesHalfSingleAndDoublePrecisionSamples(int bits) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string path = Path.Combine(folder.FullName, string.Create(CultureInfo.InvariantCulture, $"fp-{bits}.tif"));
        using (Tiff tiff = Tiff.Open(path, "w")) {
            Assert.True(tiff.SetField(TiffTag.IMAGEWIDTH, 2));
            Assert.True(tiff.SetField(TiffTag.IMAGELENGTH, 1));
            Assert.True(tiff.SetField(TiffTag.BITSPERSAMPLE, bits));
            Assert.True(tiff.SetField(TiffTag.SAMPLEFORMAT, SampleFormat.IEEEFP));
            Assert.True(tiff.SetField(TiffTag.SAMPLESPERPIXEL, 3));
            Assert.True(tiff.SetField(TiffTag.PHOTOMETRIC, Photometric.RGB));
            Assert.True(tiff.SetField(TiffTag.PLANARCONFIG, PlanarConfig.CONTIG));
            byte[] bytes = bits switch {
                16 => MemoryMarshal.AsBytes([(Half)0.25f, (Half)0.5f, (Half)0.75f, (Half)1f, (Half)0.125f, (Half)0.375f]).ToArray(),
                32 => MemoryMarshal.AsBytes([0.25f, 0.5f, 0.75f, 1f, 0.125f, 0.375f]).ToArray(),
                _ => MemoryMarshal.AsBytes([0.25d, 0.5d, 0.75d, 1d, 0.125d, 0.375d]).ToArray(),
            };
            Assert.True(tiff.WriteScanline(bytes, 0));
        }

        PixelFrame frame = await ImageFile.Read(path).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal([0.25f, 0.5f, 0.75f, 1f, 1f, 0.125f, 0.375f, 1f], frame.Block.ToArray());
    }

    [Fact]
    public async Task FloatingTiffDecodesPlanarSeparateTiledAndGrayscaleMinIsBlack() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string separatePath = Path.Combine(folder.FullName, "separate.tif");
        using (Tiff tiff = Tiff.Open(separatePath, "w")) {
            Assert.True(tiff.SetField(TiffTag.IMAGEWIDTH, 2));
            Assert.True(tiff.SetField(TiffTag.IMAGELENGTH, 1));
            Assert.True(tiff.SetField(TiffTag.BITSPERSAMPLE, 32));
            Assert.True(tiff.SetField(TiffTag.SAMPLEFORMAT, SampleFormat.IEEEFP));
            Assert.True(tiff.SetField(TiffTag.SAMPLESPERPIXEL, 3));
            Assert.True(tiff.SetField(TiffTag.PHOTOMETRIC, Photometric.RGB));
            Assert.True(tiff.SetField(TiffTag.PLANARCONFIG, PlanarConfig.SEPARATE));
            Assert.True(tiff.SetField(TiffTag.ROWSPERSTRIP, 1));
            Assert.True(tiff.WriteScanline(MemoryMarshal.AsBytes([0.1f, 0.4f]).ToArray(), 0, 0));
            Assert.True(tiff.WriteScanline(MemoryMarshal.AsBytes([0.2f, 0.5f]).ToArray(), 0, 1));
            Assert.True(tiff.WriteScanline(MemoryMarshal.AsBytes([0.3f, 0.6f]).ToArray(), 0, 2));
        }

        PixelFrame separate = await ImageFile.Read(separatePath).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([0.1f, 0.2f, 0.3f, 1f, 0.4f, 0.5f, 0.6f, 1f], separate.Block.ToArray());

        string grayPath = Path.Combine(folder.FullName, "gray.tif");
        using (Tiff tiff = Tiff.Open(grayPath, "w")) {
            Assert.True(tiff.SetField(TiffTag.IMAGEWIDTH, 2));
            Assert.True(tiff.SetField(TiffTag.IMAGELENGTH, 1));
            Assert.True(tiff.SetField(TiffTag.BITSPERSAMPLE, 32));
            Assert.True(tiff.SetField(TiffTag.SAMPLEFORMAT, SampleFormat.IEEEFP));
            Assert.True(tiff.SetField(TiffTag.SAMPLESPERPIXEL, 1));
            Assert.True(tiff.SetField(TiffTag.PHOTOMETRIC, Photometric.MINISBLACK));
            Assert.True(tiff.SetField(TiffTag.PLANARCONFIG, PlanarConfig.CONTIG));
            Assert.True(tiff.WriteScanline(MemoryMarshal.AsBytes([0.25f, 0.75f]).ToArray(), 0));
        }

        PixelFrame gray = await ImageFile.Read(grayPath).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([0.25f, 0.25f, 0.25f, 1f, 0.75f, 0.75f, 0.75f, 1f], gray.Block.ToArray());

        string tiledPath = Path.Combine(folder.FullName, "tiled.tif");
        using (Tiff tiff = Tiff.Open(tiledPath, "w")) {
            Assert.True(tiff.SetField(TiffTag.IMAGEWIDTH, 18));
            Assert.True(tiff.SetField(TiffTag.IMAGELENGTH, 17));
            Assert.True(tiff.SetField(TiffTag.TILEWIDTH, 16));
            Assert.True(tiff.SetField(TiffTag.TILELENGTH, 16));
            Assert.True(tiff.SetField(TiffTag.BITSPERSAMPLE, 32));
            Assert.True(tiff.SetField(TiffTag.SAMPLEFORMAT, SampleFormat.IEEEFP));
            Assert.True(tiff.SetField(TiffTag.SAMPLESPERPIXEL, 3));
            Assert.True(tiff.SetField(TiffTag.PHOTOMETRIC, Photometric.RGB));
            Assert.True(tiff.SetField(TiffTag.PLANARCONFIG, PlanarConfig.CONTIG));
            Assert.All(from ty in Enumerable.Sequence(0, 16, 16) from tx in Enumerable.Sequence(0, 16, 16) select (X: tx, Y: ty), tile => Assert.True(tiff.WriteTile(TileBytes(tile.X, tile.Y), tile.X, tile.Y, 0, 0) > 0));
        }

        PixelFrame tiled = await ImageFile.Read(tiledPath).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(new Vector4(17f, 16f, 0.5f, 1f), tiled.View.Span[16, 17]);
        Assert.Equal(new Vector4(0f, 0f, 0.5f, 1f), tiled.View.Span[0, 0]);
    }


    internal static Tiff OpenTagged(string path, params TiffFieldInfo[] fields) {
        lock (s_tagRegistration) {
            Tiff.TiffExtendProc? previous = Tiff.SetTagExtender(tiff => {
                if (string.Equals(tiff.FileName(), path, StringComparison.Ordinal))
                    tiff.MergeFieldInfo(fields, fields.Length);
            });
            try {
                return Tiff.Open(path, "r") ?? throw FailException.ForFailure($"Could not read TIFF {path}");
            } finally {
                Tiff.SetTagExtender(previous);
            }
        }
    }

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

    private static byte[] TileBytes(int tx, int ty) {
        float[] tile = [.. Enumerable.Range(0, 16 * 16).SelectMany(i => new[] { tx + i % 16, ty + i / 16, 0.5f })];
        return MemoryMarshal.AsBytes(tile.AsSpan()).ToArray();
    }
}
