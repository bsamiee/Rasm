using System.Buffers.Binary;
using System.Globalization;
using System.Numerics;
using System.Text;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Testing;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.PixelFormats;
using TinyEXR;
using Xunit;

namespace Rasm.Imaging.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LutFormatTests(Fixtures fixtures) {

    // --- [CUBE]

    [Fact]
    public async Task AShapedCubeReadsItsOwnDomainForEachStage() {
        string path = await fixtures.PathAsync("shaped" + LutFormat.Cube.Extension.ToUpperInvariant());
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await File.WriteAllTextAsync(path, """
            LUT_1D_SIZE 2
            LUT_3D_SIZE 2
            LUT_1D_INPUT_RANGE -2 4
            LUT_3D_INPUT_RANGE -1 3
            -1 -0.5 0
            1 2 3
            0 0 0
            1 0 0
            0 2 0
            1 2 0
            0 0 3
            1 0 3
            0 2 3
            1 2 3
            """, cancellation);

        ColorTransform transform = await LutFormat.Read(path).RunAsync(cancellation);

        Assert.Collection(transform.Steps,
            static step => {
                Lut1D shaper = Assert.IsType<ColorTransform.ChannelCurve>(step).Table;
                Assert.Equal(new Vector3(-2f), shaper.DomainMinimum);
                Assert.Equal(new Vector3(4f), shaper.DomainMaximum);
                Expect.Close([-1f, -0.5f, 0f, 1f, 2f, 3f], shaper.Data, 0f);
            },
            static step => {
                Lut3D lattice = Assert.IsType<ColorTransform.Cube>(step).Lattice;
                Assert.Equal(new Vector3(-1f), lattice.DomainMinimum);
                Assert.Equal(new Vector3(3f), lattice.DomainMaximum);
                Expect.Close([0, 0, 0, 1, 0, 0, 0, 2, 0, 1, 2, 0, 0, 0, 3, 1, 0, 3, 0, 2, 3, 1, 2, 3], lattice.Data, 0f);
            });
    }

    public static TheoryData<string, ImagingReason> InvalidCubeRows { get; } = new() {
        { "0 0 0\n1 1 1", ImagingReason.Missing },
        { "LUT_1D_SIZE 3\n0 0 0\n1 1 1", ImagingReason.Miscounted },
        { "LUT_1D_SIZE 2\nLUT_1D_SIZE 2\n0 0 0\n1 1 1", ImagingReason.Malformed },
    };

    [Theory]
    [MemberData(nameof(InvalidCubeRows), DisableDiscoveryEnumeration = true)]
    public void CubeRefusesAmbiguousOrIncompleteTableDeclarations(string file, ImagingReason reason) => Expect.FailedReason(LutFormat.Cube.Decode(Encoding.UTF8.GetBytes(file)), reason);

    [Theory]
    [InlineData("\n", "\n")]
    [InlineData("\r", "\r")]
    [InlineData("\r\n", "\r\n")]
    [InlineData("\r\n", "\r")]
    [InlineData("\r", "\r\n")]
    public void AMalformedLineIsNumberedAcrossEveryBreakConvention(string first, string second)
        => Assert.Equal(Some(3), Expect.FailedReason(LutFormat.Cube.Decode(Encoding.UTF8.GetBytes($"TITLE \"t\"{first}LUT_3D_SIZE 2{second}BOGUS 1{second}")),
            ImagingReason.Malformed).Index);

    [Fact]
    public async Task FileReadDistinguishesAnUnrecognizedFormatFromAnUnreadableFile() {
        string unfamiliar = await fixtures.PathAsync("table.unsupported");
        string absent = await fixtures.PathAsync("absent" + LutFormat.Cube.Extension);
        await File.WriteAllTextAsync(unfamiliar, "LUT_1D_SIZE 2\n0 0 0\n1 1 1", TestContext.Current.CancellationToken);

        _ = await Expect.FailReasonAsync(LutFormat.Read(unfamiliar), ImagingReason.UnknownFormat);
        _ = await Expect.FailReasonAsync(LutFormat.Read(absent), ImagingReason.Unreadable);
    }

    // --- [SPI]

