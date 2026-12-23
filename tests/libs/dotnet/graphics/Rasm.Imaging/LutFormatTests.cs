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

namespace Rasm.Imaging.Tests;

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

    // --- [FILES]

    [Fact]
    public async Task FileReadDistinguishesAnUnrecognizedFormatFromAnUnreadableFile() {
        string unfamiliar = await fixtures.PathAsync("table.unsupported");
        string absent = await fixtures.PathAsync("absent" + LutFormat.Cube.Extension);
        await File.WriteAllTextAsync(unfamiliar, "LUT_1D_SIZE 2\n0 0 0\n1 1 1", TestContext.Current.CancellationToken);

        _ = await Expect.FailReasonAsync(LutFormat.Read(unfamiliar), ImagingReason.UnknownFormat);
        _ = await Expect.FailReasonAsync(LutFormat.Read(absent), ImagingReason.Unreadable);
    }
}
