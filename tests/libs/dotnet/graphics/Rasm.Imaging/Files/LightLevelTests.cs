using System.Collections.Immutable;
using System.Buffers.Binary;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Xunit;

namespace Rasm.Imaging.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LightLevelTests {
    private static readonly PixelFrame s_picture
        = PixelFrame.Row([Vector4.One], new PixelContent.Colors(AlphaConvention.Opaque, new ColorEncoding(Gamut.Rec2020, Transfer.Pq.High))).ThrowIfFail();
    private static readonly FileMetadata s_graded = FileMetadata.Empty with {
        Peak = Some(Luminance.FromNits(400d)),
        Average = Some(Luminance.FromNits(50d)),
        Mastered = Some(DisplayDevice.Rec2100PqHdr with { LimitingGamut = Gamut.DisplayP3, Black = Luminance.FromNits(0.005d) }),
    };

    private static async Task<byte[]> WrittenAsync(PictureFile file) {
        await using MemoryStream stream = new();
        await file.Write(s_graded, stream).RunAsync(TestContext.Current.CancellationToken);
        return stream.ToArray();
    }

    private static ReadOnlyMemory<byte> After(byte[] file, ReadOnlySpan<byte> chunk) => file.AsMemory(file.AsSpan().IndexOf(chunk) + chunk.Length);

    [Fact]
    public async Task APngStatesItsLevelsAndItsDisplayInTheChunksOfThePngStandard() {
        byte[] file = await WrittenAsync(new PictureFile.Raster(s_picture, ImageFormat.Png, OutputDepth.UInt16) { Alpha = false });

        (ReadOnlyMemory<byte> levels, ReadOnlyMemory<byte> display) = (After(file, "cLLI"u8), After(file, "mDCV"u8));
        Assert.Equal((4_000_000u, 500_000u), (BinaryPrimitives.ReadUInt32BigEndian(levels.Span), BinaryPrimitives.ReadUInt32BigEndian(levels.Span[sizeof(uint)..])));
        ushort[] points = new ushort[8];
        BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, ushort>(display.Span[..16]), points);
        Assert.All(points.Zip(ImmutableArray.Create(34_000, 16_000, 13_250, 34_500, 7_500, 3_000, 15_635, 16_450)), static pair => Assert.InRange(pair.First, pair.Second - 2, pair.Second + 2));
        Assert.Equal((10_000_000u, 50u), (BinaryPrimitives.ReadUInt32BigEndian(display.Span[16..]), BinaryPrimitives.ReadUInt32BigEndian(display.Span[20..])));
    }

    public static TheoryData<ImageFormat> HeifFormats => [ImageFormat.Avif, ImageFormat.Heic];

    [Theory]
    [MemberData(nameof(HeifFormats), DisableDiscoveryEnumeration = true)]
    public async Task AHeifFileStatesItsLevelsInWholeNitsInTheBoxOfItsStandard(ImageFormat format) {
        byte[] file = await WrittenAsync(new PictureFile.Raster(s_picture, format, OutputDepth.UInt10) { Quality = 100 });

        ReadOnlyMemory<byte> levels = After(file, "clli"u8);
        Assert.Equal((400, 50), (BinaryPrimitives.ReadUInt16BigEndian(levels.Span), BinaryPrimitives.ReadUInt16BigEndian(levels.Span[sizeof(ushort)..])));
    }
}