    [Fact]
    public void Spi1dReadsBothStoredComponentsWithoutRepeatingThemIntoBlue() {
        ColorTransform curve = LutFormat.Spi1d.Decode("""
            Version 1
            From -1 3
            Length 2
            Components 2
            {
            -0.125 1.5
            1.25 0.375
            }
            """u8.ToArray()).ThrowIfFail();

        Lut1D table = Assert.IsType<ColorTransform.ChannelCurve>(curve).Table;
        Assert.Equal(new Vector3(-1f), table.DomainMinimum);
        Assert.Equal(new Vector3(3f), table.DomainMaximum);
        Expect.Close([-0.125f, 1.5f, 0f, 1.25f, 0.375f, 0f], table.Data, 0f);
    }

    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    public void Spi3dRefusesAnUnfilledVertexEvenWhenTheRecordCountIsCorrect(int lastRed)
        => Expect.FailedReason(LutFormat.Spi3d.Decode(Encoding.UTF8.GetBytes(string.Create(CultureInfo.InvariantCulture, $"""
            SPILUT 1.0
            3 3
            2 2 2
            1 1 1 1 1 1
            0 0 1 0 0 1
            1 0 0 1 0 0
            0 1 0 0 1 0
            1 1 0 1 1 0
            1 0 1 1 0 1
            0 1 1 0 1 1
            {lastRed} 0 0 0 0 0
            """))), ImagingReason.Malformed);

    [Fact]
    public void SpiMatrixScalesOnlyOffsetsFromSixteenBitSignal() {
        ColorTransform decoded = LutFormat.SpiMatrix.Decode("""
            0 1 0 32767.5
            0 0 2 -16383.75
            3 0 0 8191.875
            """u8.ToArray()).ThrowIfFail();

        Matrix4x4 matrix = Assert.IsType<ColorTransform.Affine>(decoded).Matrix;
        Assert.Equal(new Vector3(0.75f, 1.25f, 1.625f), Vector3.Transform(new Vector3(0.5f, 0.25f, 0.75f), matrix));
    }

    [Fact]
    public void SpiMatrixRefusesARowItCannotReadAtItsLine()
        => Assert.Equal(Some(2), Expect.FailedReason(LutFormat.SpiMatrix.Decode("""
            1 0 0 0
            0 1-2 0 5
            0 0 1 0
            """u8.ToArray()), ImagingReason.Malformed).Index);

    [Fact]
    public void SpiMatrixRefusesAFourthRow()
        => _ = Expect.FailedReason(LutFormat.SpiMatrix.Decode("""
            1 0 0 0
            0 1 0 0
            0 0 1 0
            0 0 0 1
            """u8.ToArray()), ImagingReason.Miscounted);

    // --- [LATTICES]

    [Fact]
    public void CineSpaceLinearPrelutsUseTheirChannelDomainsAtTheLatticeBoundary() {
        ColorTransform decoded = LutFormat.CineSpace.Decode("""
            CSPLUTV100
            3D
            2
            -1 1
            0 1
            2
            1 3
            0 0.5
            2
            1 3
            0.5 1
            2 2 2
            0 0 0
            1 0 0
            0 1 0
            1 1 0
            0 0 1
            1 0 1
            0 1 1
            1 1 1
            """u8.ToArray()).ThrowIfFail();

        Lut3D lattice = Assert.IsType<ColorTransform.Cube>(decoded).Lattice;
        Assert.Equal(new Vector3(-1f, 1f, -1f), lattice.DomainMinimum);
        Assert.Equal(new Vector3(1f, 5f, 3f), lattice.DomainMaximum);
    }

    [Fact]
    public void IntegerMeshPreservesANonlinearInputShaper() {
        string rows = string.Join('\n',
            from red in Enumerable.Range(0, 5)
            from green in Enumerable.Range(0, 5)
            from blue in Enumerable.Range(0, 5)
            select string.Create(CultureInfo.InvariantCulture, $"{(red * 4095 + 2) / 4} {(green * 4095 + 2) / 4} {(blue * 4095 + 2) / 4}"));
        ColorTransform decoded = LutFormat.Autodesk.Decode(Encoding.UTF8.GetBytes($"""
            3DMESH
            Mesh 2 12
            0 64 256 576 1023
            {rows}
            LUT8
            gamma 1.0
            """)).ThrowIfFail();

        Lut1D shaper = Assert.IsType<ColorTransform.ChannelCurve>(decoded.Steps[0]).Table;
        Expect.Close([256f / 1023f, 256f / 1023f, 256f / 1023f], shaper.Data.Slice(6, 3), 1e-6f);
    }

