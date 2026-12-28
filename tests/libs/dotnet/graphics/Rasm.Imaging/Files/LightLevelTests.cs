using System.Buffers.Binary;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Imaging.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LightLevelTests {
    private const float ThousandNits = 0.75182706f;
    private const float HundredNits = 0.50807846f;
    private static readonly PixelExtent s_extent = PixelExtent.Validated(64, 64).ThrowIfFail();
    private static readonly PixelContent.Colors s_pq = new(AlphaConvention.Opaque, new ColorEncoding(Gamut.Rec2020, Transfer.Pq.High));
    private static readonly PixelFrame s_picture = new(Point.Empty, s_extent, s_extent, s_pq, PixelSamples.Fill(s_extent.Width, s_extent.Height,
        static at => (at.X / 16) switch { 0 => new(ThousandNits, 0f, 0f, 1f), 1 => new(new Vector3(HundredNits), 1f), _ => Vector4.UnitW }));
    private static readonly FileMetadata s_graded = FileMetadata.Empty with {
        Peak = Some(Luminance.FromNits(400d)),
        Average = Some(Luminance.FromNits(50d)),
        Mastered = Some(DisplayDevice.Rec2100PqHdr with { LimitingGamut = Gamut.DisplayP3, Black = Luminance.FromNits(0.005d) }),
    };

    private static async Task<byte[]> WrittenAsync(ImageFile file, FileMetadata metadata) {
        await using MemoryStream stream = new();
        await file.Write(metadata, stream).RunAsync(TestContext.Current.CancellationToken);
        return stream.ToArray();
    }

    private static Task<FileMetadata> StatedAsync(string name, byte[] file)
        => ImageFile.Metadata(new ImageLocation(name, file)).RunAsync(TestContext.Current.CancellationToken).AsTask();

    private static ReadOnlySpan<byte> After(byte[] file, ReadOnlySpan<byte> box) => file.AsSpan(file.AsSpan().IndexOf(box) + box.Length);

    private static void Holds(FileMetadata stated, double peak, double average) {
        Assert.InRange(stated.Peak.Map(static level => level.Nits.ToDouble()).IfNone(0d), 0.99d * peak, 1.01d * peak);
        Assert.InRange(stated.Average.Map(static level => level.Nits.ToDouble()).IfNone(0d), 0.99d * average, 1.01d * average);
    }

    // --- [PNG]

    [Fact]
    public async Task APngKeepsTheLevelsAndTheDisplayItsColoristStates() {
        byte[] file = await WrittenAsync(new ImageFile.Png(s_picture, OutputDepth.UInt16, Alpha: false), s_graded);

        ReadOnlySpan<byte> levels = After(file, "cLLI"u8);
        ReadOnlySpan<byte> display = After(file, "mDCV"u8);
        ushort[] points = new ushort[8];
        BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, ushort>(display[..16]), points);
        Assert.All(points.Zip(new[] { 34_000, 16_000, 13_250, 34_500, 7_500, 3_000, 15_635, 16_450 }), static pair => Assert.InRange(pair.First, pair.Second - 2, pair.Second + 2));
        Assert.Equal((10_000_000u, 50u), (BinaryPrimitives.ReadUInt32BigEndian(display[16..]), BinaryPrimitives.ReadUInt32BigEndian(display[20..])));
        Assert.Equal((4_000_000u, 500_000u), (BinaryPrimitives.ReadUInt32BigEndian(levels), BinaryPrimitives.ReadUInt32BigEndian(levels[sizeof(uint)..])));
        FileMetadata stated = await StatedAsync("graded.png", file);
        Holds(stated, 400d, 50d);
        Assert.Equal(s_graded.Mastered, stated.Mastered);
        PixelFrame read = await ImageFile.Read(new ImageLocation("graded.png", file)).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(400f / 203f, Assert.IsType<PixelContent.Colors>(read.Content).Headroom, 1e-4f);
    }

    // --- [HEIF]

    [Fact]
    public async Task AnAvifStatesWhatItHoldsInWholeNitsBesideItsDisplay() {
        byte[] file = await WrittenAsync(new ImageFile.Avif(s_picture, OutputDepth.UInt10, Alpha: false, 100), FileMetadata.Empty with { Mastered = s_graded.Mastered });

        Assert.InRange(BinaryPrimitives.ReadUInt16BigEndian(After(file, "clli"u8)), 990, 1010);
        FileMetadata stated = await StatedAsync("light.avif", file);
        Holds(stated, 1000d, 275d);
        Assert.Equal(s_graded.Mastered, stated.Mastered);
    }
}
