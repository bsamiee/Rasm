using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using BitMiracle.LibTiff.Classic;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using SixLabors.ImageSharp.Formats.Tiff.Constants;
using Xunit;

namespace Rasm.Imaging.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<ImageProbeGroup>]
public sealed class TiffTests(ImageProbeFixture probe, Fixtures fixtures) {

    // --- [SAMPLES]

    [Fact]
    public async Task CroppedTiffStoresStraightRgbaAtSixteenBits() {
        PixelExtent size = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(4, 3).ThrowIfFail();
        Vector4[] samples = [new(0.75f, 0.5f, 0.25f, 0.125f), new(1f / 65536f, 0.875f, 0.0625f, 0f)];
        PixelFrame frame = new(new Point(1, 1), size, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb), PixelSamples.Fill(samples));
        ImageFile file = new ImageFile.Tiff(frame, OutputDepth.UInt16, Alpha: true);
        string path = await fixtures.PathAsync("crop.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await file.Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: true, cancellation);
        Assert.Equal(4, report.Width);
        Assert.Equal(3, report.Height);
        Assert.Equal(["R", "G", "B", "A"], report.ChannelNames);
        Assert.Equal(16, report.BitsPerSample);
        Assert.Equal(1, report.UnassociatedAlpha);
        Assert.Equal("uint16", report.Dtype);

        Assert.Equal(new double[20].Concat([49151d, 32768d, 16384d, 8192d, 1d, 57343d, 4096d, 0d]).Concat(new double[20]), report.Pixels);
    }

    public static TheoryData<OutputDepth, int, string, double, double> Depths { get; } = new() {
        { OutputDepth.UInt8, 8, "uint8", byte.MaxValue, 1d / 255d },
        { OutputDepth.UInt10, 10, "uint16", ushort.MaxValue, 1d / 1023d },
        { OutputDepth.UInt12, 12, "uint16", ushort.MaxValue, 1d / 4095d },
        { OutputDepth.UInt14, 14, "uint16", ushort.MaxValue, 1d / 16383d },
        { OutputDepth.Float32, 32, "float32", 1d, 0d },
    };