    [Theory]
    [InlineData(2)]
    [InlineData(3)]
    public void AutodeskMeshOfTwoOrThreeEntriesReadsItsShaperRowApartFromTheLattice(int size) {
        int[] codes = [.. Enumerable.Range(0, size).Select(level => (int)double.Round(level * 1023d / (size - 1), MidpointRounding.ToEven))];
        string text = string.Join('\n', (from red in codes from green in codes from blue in codes
                                         select string.Create(CultureInfo.InvariantCulture, $"{red} {green} {blue}")).Prepend(string.Join(' ', codes)));

        ColorTransform decoded = LutFormat.Autodesk.Decode(Encoding.UTF8.GetBytes(text)).ThrowIfFail();

        Lut3D lattice = Assert.IsType<ColorTransform.Cube>(Assert.Single(decoded.Steps)).Lattice;
        Assert.Equal(size, lattice.Size);
        Expect.Close([.. from blue in codes from green in codes from red in codes from code in new[] { red, green, blue } select code / 1023f], lattice.Data, 1e-6f);
    }

    [Fact]
    public async Task SquareLookupImageReopensAsARedFastestVolume() {
        using Image<Rgb24> image = new(8, 8);
        image[1, 2] = new Rgb24(17, 85, 255);
        await using MemoryStream stream = new();
        await image.SaveAsPngAsync(stream, TestContext.Current.CancellationToken);

        ColorTransform decoded = LutFormat.Hald.Decode(stream.ToArray()).ThrowIfFail();

        Lut3D lattice = Assert.IsType<ColorTransform.Cube>(decoded).Lattice;
        Assert.Equal(4, lattice.Size);
        (int red, int green, int blue) = (1, 0, 1);
        int row = red + lattice.Size * (green + lattice.Size * blue);
        Expect.Close([17f / 255f, 85f / 255f, 1f], lattice.Data.Slice(3 * row, 3), 1e-6f);
    }

    // --- [VOLUMES]

    private static readonly float[] s_volume = [.. from blue in Enumerable.Range(0, 2) from green in Enumerable.Range(0, 2) from red in Enumerable.Range(0, 2)
                                                   from value in new[] { red, green / 3f, blue / 5f } select value];

    private static string Rows(bool redFirst, float white, bool numbered = false)
        => string.Join('\n', Enumerable.Range(0, 8).Select(row => {
            (int first, int last) = (row % 2, row / 4);
            (int red, int blue) = redFirst ? (first, last) : (last, first);
            string colors = string.Create(CultureInfo.InvariantCulture, $"{red * white} {row / 2 % 2 * white / 3f} {blue * white / 5f}");
            return numbered ? string.Create(CultureInfo.InvariantCulture, $"{row} {colors}") : colors;
        }));

    public static TheoryData<LutFormat, string, string> Volumes { get; } = new() {
        { LutFormat.Itx, "LUT_3D_SIZE 2\n\n", Rows(redFirst: true, 1f) },
        { LutFormat.PanasonicVlt, "# panasonic vlt file version 1.0\n# source vlt file \"look\"\nLUT_3D_SIZE 2\n\n", Rows(redFirst: true, 4095f) },
        { LutFormat.DaVinciDat, "3DLUTSIZE 2\n\n", Rows(redFirst: false, 1f) },
        { LutFormat.PandoraM3d, "channel 3d\nin 8\nout 65536\nformat lut\nvalues red green blue\n", Rows(redFirst: false, 65535f, numbered: true) },
        { LutFormat.PandoraMga, "channel 3d\nin 8\nout 65536\nformat lut\nvalues red green blue\n", Rows(redFirst: false, 65535f, numbered: true) },
        { LutFormat.NukeVectorField, "#Inventor V2.1 ascii\ngrid_size 2 2 2\nglobal_transform 0.5 0 0 0 0 0.5 0 0 0 0 0.5 0 0 0 0 1\ndata\n", Rows(redFirst: false, 1f) },
        { LutFormat.Truelight, "# Truelight Cube v2.0\n# lutLength 2\n# iDims 3\n# oDims 3\n# width 2 2 2\n\n# InputLUT\n0 0 0\n1 1 1\n\n# Cube\n", $"{Rows(redFirst: true, 1f)}\n\n# end\n" },
        { LutFormat.Houdini, "Version\t2\nFormat\tany\nType\t3D\nFrom\t0 1\nTo\t0 1\nBlack\t0\nWhite\t1\nLength\t2\nLUT:\n{\n", $"{Rows(redFirst: true, 1f)}\n}}\n" },
    };

