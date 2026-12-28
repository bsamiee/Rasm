using System.Buffers.Binary;
using System.Drawing;
using System.IO.Compression;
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
    public async Task APngOfPqStatesWhatItsPictureHoldsWhetherOrNotItsStreamCanGoBack() {
        byte[] file = await WrittenAsync(new ImageFile.Png(s_picture, OutputDepth.UInt16, Alpha: false), FileMetadata.Empty);
        await using MemoryStream packed = new();
        await using (ZLibStream forward = new(packed, CompressionLevel.Fastest, leaveOpen: true))
            await new ImageFile.Png(s_picture, OutputDepth.UInt16, Alpha: false).Write(FileMetadata.Empty, forward).RunAsync(TestContext.Current.CancellationToken);
        packed.Position = 0L;
        await using ZLibStream unpacked = new(packed, CompressionMode.Decompress);
        await using MemoryStream streamed = new();
        await unpacked.CopyToAsync(streamed, TestContext.Current.CancellationToken);

        Assert.InRange(BinaryPrimitives.ReadUInt32BigEndian(After(file, "cLLI"u8)), 9_900_000u, 10_100_000u);
        Assert.InRange(BinaryPrimitives.ReadUInt32BigEndian(After(file, "cLLI"u8)[sizeof(uint)..]), 2_722_500u, 2_777_500u);
        Assert.Equal(file, streamed.ToArray());
        Holds(await StatedAsync("light.png", file), 1000d, 275d);
    }

    [Fact]
    public async Task APngKeepsTheLevelsAndTheDisplayItsColoristStates() {
        byte[] file = await WrittenAsync(new ImageFile.Png(s_picture, OutputDepth.UInt16, Alpha: false), s_graded);

        ReadOnlySpan<byte> display = After(file, "mDCV"u8);
        ushort[] points = new ushort[8];
        BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, ushort>(display[..16]), points);
        Assert.All(points.Zip(new[] { 34_000, 16_000, 13_250, 34_500, 7_500, 3_000, 15_635, 16_450 }), static pair => Assert.InRange(pair.First, pair.Second - 2, pair.Second + 2));
        Assert.Equal((10_000_000u, 50u), (BinaryPrimitives.ReadUInt32BigEndian(display[16..]), BinaryPrimitives.ReadUInt32BigEndian(display[20..])));
        FileMetadata stated = await StatedAsync("graded.png", file);
        Holds(stated, 400d, 50d);
        Assert.Equal(s_graded.Mastered, stated.Mastered);
        PixelFrame read = await ImageFile.Read(new ImageLocation("graded.png", file)).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(400f / 203f, Assert.IsType<PixelContent.Colors>(read.Content).Headroom, 1e-4f);
    }

    [Fact]
    public async Task APictureForStandardDisplaysStatesNoLevels() {
        PixelFrame picture = PixelFrame.Row([Vector4.One], new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.Srgb)).ThrowIfFail();

        FileMetadata stated = await StatedAsync("plain.png", await WrittenAsync(new ImageFile.Png(picture, OutputDepth.UInt8, Alpha: false), FileMetadata.Empty));

        Assert.True(stated.Peak.IsNone && stated.Average.IsNone && stated.Mastered.IsNone);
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

    [Fact]
    public async Task LevelsPutIntoAFinishedHeifLeaveItsPictureWhereItIsFound() {
        PixelFrame picture = s_picture.As(new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.Srgb));
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        byte[] plain = await WrittenAsync(new ImageFile.Avif(picture, OutputDepth.UInt8, Alpha: false, 90), FileMetadata.Empty with { Software = Some("Studio") });

        byte[] levelled = RasterFiles.Levels(s_graded).ToFin(Errors.None).Bind(levels => HeifFiles.Levelled([.. plain], levels)).ThrowIfFail();
        byte[] again = RasterFiles.Levels(s_graded with { Peak = Some(Luminance.FromNits(700d)) }).ToFin(Errors.None).Bind(levels => HeifFiles.Levelled([.. levelled], levels)).ThrowIfFail();

        FileMetadata stated = await StatedAsync("still.avif", levelled);
        Holds(stated, 400d, 50d);
        Assert.Equal((Some("Studio"), Some(Gamut.DisplayP3)), (stated.Software, stated.Mastered.Map(static display => display.LimitingGamut)));
        Assert.Equal((await ImageFile.Read(new ImageLocation("still.avif", plain)).RunAsync(cancellation)).Block.ToArray(),
            (await ImageFile.Read(new ImageLocation("still.avif", levelled)).RunAsync(cancellation)).Block.ToArray());
        Assert.Equal(levelled.Length, again.Length);
        Holds(await StatedAsync("still.avif", again), 700d, 50d);
    }

    // --- [LOSSES]

    [Fact]
    public void AFormatWithoutPlaceForLevelsNamesThemBeforeItIsWritten() {
        const ImageFacts Levels = ImageFacts.LightLevels | ImageFacts.Mastering;
        Assert.All(new ImageFile[] {
            new ImageFile.Tiff(s_picture, OutputDepth.UInt16, Alpha: false), new ImageFile.Jpeg(s_picture, JpegCodec.Default), new ImageFile.GainMap(s_picture, ImageFormat.Heic, 90),
        }, static file => Assert.Equal(Levels, file.Losses(s_graded) & Levels));
        Assert.All(new ImageFile[] {
            new ImageFile.Png(s_picture, OutputDepth.UInt16, Alpha: false), new ImageFile.Heic(s_picture, OutputDepth.UInt10, 90), new ImageFile.Avif(s_picture, OutputDepth.UInt12, Alpha: false, 90),
        }, static file => Assert.Equal(ImageFacts.None, file.Losses(s_graded) & Levels));
    }
}
