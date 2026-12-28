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
    private static readonly PixelContent.Colors s_linear = new(AlphaConvention.Opaque, ColorEncoding.Linear(Gamut.StandardRgb));

    // --- [SAMPLES]

    [Fact]
    public async Task CroppedTiffStoresStraightRgbaAtSixteenBits() {
        PixelFrame frame = new(new Point(1, 1), PixelExtent.Validated(2, 1).ThrowIfFail(), PixelExtent.Validated(4, 3).ThrowIfFail(),
            new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb), PixelSamples.Fill(new Vector4[] { new(0.75f, 0.5f, 0.25f, 0.125f), new(1f / 65536f, 0.875f, 0.0625f, 0f) }));
        string path = await fixtures.PathAsync("crop.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.Tiff(frame, OutputDepth.UInt16, Alpha: true).Save(path, FileMetadata.Empty).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: true, cancellation);
        Assert.Equal((4, 3, 16, 1, "uint16"), (report.Width, report.Height, report.BitsPerSample, report.UnassociatedAlpha, report.Dtype));
        Assert.Equal(["R", "G", "B", "A"], report.ChannelNames);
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
        string path = await fixtures.PathAsync("packed.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.Tiff(new PixelFrame(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight), PixelSamples.Fill(samples)), depth, Alpha: false)
            .Save(path, FileMetadata.Empty).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal((bits, dtype), (report.BitsPerSample, report.Dtype));
        double[] expected = [.. samples.SelectMany(static pixel => new double[] { pixel.X, pixel.Y, pixel.Z })];
        Assert.Equal(expected, report.Pixels, (wanted, stored) => double.Abs(wanted - stored / scale) <= tolerance);
    }

    [Fact]
    public async Task AOneBitTiffStoresEachDotAcrossAWidthThatEndsInsideAByte() {
        PixelExtent extent = PixelExtent.Validated(11, 2).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, new PixelContent.Values(),
            PixelSamples.Fill(extent.Width, extent.Height, static at => at.X % 3 == at.Y ? Vector4.One : Vector4.UnitW));
        string path = await fixtures.PathAsync("screened.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.Tiff(frame, OutputDepth.Bit, Alpha: false).Save(path, FileMetadata.Empty).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal((11, 2, 1), (report.Width, report.Height, report.BitsPerSample));
        double white = report.Pixels.Max();
        Assert.True(white > 0d);
        Assert.Equal(Enumerable.Range(0, 22).Select(static at => at % 11 % 3 == at / 11 ? 1d : 0d), report.Pixels.Select(dot => dot / white));
    }

    // --- [LAYOUTS]

    private static byte[] Bytes<T>(params ReadOnlySpan<T> samples) where T : unmanaged => MemoryMarshal.AsBytes(samples).ToArray();

    private static void State(Tiff tiff, params (TiffTag Tag, object[] Values)[] stated) {
        (TiffTag Tag, object[] Values)[] fields = [
            (TiffTag.IMAGEWIDTH, [1]), (TiffTag.IMAGELENGTH, [1]), (TiffTag.BITSPERSAMPLE, [32]), (TiffTag.SAMPLEFORMAT, [SampleFormat.IEEEFP]),
            (TiffTag.SAMPLESPERPIXEL, [3]), (TiffTag.PHOTOMETRIC, [Photometric.RGB]), (TiffTag.PLANARCONFIG, [PlanarConfig.CONTIG]), .. stated,
        ];
        Assert.All(fields, field => Assert.True(tiff.SetField(field.Tag, field.Values)));
    }

    public static TheoryData<int, Photometric, byte[][], float[]> Layouts => new() {
        { 16, Photometric.RGB, [Bytes((Half)0.25f, (Half)0.5f, (Half)0.75f, (Half)1f, (Half)0.125f, (Half)0.375f)], [0.25f, 0.5f, 0.75f, 1f, 1f, 0.125f, 0.375f, 1f] },
        { 32, Photometric.RGB, [Bytes(0.25f, 0.5f, 0.75f, 1f, 0.125f, 0.375f)], [0.25f, 0.5f, 0.75f, 1f, 1f, 0.125f, 0.375f, 1f] },
        { 64, Photometric.RGB, [Bytes(0.25d, 0.5d, 0.75d, 1d, 0.125d, 0.375d)], [0.25f, 0.5f, 0.75f, 1f, 1f, 0.125f, 0.375f, 1f] },
        { 32, Photometric.RGB, [Bytes(0.25f, 1f), Bytes(0.5f, 0.125f), Bytes(0.75f, 0.375f)], [0.25f, 0.5f, 0.75f, 1f, 1f, 0.125f, 0.375f, 1f] },
        { 32, Photometric.MINISBLACK, [Bytes(0.25f, 0.75f)], [0.25f, 0.25f, 0.25f, 1f, 0.75f, 0.75f, 0.75f, 1f] },
    };

    [Theory]
    [MemberData(nameof(Layouts), DisableDiscoveryEnumeration = true)]
    public async Task FloatingSamplesReadAtAnyPrecisionInOnePlaneOrSeveral(int bits, Photometric photometric, byte[][] planes, float[] expected) {
        string path = await fixtures.PathAsync("samples.tif");
        using (Tiff tiff = Tiff.Open(path, "w")) {
            State(tiff, (TiffTag.IMAGEWIDTH, [2]), (TiffTag.BITSPERSAMPLE, [bits]), (TiffTag.PHOTOMETRIC, [photometric]), (TiffTag.SAMPLESPERPIXEL, [photometric is Photometric.RGB ? 3 : 1]),
                (TiffTag.PLANARCONFIG, [planes.Length > 1 ? PlanarConfig.SEPARATE : PlanarConfig.CONTIG]), (TiffTag.ROWSPERSTRIP, [1]));
            Assert.All(planes.Index(), plane => Assert.True(tiff.WriteScanline(plane.Item, 0, (short)plane.Index)));
        }

        Assert.Equal(expected, (await ImageFile.Read(path).RunAsync(TestContext.Current.CancellationToken)).Block.ToArray());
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
        float[] samples = [.. new[] { 0.25f, 0.125f, 0.0625f, 0.5f, 0.25f }.Take(3 + int.Max(1, extras.Length))];
        using (Tiff tiff = Tiff.Open(path, "w")) {
            State(tiff, (TiffTag.SAMPLESPERPIXEL, [samples.Length]));
            if (extras.Length > 0)
                Assert.True(tiff.SetField(TiffTag.EXTRASAMPLES, extras.Length, extras.Select(static kind => (short)kind).ToArray()));
            Assert.True(tiff.WriteScanline(Bytes<float>(samples), 0));
        }

        Vector4[] straight = new Vector4[1];
        (await ImageFile.Read(path).RunAsync(TestContext.Current.CancellationToken)).CopyTo(straight, AlphaConvention.Straight);
        Assert.Equal([new(expected)], straight);
    }

    [Fact]
    public async Task FloatingTiffKeepsCoordinatesAndHighlightsInPartialEdgeTiles() {
        string path = await fixtures.PathAsync("tiled.tif");
        using (Tiff tiff = Tiff.Open(path, "w")) {
            State(tiff, (TiffTag.IMAGEWIDTH, [18]), (TiffTag.IMAGELENGTH, [17]), (TiffTag.TILEWIDTH, [16]), (TiffTag.TILELENGTH, [16]));
            Assert.All(from top in Enumerable.Sequence(0, 16, 16) from left in Enumerable.Sequence(0, 16, 16) select (Left: left, Top: top),
                tile => Assert.True(tiff.WriteTile(Bytes<float>([.. Enumerable.Range(0, 256).SelectMany(at => new[] { tile.Left + at % 16, tile.Top + at / 16, 0.5f })]),
                    tile.Left, tile.Top, 0, 0) > 0));
        }

        PixelFrame tiled = await ImageFile.Read(path).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal((18, 17), (tiled.Size.Width, tiled.Size.Height));
        Assert.Equal(PixelSamples.Create(18, 17, static at => new(at.X, at.Y, 0.5f, 1f)), MemoryMarshal.Cast<float, Vector4>(tiled.Block).ToArray());
    }

    [Fact]
    public async Task EachPageOfAStackReadsAlone() {
        string path = await fixtures.PathAsync("stack.tif");
        using (Tiff tiff = Tiff.Open(path, "w")) {
            foreach (int page in Enumerable.Range(0, 3)) {
                State(tiff, (TiffTag.IMAGEWIDTH, [page + 1]), (TiffTag.BITSPERSAMPLE, [8]), (TiffTag.SAMPLEFORMAT, [SampleFormat.UINT]), (TiffTag.SAMPLESPERPIXEL, [1]),
                    (TiffTag.PHOTOMETRIC, [Photometric.MINISBLACK]), (TiffTag.SOFTWARE, [$"Scanner {page}"]));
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
    public async Task ABrokenStripIsNamedAndEveryRegionClearOfItReadsWhole() {
        PixelExtent extent = PixelExtent.Validated(300, 400).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, s_linear, PixelSamples.Fill(extent.Width, extent.Height, static at => new(at.X, at.Y, 1f, 1f)));
        string path = await fixtures.PathAsync("scratched.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await new ImageFile.Tiff(frame, OutputDepth.Float32, Alpha: false).Save(path, FileMetadata.Empty).RunAsync(cancellation);
        (long offset, int rows) = Strip(path, 1);
        await using (FileStream stream = File.OpenWrite(path)) {
            stream.Position = offset;
            await stream.WriteAsync(Enumerable.Repeat(byte.MaxValue, 16).ToArray(), cancellation);
        }

        PixelFrame read = await ImageFile.Read(path, partial: true).RunAsync(cancellation);
        PixelFrame below = await ImageFile.Read(path, region: new Rectangle(290, 2 * rows + 6, 40, 9)).RunAsync(cancellation);

        Assert.Equal([new Rectangle(0, rows, extent.Width, rows)], read.Damage.Map(static held => held.Area));
        Assert.Equal((new Vector4(7f, rows - 1f, 1f, 1f), Vector4.Zero, new Vector4(7f, 2f * rows, 1f, 1f)), (read.View.Span[rows - 1, 7], read.View.Span[rows, 7], read.View.Span[2 * rows, 7]));
        Assert.Equal((new Rectangle(290, 2 * rows + 6, 10, 9), extent), (below.Window, below.Extent));
        Assert.Equal(PixelSamples.Create(10, 9, at => new(at.X + 290f, at.Y + 2f * rows + 6f, 1f, 1f)), MemoryMarshal.Cast<float, Vector4>(below.Block).ToArray());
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
        string path = await fixtures.PathAsync("plates.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.Separations(plates.Map(plate => new InkPlate(plate.Ink, new PixelFrame(Point.Empty, extent, extent, new PixelContent.Values(),
            PixelSamples.Fill(2, 2, at => new(new Vector3(plate.Coverage[at.Index]), 1f))))).Strict(), OutputDepth.Float32).Save(path, FileMetadata.Empty).RunAsync(cancellation);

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
    public async Task ADngHoldsLinearLightWithItsOpticsAndReopensInTheGamutItsMatrixStates() {
        Vector4[] samples = [new(0.25f, -0.5f, 2f, 1f), new(1f, 0f, 0.125f, 1f)];
        PixelFrame frame = PixelFrame.Row(samples, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Linear(Gamut.Rec2020))).ThrowIfFail();
        string path = await fixtures.PathAsync("camera.dng");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.Dng(frame, "Camera", Some(1.5f), Some(UnitsNet.Length.FromInches(2d)), Some(2.8f)).Save(path, FileMetadata.Empty).RunAsync(cancellation);

        await using FileStream source = File.OpenRead(path);
        (int[] layout, float[] optics, float[] matrix) = await TiffFiles.Opened(source, path, "r").Map(static tiff => (
            new[] { TiffTag.PHOTOMETRIC, TiffTag.BITSPERSAMPLE, TiffTag.SAMPLEFORMAT }.Select(tag => tiff.GetField(tag)[0].ToInt()).ToArray(),
            new[] { TiffTag.EXIF_FOCALLENGTH, TiffTag.EXIF_FNUMBER }.Select(tag => tiff.GetField(tag)[0].ToFloat()).ToArray(),
            tiff.GetField(TiffTag.COLORMATRIX1)[1].ToFloatArray())).Bracket().RunAsync(cancellation);
        Assert.Equal([(int)TiffPhotometricInterpretation.LinearRaw, 32, (int)SampleFormat.IEEEFP], layout);
        Expect.Close([50.8f, 2.8f], optics, 1e-4f);
        Expect.Close([1.7167f, -0.3557f, -0.2534f, -0.6667f, 1.6165f, 0.0158f, 0.0176f, -0.0428f, 0.9421f], matrix, 1e-3f);
        PixelFrame reopened = await ImageFile.Read(path).RunAsync(cancellation);
        Vector4[] read = new Vector4[samples.Length];
        reopened.CopyTo(read, AlphaConvention.Straight);
        Assert.Equal(Some(Gamut.Rec2020), reopened.Content.Encoding.Map(static encoding => encoding.Gamut));
        Assert.Equal(samples, read);
    }

    // --- [METADATA]

    [Fact]
    public async Task ADescriptionByAnotherProgramGivesItsFieldsAndDotsPerCentimeterReadPerInch() {
        string path = await fixtures.PathAsync("press.tif");
        using (Tiff tiff = Tiff.Open(path, "w")) {
            State(tiff, (TiffTag.SOFTWARE, ["Press"]), (TiffTag.IMAGEDESCRIPTION, ["Caption: North: winter\nfree text\nView: West"]),
                (TiffTag.XRESOLUTION, [100f]), (TiffTag.YRESOLUTION, [50f]), (TiffTag.RESOLUTIONUNIT, [ResUnit.CENTIMETER]));
            Assert.True(tiff.WriteScanline(Bytes(0f, 0f, 0f), 0));
        }

        Assert.Equal(new FileMetadata(Some("Press"), None, Some(254d), Map(("Caption", "North: winter"), ("View", "West"))),
            await ImageFile.Metadata(path).RunAsync(TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task FieldsAreWrittenALineEachIntoTheDescriptionOtherProgramsRead() {
        PixelFrame frame = PixelFrame.Row([Vector4.One], s_linear).ThrowIfFail();
        string path = await fixtures.PathAsync("fields.tif");

        await new ImageFile.Tiff(frame, OutputDepth.UInt8, Alpha: false).Save(path, FileMetadata.Empty with { Fields = Map(("Caption", "North: winter"), ("View", "West")) })
            .RunAsync(TestContext.Current.CancellationToken);

        using Tiff tiff = Tiff.Open(path, "r");
        Assert.Equal("Caption: North: winter\nView: West", tiff.GetField(TiffTag.IMAGEDESCRIPTION)[0].ToString().TrimEnd('\0'));
    }
}