    [Theory]
    [MemberData(nameof(Volumes), DisableDiscoveryEnumeration = true)]
    public async Task AVolumeReadsAndWritesInTheValueOrderAndScaleOfItsFormat(LutFormat format, string head, string rows) {
        ColorTransform decoded = format.Decode(Encoding.UTF8.GetBytes(head + rows)).ThrowIfFail();
        await using MemoryStream stream = new();
        await format.Encode(new ColorTransform.Cube(Lut3D.From(2, s_volume, Vector3.Zero, Vector3.One).ThrowIfFail(), LutInterpolation.Tetrahedral), "look", FileMetadata.Empty)
            .ThrowIfFail()(stream).RunAsync(TestContext.Current.CancellationToken);

        Expect.Close(s_volume, Assert.IsType<ColorTransform.Cube>(Assert.Single(decoded.Steps)).Lattice.Data, 1e-6f);
        Assert.StartsWith(head, Encoding.UTF8.GetString(stream.ToArray()), StringComparison.Ordinal);
        ColorTransform reopened = format.Decode(stream.ToArray()).ThrowIfFail();
        Expect.Close(s_volume, Assert.IsType<ColorTransform.Cube>(Assert.Single(reopened.Steps)).Lattice.Data, 1e-6f);
    }

    [Fact]
    public void NukeScalesItsTransformByTheGridSizeBeforeTheVolume() {
        ColorTransform decoded = LutFormat.NukeVectorField.Decode(Encoding.UTF8.GetBytes(
            $"#Inventor V2.1 ascii\ngrid_size 2 2 2\nglobal_transform 1 0 0 0  0 1 0 0  0 0 1 0  0 0 0 1\ndata\n{Rows(redFirst: false, 1f)}")).ThrowIfFail();

        Assert.Equal(Matrix4x4.CreateScale(2f), Assert.IsType<ColorTransform.Affine>(decoded.Steps[0]).Matrix);
        Assert.IsType<ColorTransform.Cube>(decoded.Steps[1]);
    }

    [Fact]
    public void PandoraRefusesRowsOutOfTheirNumberedOrder()
        => Expect.FailedReason(LutFormat.PandoraM3d.Decode(Encoding.UTF8.GetBytes(
            $"channel 3d\nin 8\nout 256\nformat lut\nvalues red green blue\n{Rows(redFirst: false, 255f, numbered: true).Replace("\n3 ", "\n9 ", StringComparison.Ordinal)}")),
            ImagingReason.Malformed);

    [Fact]
    public void TruelightStoresItsInputCurveInStepsOfTheCube() {
        string cube = string.Join('\n', Enumerable.Repeat("0.5 0.5 0.5", 27));
        ColorTransform decoded = LutFormat.Truelight.Decode(Encoding.UTF8.GetBytes(
            $"# Truelight Cube v2.0\n# a note\n# lutLength 3\n# iDims 3\n# oDims 3\n# width 3 3 3\n\n# InputLUT\n0 0 0\n0.5 1 1.5\n2 2 2\n\n# Cube\n{cube}\n\n# end\n")).ThrowIfFail();

        Expect.Close([0f, 0f, 0f, 0.25f, 0.5f, 0.75f, 1f, 1f, 1f], Assert.IsType<ColorTransform.ChannelCurve>(decoded.Steps[0]).Table.Data, 0f);
        Assert.Equal(3, Assert.IsType<ColorTransform.Cube>(decoded.Steps[1]).Lattice.Size);
    }

    [Theory]
    [InlineData("<look><LUT><size>\"2\"</size><data>\"{0}\"</data></LUT></look>", true)]
    [InlineData("<look><mask><name>face</name></mask><LUT><size>\"2\"</size><data>\"{0}\"</data></LUT></look>", false)]
    public void AnIridasLookHoldsLittleEndianFloatsAndRefusesAMaskedOne(string document, bool readable) {
        string words = string.Join("\n      ", s_volume.Select(static value => Convert.ToHexString(BitConverter.GetBytes(BitConverter.IsLittleEndian ? value : BitConverter.Int32BitsToSingle(
            BinaryPrimitives.ReverseEndianness(BitConverter.SingleToInt32Bits(value)))))));
        Fin<ColorTransform> decoded = LutFormat.IridasLook.Decode(Encoding.UTF8.GetBytes(document.Replace("{0}", words, StringComparison.Ordinal)));

        if (readable) Expect.Close(s_volume, Assert.IsType<ColorTransform.Cube>(decoded.ThrowIfFail()).Lattice.Data, 0f);
        else _ = Expect.FailedReason(decoded, ImagingReason.Unsupported);
    }

