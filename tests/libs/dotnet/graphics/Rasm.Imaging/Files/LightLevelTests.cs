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
    [Fact]
    public async Task APngStatesItsLevelsAndItsDisplayInTheChunksOfThePngStandard() {
        PixelFrame picture = PixelFrame.Row([Vector4.One], new PixelContent.Colors(AlphaConvention.Opaque, new ColorEncoding(Gamut.Rec2020, Transfer.Pq.High))).ThrowIfFail();
        FileMetadata graded = FileMetadata.Empty with {
            Peak = Some(Luminance.FromNits(400d)),
            Average = Some(Luminance.FromNits(50d)),
            Mastered = Some(DisplayDevice.Rec2100PqHdr with { LimitingGamut = Gamut.DisplayP3, Black = Luminance.FromNits(0.005d) }),
        };
        await using MemoryStream stream = new();

        await new ImageFile.Png(picture, OutputDepth.UInt16, Alpha: false).Write(graded, stream).RunAsync(TestContext.Current.CancellationToken);

        byte[] file = stream.ToArray();
        (ReadOnlyMemory<byte> levels, ReadOnlyMemory<byte> display) = (After(file, "cLLI"u8), After(file, "mDCV"u8));
        Assert.Equal((4_000_000u, 500_000u), (BinaryPrimitives.ReadUInt32BigEndian(levels.Span), BinaryPrimitives.ReadUInt32BigEndian(levels.Span[sizeof(uint)..])));
        ushort[] points = new ushort[8];
        BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, ushort>(display.Span[..16]), points);
        Assert.All(points.Zip(new[] { 34_000, 16_000, 13_250, 34_500, 7_500, 3_000, 15_635, 16_450 }), static pair => Assert.InRange(pair.First, pair.Second - 2, pair.Second + 2));
        Assert.Equal((10_000_000u, 50u), (BinaryPrimitives.ReadUInt32BigEndian(display.Span[16..]), BinaryPrimitives.ReadUInt32BigEndian(display.Span[20..])));
    }

    private static ReadOnlyMemory<byte> After(byte[] file, ReadOnlySpan<byte> chunk) => file.AsMemory(file.AsSpan().IndexOf(chunk) + chunk.Length);
}