    [Theory]
    [MemberData(nameof(Depths), DisableDiscoveryEnumeration = true)]
    public async Task TiffPackingPreservesSamplesAcrossOddWidthRows(OutputDepth depth, int bits, string dtype, double scale, double tolerance) {
        PixelExtent extent = PixelExtent.Validated(5, 2).ThrowIfFail();
        Vector4[] samples = PixelSamples.Create(extent.Width, extent.Height,
            at => new(at.X / 5f, 1f - at.Index / 10f, depth == OutputDepth.Float32 ? at.Y * -2f + 1.25f : at.Y / 2f, 1f));
        PixelFrame frame = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight), PixelSamples.Fill(samples));
        string path = await fixtures.PathAsync("packed.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Tiff(frame, depth, Alpha: false).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal((bits, dtype), (report.BitsPerSample, report.Dtype));
        double[] expected = [.. samples.SelectMany(static pixel => new double[] { pixel.X, pixel.Y, pixel.Z })];
        Assert.Equal(expected, report.Pixels, (wanted, stored) => double.Abs(wanted - stored / scale) <= tolerance);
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
        string path = await fixtures.PathAsync("samples.tif");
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
        string path = await fixtures.PathAsync("samples.tif");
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
    public async Task ASeparatePlaneFillsItsOwnChannelAcrossBothPixels() {
        string separatePath = await fixtures.PathAsync("separate.tif");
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
    }

    [Fact]
    public async Task AGrayscaleSampleFillsAllThreeColorLanes() {
        string grayPath = await fixtures.PathAsync("gray.tif");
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
    }

    private static byte[] TileBytes(int tx, int ty)
        => MemoryMarshal.AsBytes(Enumerable.Range(0, 256)
            .SelectMany(i => new[] { tx + i % 16, ty + i / 16, 0.5f }).ToArray().AsSpan()).ToArray();

    [Fact]
    public async Task FloatingTiffKeepsCoordinatesAndHighlightsInPartialEdgeTiles() {
        string tiledPath = await fixtures.PathAsync("tiled.tif");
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
            Assert.All(from ty in Enumerable.Sequence(0, 16, 16) from tx in Enumerable.Sequence(0, 16, 16) select (X: tx, Y: ty),
                tile => Assert.True(tiff.WriteTile(TileBytes(tile.X, tile.Y), tile.X, tile.Y, 0, 0) > 0));
        }

        PixelFrame tiled = await ImageFile.Read(tiledPath).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal((18, 17), (tiled.Size.Width, tiled.Size.Height));
        Assert.Equal(PixelSamples.Create(18, 17, static at => new(at.X, at.Y, 0.5f, 1f)), MemoryMarshal.Cast<float, Vector4>(tiled.Block).ToArray());
    }

    [Fact]
    public async Task ARegionOfAStripedTiffHoldsItsOwnRowsAndColumns() {
        PixelExtent extent = PixelExtent.Validated(300, 400).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Linear(Gamut.StandardRgb)),
            PixelSamples.Fill(extent.Width, extent.Height, static at => new(at.X, at.Y, at.X - at.Y, 1f)));
        string path = await fixtures.PathAsync("region.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Tiff(frame, OutputDepth.Float32, Alpha: false).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        PixelFrame region = await ImageFile.Read(path, region: new Rectangle(290, 70, 40, 90)).RunAsync(cancellation);
        Assert.Equal((new Rectangle(290, 70, 10, 90), extent), (region.Window, region.Extent));
        Assert.Equal(PixelSamples.Create(10, 90, static at => new(at.X + 290f, at.Y + 70f, at.X - at.Y + 220f, 1f)), MemoryMarshal.Cast<float, Vector4>(region.Block).ToArray());
    }

    [Fact]
    public async Task AOneBitTiffStoresEachDotAcrossAWidthThatEndsInsideAByte() {
        PixelExtent extent = PixelExtent.Validated(11, 2).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, new PixelContent.Values(),
            PixelSamples.Fill(extent.Width, extent.Height, static at => at.X % 3 == at.Y ? Vector4.One : Vector4.UnitW));
        string path = await fixtures.PathAsync("screened.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Tiff(frame, OutputDepth.Bit, Alpha: false).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal((11, 2, 1), (report.Width, report.Height, report.BitsPerSample));
        double white = report.Pixels.Max();
        Assert.True(white > 0d);
        Assert.Equal(PixelSamples.Create(11, 2, static at => new(at.X % 3 == at.Y ? 1f : 0f)).Select(static sample => (double)sample.X), report.Pixels.Select(dot => dot / white));
    }

    // --- [STACKS]

    [Fact]
    public async Task EachPageOfAStackReadsAlone() {
        string path = await fixtures.PathAsync("stack.tif");
        using (Tiff tiff = Tiff.Open(path, "w")) {
            foreach (int page in Enumerable.Range(0, 3)) {
                Assert.True(tiff.SetField(TiffTag.IMAGEWIDTH, page + 1));
                Assert.True(tiff.SetField(TiffTag.IMAGELENGTH, 1));
                Assert.True(tiff.SetField(TiffTag.BITSPERSAMPLE, 8));
                Assert.True(tiff.SetField(TiffTag.SAMPLESPERPIXEL, 1));
                Assert.True(tiff.SetField(TiffTag.PHOTOMETRIC, Photometric.MINISBLACK));
                Assert.True(tiff.SetField(TiffTag.PLANARCONFIG, PlanarConfig.CONTIG));
                Assert.True(tiff.SetField(TiffTag.SOFTWARE, $"Scanner {page}"));
                Assert.True(tiff.WriteScanline([.. Enumerable.Repeat((byte)(51 * page), page + 1)], 0));
                Assert.True(tiff.WriteDirectory());
            }
        }

        CancellationToken cancellation = TestContext.Current.CancellationToken;
        ImageLocation third = new(path) { Page = 2 };

        Assert.Equal(3, await ImageFile.Open(path, static image => image.Pages).RunAsync(cancellation));
        Assert.Equal(Some("Scanner 2"), (await ImageFile.Metadata(third).RunAsync(cancellation)).Software);
        Assert.Equal(Enumerable.Repeat(new Vector4(0.4f, 0.4f, 0.4f, 1f), 3), MemoryMarshal.Cast<float, Vector4>((await ImageFile.Read(third).RunAsync(cancellation)).Block).ToArray());
        _ = await Expect.FailReasonAsync(ImageFile.Read(third with { Page = 3 }), ImagingReason.NoSamples);
    }

    [Fact]
    public async Task ABrokenStripLeavesTheRowsAroundItReadable() {
        PixelExtent extent = PixelExtent.Validated(300, 400).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.Linear(Gamut.StandardRgb)),
            PixelSamples.Fill(extent.Width, extent.Height, static at => new(at.X, at.Y, 1f, 1f)));
        string path = await fixtures.PathAsync("scratched.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await using (FileStream stream = File.Create(path))
            await new ImageFile.Tiff(frame, OutputDepth.Float32, Alpha: false).Write(FileMetadata.Empty, stream).RunAsync(cancellation);
        (long offset, int rows) = Strip(path, 1);
        await using (FileStream stream = File.OpenWrite(path)) {
            stream.Position = offset;
            await stream.WriteAsync(Enumerable.Repeat(byte.MaxValue, 16).ToArray(), cancellation);
        }

        PixelFrame read = await ImageFile.Read(path, partial: true).RunAsync(cancellation);

        Assert.Equal([new Rectangle(0, rows, extent.Width, rows)], read.Damage.Map(static held => held.Area));
        Assert.Equal((new Vector4(7f, rows - 1f, 1f, 1f), Vector4.Zero, new Vector4(7f, 2f * rows, 1f, 1f)), (read.View.Span[rows - 1, 7], read.View.Span[rows, 7], read.View.Span[2 * rows, 7]));
        _ = await Expect.FailReasonAsync(ImageFile.Read(path), ImagingReason.Damaged);

        static (long Offset, int Rows) Strip(string path, int strip) {
            using Tiff tiff = Tiff.Open(path, "r");
            return ((long)Assert.IsType<ulong[]>(tiff.GetField(TiffTag.STRIPOFFSETS)[0].Value)[strip], tiff.GetField(TiffTag.ROWSPERSTRIP)[0].ToInt());
        }
    }

    // --- [INKS]

    [Fact]
    public async Task InkPlatesKeepTheirNamesAndEachPlateReadsAlone() {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        Seq<(string Ink, float[] Coverage)> plates = [("Cyan", [0f, 0.25f, 0.5f, 1f]), ("Orange", [1f, 0.75f, 0f, 0.125f]), ("Weiß", [0.5f, 0.5f, 1f, 0f])];
        ImageFile file = new ImageFile.Separations(plates.Map(plate => new InkPlate(plate.Ink, new PixelFrame(Point.Empty, extent, extent, new PixelContent.Values(),
            PixelSamples.Fill(2, 2, at => new(new Vector3(plate.Coverage[at.Index]), 1f))))).Strict(), OutputDepth.Float32);
        string path = await fixtures.PathAsync("plates.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await file.Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        using (Tiff tiff = Tiff.Open(path, "r")) {
            Assert.Equal((3, (int)Photometric.SEPARATED, (int)PlanarConfig.SEPARATE, (int)InkSet.MULTIINK), (tiff.GetField(TiffTag.SAMPLESPERPIXEL)[0].ToInt(),
                tiff.GetField(TiffTag.PHOTOMETRIC)[0].ToInt(), tiff.GetField(TiffTag.PLANARCONFIG)[0].ToInt(), tiff.GetField(TiffTag.INKSET)[0].ToInt()));
            byte[] orange = new byte[tiff.StripSize()];
            Assert.Equal(orange.Length, tiff.ReadEncodedStrip(tiff.ComputeStrip(0, 1), orange, 0, orange.Length));
            Assert.Equal([1f, 0.75f, 0f, 0.125f], MemoryMarshal.Cast<byte, float>(orange).ToArray());
        }

        Assert.Equal(["Cyan", "Orange", "Weiß"], await ImageFile.Layers(path).RunAsync(cancellation), StringComparer.Ordinal);
        PixelFrame white = await ImageFile.Read(path, "Weiß", region: new Rectangle(1, 0, 1, 2)).RunAsync(cancellation);
        Assert.Equal([0.5f, 0.5f, 0.5f, 1f, 0f, 0f, 0f, 1f], white.Block.ToArray());
        _ = await Expect.FailReasonAsync(ImageFile.Read(path, "Magenta"), ImagingReason.NoSamples);
    }

    // --- [DNG]

    [Fact]
    public async Task DngWritesLinearRawAndConvertsFocalLengthToMillimeters() {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(Gamut.Acescg, new Transfer.Linear())),
            PixelSamples.Fill(extent.Width, extent.Height, static at => new(at.Index + 0.25f, -0.5f, 2f, 1f)));
        string path = await fixtures.PathAsync("camera.dng");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Dng(frame, "Camera", Some(1.5f), Some(UnitsNet.Length.FromInches(2d)), Some(2.8f))
                .Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        await using FileStream source = File.OpenRead(path);
        (TiffPhotometricInterpretation photometric, int bits, SampleFormat format, float focal, float aperture) = await TiffFiles.Opened(source, path, "r")
            .Map(static tiff => (
                (TiffPhotometricInterpretation)Assert.Single(tiff.GetField(TiffTag.PHOTOMETRIC)).ToInt(),
                Assert.Single(tiff.GetField(TiffTag.BITSPERSAMPLE)).ToInt(),
                (SampleFormat)Assert.Single(tiff.GetField(TiffTag.SAMPLEFORMAT)).ToInt(),
                Assert.Single(tiff.GetField(TiffTag.EXIF_FOCALLENGTH)).ToFloat(),
                Assert.Single(tiff.GetField(TiffTag.EXIF_FNUMBER)).ToFloat())).Bracket().RunAsync(cancellation);

        Assert.Equal((TiffPhotometricInterpretation.LinearRaw, 32, SampleFormat.IEEEFP), (photometric, bits, format));
        Assert.Equal(50.8f, focal, 1e-4f);
        Assert.Equal(2.8f, aperture, 1e-4f);
    }

    public static TheoryData<Option<float>, Option<UnitsNet.Length>, Option<float>> InvalidOptics { get; } = new() {
        { Some(float.PositiveInfinity), None, None },
        { None, Some(UnitsNet.Length.FromMillimeters(-1d)), None },
        { None, None, Some(-2f) },
    };

    [Theory]
    [MemberData(nameof(InvalidOptics), DisableDiscoveryEnumeration = true)]
    public async Task DngRefusesInvalidOpticsBeforeWritingAHeader(Option<float> exposure, Option<UnitsNet.Length> focalLength, Option<float> aperture) {
        PixelFrame frame = PixelFrame.Row([new(1.25f, -0.5f, 2f, 1f)],
            new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(Gamut.Acescg, new Transfer.Linear()))).ThrowIfFail();
        await using MemoryStream sink = new();

        _ = await Expect.FailReasonAsync(new ImageFile.Dng(frame, "Camera", exposure, focalLength, aperture).Write(FileMetadata.Empty, sink), ImagingReason.Range);
        Assert.Equal(0L, sink.Length);
    }

    [Fact]
    public async Task DngReopensInTheGamutItsColorMatrixStates() {
        Vector4[] samples = [new(0.25f, 0.5f, 2f, 1f), new(1f, 0f, 0.125f, 1f)];
        PixelFrame frame = PixelFrame.Row(samples, new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(Gamut.Rec2020, new Transfer.Linear()))).ThrowIfFail();
        string path = await fixtures.PathAsync("wide.dng");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Dng(frame, "Camera", None, None, None).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        PixelFrame reopened = await ImageFile.Read(path).RunAsync(cancellation);
        Vector4[] read = new Vector4[samples.Length];
        reopened.CopyTo(read, AlphaConvention.Straight);
        Assert.Equal(Some(Gamut.Rec2020), reopened.Content.Encoding.Map(static encoding => encoding.Gamut));
        Expect.Close(samples, read, 0f);
    }

    // --- [METADATA]

    [Fact]
    public async Task MetadataSurvivesARasterTheDecoderCannotIdentify() {
        string path = await fixtures.PathAsync("unidentified.tif");
        using (Tiff file = Tiff.Open(path, "w")) {
            Assert.True(file.SetField(TiffTag.IMAGEWIDTH, 1));
            Assert.True(file.SetField(TiffTag.IMAGELENGTH, 1));
            Assert.True(file.SetField(TiffTag.SAMPLESPERPIXEL, 5));
            Assert.True(file.SetField(TiffTag.PHOTOMETRIC, Photometric.MINISBLACK));
            Assert.True(file.SetField(TiffTag.PLANARCONFIG, PlanarConfig.CONTIG));
            Assert.True(file.SetField(TiffTag.SOFTWARE, "Press"));
            Assert.True(file.SetField(TiffTag.IMAGEDESCRIPTION, "Caption: North: winter\nfree text\nView: West"));
            Assert.True(file.SetField(TiffTag.XRESOLUTION, 100f));
            Assert.True(file.SetField(TiffTag.YRESOLUTION, 50f));
            Assert.True(file.SetField(TiffTag.RESOLUTIONUNIT, ResUnit.CENTIMETER));
            Assert.True(file.WriteScanline([0], 0));
        }

        _ = Assert.ThrowsAny<Exception>(() => SixLabors.ImageSharp.Image.Identify(path));

        FileMetadata metadata = await ImageFile.Metadata(path).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(Some("Press"), metadata.Software);
        Assert.Equal(Some(254d), metadata.Density);
        Assert.Equal(Map(("Caption", "North: winter"), ("View", "West")), metadata.Fields);
    }

    [Theory]
    [InlineData("", "West")]
    [InlineData("North: View", "West")]
    [InlineData("Caption", "first\nsecond")]
    [InlineData("Caption", "first\rsecond")]
    [InlineData("Caption", "first\u2028second")]
    [InlineData("Caption", "first\u0085second")]
    [InlineData("Caption", "first\fsecond")]
    [InlineData("Caption", "first\u2029second")]
    [InlineData("Cap\ntion", "West")]
    [InlineData("Cap\0tion", "West")]
    [InlineData("Caption", "first\0second")]
    public async Task TiffRefusesFieldsThatWouldSplitOrTerminateTheDescription(string key, string value) {
        PixelFrame frame = PixelFrame.Row([Vector4.One], new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb)).ThrowIfFail();
        await using MemoryStream sink = new();

        _ = await Expect.FailReasonAsync(
            new ImageFile.Tiff(frame, OutputDepth.UInt8, Alpha: false).Write(FileMetadata.Empty with { Fields = Map((key, value)) }, sink), ImagingReason.Malformed);
        Assert.Equal(0L, sink.Length);
    }

    [Fact]
    public async Task TiffKeepsColonsInDescriptionValues() {
        PixelFrame frame = PixelFrame.Row([Vector4.One], new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb)).ThrowIfFail();
        FileMetadata written = FileMetadata.Empty with { Fields = Map(("Caption", "North: winter"), ("View", "West")) };
        string path = await fixtures.PathAsync("fields.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Tiff(frame, OutputDepth.UInt8, Alpha: false).Write(written, stream).RunAsync(cancellation);

        using (Tiff tiff = Tiff.Open(path, "r"))
            Assert.Equal(["Caption: North: winter", "View: West"],
                tiff.GetField(TiffTag.IMAGEDESCRIPTION)[0].ToString().TrimEnd('\0').Split('\n').Order(StringComparer.Ordinal), StringComparer.Ordinal);

        Assert.Equal(written.Fields, (await ImageFile.Metadata(path).RunAsync(cancellation)).Fields);
    }
}