    // --- [LUT]

    [Fact]
    public async Task ALutExtensionReadsBothAHoudiniCurveAndADiscreetTable() {
        string houdini = await fixtures.PathAsync("houdini.lut");
        string discreet = await fixtures.PathAsync("discreet.lut");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await File.WriteAllTextAsync(houdini, "Version\t1\nFormat\tany\nType\tC\nFrom\t-1 3\nTo\t0 1\nBlack\t0\nWhite\t1\nLength\t3\nLUT:\nRGB {\n\t0\n\t0.25 1\n}\n", cancellation);
        await File.WriteAllTextAsync(discreet, "# film to video\nLUT: 3 2 256\n\n0\n255\n51\n204\n102\n153\n", cancellation);

        Lut1D curve = Assert.IsType<ColorTransform.ChannelCurve>(await LutFormat.Read(houdini).RunAsync(cancellation)).Table;
        Lut1D table = Assert.IsType<ColorTransform.ChannelCurve>(await LutFormat.Read(discreet).RunAsync(cancellation)).Table;

        Assert.Equal((new Vector3(-1f), new Vector3(3f)), (curve.DomainMinimum, curve.DomainMaximum));
        Expect.Close([0f, 0f, 0f, 0.25f, 0.25f, 0.25f, 1f, 1f, 1f], curve.Data, 0f);
        Expect.Close([0f, 0.2f, 0.4f, 1f, 0.8f, 0.6f], table.Data, 1e-6f);
    }

    [Fact]
    public void HoudiniPlacesItsCurveBeforeTheCube() {
        ColorTransform decoded = LutFormat.Houdini.Decode(Encoding.UTF8.GetBytes(
            $"Version 3\nFormat any\nType 3D+1D\nFrom 0 2\nTo 0 1\nBlack 0\nWhite 1\nLength 2 3\nLUT:\nPre {{\n0\n0.75\n1\n}}\n3D {{\n{Rows(redFirst: true, 1f)}\n}}\n")).ThrowIfFail();

        Lut1D shaper = Assert.IsType<ColorTransform.ChannelCurve>(decoded.Steps[0]).Table;
        Assert.Equal(new Vector3(2f), shaper.DomainMaximum);
        Expect.Close([0.75f, 0.75f, 0.75f], shaper.Data.Slice(3, 3), 0f);
        Expect.Close(s_volume, Assert.IsType<ColorTransform.Cube>(decoded.Steps[1]).Lattice.Data, 1e-6f);
    }

    [Theory]
    [InlineData("LUT: 1 2 65536f", 2, 15_360, 1f)]
    [InlineData("LUT: 1 2 65536f", 2, 16_384, 2f)]
    [InlineData("LUT: 1 2 65536", 2, 65_535, 1f)]
    [InlineData("LUT: 1 2 1024", 2, 1023, 1f)]
    [InlineData("LUT: 1 256", 256, 255, 1f)]
    [InlineData("LUT: 1 256", 256, 15_360, 1f)]
    [InlineData("LUT: 1 256", 256, 65_535, 1f)]
    [InlineData("# one table alone", 256, 255, 1f)]
    public void ADiscreetTableReadsItsCodesAtTheDepthItStatesOrReaches(string head, int length, int code, float expected) {
        string rows = string.Join('\n', Enumerable.Repeat("0", length - 1).Append(code.ToString(CultureInfo.InvariantCulture)));

        Lut1D table = Assert.IsType<ColorTransform.ChannelCurve>(LutFormat.Discreet.Decode(Encoding.UTF8.GetBytes($"{head}\n{rows}\n")).ThrowIfFail()).Table;

        Expect.Close([expected, expected, expected], table.Data[^3..], 0f);
    }

    [Fact]
    public async Task ADiscreetTableWritesLightAboveWhiteAsHalfCodes() {
        float[] rows = [.. Enumerable.Range(0, 256).SelectMany(static row => new[] { row / 255f, row / 51f, 0f })];
        await using MemoryStream stream = new();
        await LutFormat.Discreet.Encode(new ColorTransform.ChannelCurve(Lut1D.From(rows, Vector3.Zero, Vector3.One).ThrowIfFail(), HueAdjust: false), "scene", FileMetadata.Empty)
            .ThrowIfFail()(stream).RunAsync(TestContext.Current.CancellationToken);

        string[] lines = Encoding.UTF8.GetString(stream.ToArray()).Split('\n', StringSplitOptions.RemoveEmptyEntries);
        Assert.Equal("LUT: 3 256 65536f", lines[0]);
        Assert.Equal(["15360", "17664", "0"], [lines[256], lines[512], lines[768]], StringComparer.Ordinal);
    }

    // --- [DDS]

    private static byte[] VolumeDds() {
        byte[] file = new byte[148 + 8 * sizeof(uint)];
        "DDS "u8.CopyTo(file);
        "DX10"u8.CopyTo(file.AsSpan(84));
        (int Offset, uint Value)[] words = [
            (4, 124), (8, 0x80100F), (12, 2), (16, 2), (20, 8), (24, 2),
            (76, 32), (80, 4), (108, 0x1008), (112, 0x200000), (128, 67), (132, 4), (140, 1),
            (148, 0x89010100), (176, 0x7C010040),
        ];
        toSeq(words).Iter(word => BinaryPrimitives.WriteUInt32LittleEndian(file.AsSpan(word.Offset), word.Value));
        return file;
    }

    [Fact]
    public void DdsDecodesEachSharedExponentTexelWithoutClippingHdr() {
        ColorTransform decoded = LutFormat.DirectDrawSurface.Decode(VolumeDds()).ThrowIfFail();

        Lut3D lattice = Assert.IsType<ColorTransform.Cube>(decoded).Lattice;
        Expect.Close([2f, 1f, 0.5f], lattice.Data[..3], 0f);
        Expect.Close([0.125f, 0.25f, 0.5f], lattice.Data[^3..], 0f);
    }

    [Theory]
    [InlineData(132, 3)]
    [InlineData(140, 2)]
    public void DdsRefusesAHeaderThatDoesNotDescribeOneVolume(int offset, int value) {
        byte[] malformed = VolumeDds();
        BinaryPrimitives.WriteInt32LittleEndian(malformed.AsSpan(offset), value);

        _ = Expect.FailedReason(LutFormat.DirectDrawSurface.Decode(malformed), ImagingReason.Unsupported);
    }

    [Fact]
    public void DdsRefusesAPartialFinalTexel() => Expect.FailedReason(LutFormat.DirectDrawSurface.Decode(VolumeDds().AsMemory()[..^1]), ImagingReason.Unsupported);

    [Theory]
    [InlineData(-0.125f)]
    [InlineData(65536f)]
    public void DdsRefusesValuesThatTheSharedExponentCannotRepresent(float outside) {
        float[] samples = new float[24];
        samples[^1] = outside;
        Lut3D lattice = Lut3D.From(2, samples, Vector3.Zero, Vector3.One).ThrowIfFail();

        _ = Expect.FailedReason(
            LutFormat.DirectDrawSurface.Encode(new ColorTransform.Cube(lattice, LutInterpolation.Tetrahedral), nameof(LutFormat.DirectDrawSurface), FileMetadata.Empty),
            ImagingReason.Unsupported);
    }

    [Fact]
    public async Task DdsExportWritesAnHdrTexelInTheStandardBitOrder() {
        float[] samples = [2f, 1f, 0.5f, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        Lut3D lattice = Lut3D.From(2, samples, Vector3.Zero, Vector3.One).ThrowIfFail();
        await using MemoryStream stream = new();
        await LutFormat.DirectDrawSurface.Encode(new ColorTransform.Cube(lattice, LutInterpolation.Tetrahedral), nameof(LutFormat.DirectDrawSurface), FileMetadata.Empty)
            .ThrowIfFail()(stream).RunAsync(TestContext.Current.CancellationToken);

        byte[] file = stream.ToArray();
        Assert.Equal(0x89010100u, BinaryPrimitives.ReadUInt32LittleEndian(file.AsSpan(148)));
    }
}
