using System.Buffers.Binary;
using System.Drawing;
using System.IO.Compression;
using System.Numerics;
using System.Text;
using BitMiracle.LibTiff.Classic;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentPsdTests(Fixtures fixtures) {
    public static TheoryData<OutputDepth, string, string, ushort, byte[]> LayerEncodings { get; } = new() {
        { OutputDepth.UInt8, "nrTM", "ryaL", 2, [64, 191, 128, 255] },
        { OutputDepth.UInt16, "61tM", "61rL", 3, [0x40, 0, 0x7f, 0xff, 0x80, 0, 0x7f, 0xff] },
        { OutputDepth.Float32, "23tM", "23rL", 3, [0x3e, 1, 0x41, 0xc0, 0xc0, 0, 0, 0, 0x3f, 0, 0xc1, 0x80, 0x80, 0, 0, 0] },
    };

    [Theory]
    [MemberData(nameof(LayerEncodings), DisableDiscoveryEnumeration = true)]
    public async Task LayeredTiffWritesOrderedLayerRecordsAndDepthSpecificChannelBytes(OutputDepth depth, string transparencyKey, string layerKey, ushort compression, byte[] red) {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelFrame baseFrame = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb),
            PixelSamples.Fill(new Vector4[] { new(0.25f, 0f, 0f, 1f), new(0.75f, 0f, 0f, 1f), new(0.5f, 0f, 0f, 1f), new(1f, 0f, 0f, 1f) }));
        PixelFrame topFrame = SolidFrame(extent, new(1f, 0.25f, 0f, 0.5f));
        string path = await fixtures.PathAsync("layers.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        PictureFile.Document document = await PictureFile.Document.From(depth, [
            new DocumentLayer.Raster("Base", baseFrame, BlendingMode.Normal, 1f, Visible: true),
            new DocumentLayer.Folder("Group α", Some(BlendingMode.Multiply), 0.5f, Visible: true, Open: true, [
                new DocumentLayer.Raster("Masked", topFrame, BlendingMode.Screen, 0.8f, Visible: true) { Mask = Some<PixelReader>(SolidFrame(extent, new(0f, 0f, 0f, 0.75f))) },
                new DocumentLayer.Raster("Hidden", topFrame, BlendingMode.Normal, 1f, Visible: false),
            ]),
        ], static (_, size) => IO.pure(SolidFrame(size, new(0.5f, 0.5f, 0.5f, 1f)))).RunAsync(cancellation);
        await document.Save(path, FileMetadata.Empty).RunAsync(cancellation);

        await using FileStream source = File.OpenRead(path);
        byte[] raw = await TiffFiles.Opened(source, path, "r")
            .Map(static tiff => tiff.GetField(Documents.SourceField.Tag)[1].GetBytes()).Bracket().RunAsync(cancellation);
        ReadOnlySpan<byte> header = "Adobe Photoshop Document Data Block\0"u8;
        Assert.True(raw.AsSpan().StartsWith(header));

        using BinaryReader reader = new(new MemoryStream(raw, header.Length, raw.Length - header.Length));
        Assert.Equal("MIB8", ReadFourCc(reader));
        Assert.Equal(transparencyKey, ReadFourCc(reader));
        Assert.Equal(0u, reader.ReadUInt32());

        Assert.Equal("MIB8", ReadFourCc(reader));
        Assert.Equal(layerKey, ReadFourCc(reader));
        Assert.Equal(0u, reader.ReadUInt32() & 1u);
        Assert.Equal(-5, reader.ReadInt16());

        (string Name, short[] ChannelIds, uint[] ChannelLengths, uint SectionType)[] parsed = [.. Enumerable.Range(0, 5).Select(_ => ParseLayerRecord(reader))];
        Assert.Equal(["Base", "</Layer group>", "Masked", "Hidden", "Group α"], [.. parsed.Select(static r => r.Name)]);
        Assert.Equal([-1, 0, 1, 2, -2], parsed[2].ChannelIds);
        Assert.Equal(3u, parsed[1].SectionType);
        Assert.Equal(1u, parsed[4].SectionType);

        _ = reader.BaseStream.Seek(parsed[0].ChannelLengths[0], SeekOrigin.Current);
        byte[] encodedRed = reader.ReadBytes((int)parsed[0].ChannelLengths[1]);
        Assert.Equal(compression, BinaryPrimitives.ReadUInt16LittleEndian(encodedRed));
        Assert.Equal(red, DecompressZlib(encodedRed.AsSpan(2)));
    }

    private static (string Name, short[] ChannelIds, uint[] ChannelLengths, uint SectionType) ParseLayerRecord(BinaryReader reader) {
        _ = reader.ReadBytes(16);
        (short Id, uint Length)[] channels = [.. Enumerable.Range(0, reader.ReadUInt16()).Select(_ => (reader.ReadInt16(), reader.ReadUInt32()))];
        Assert.Equal("MIB8", ReadFourCc(reader));
        _ = reader.ReadUInt32();
        _ = reader.ReadBytes(4);
        uint extraLength = reader.ReadUInt32();
        long extraEnd = reader.BaseStream.Position + extraLength;
        uint maskSize = reader.ReadUInt32();
        _ = reader.ReadBytes((int)maskSize);
        uint rangesSize = reader.ReadUInt32();
        _ = reader.ReadBytes((int)rangesSize);
        byte pascalLength = reader.ReadByte();
        _ = reader.ReadBytes(pascalLength);
        _ = reader.ReadBytes((4 - ((1 + pascalLength) & 3)) & 3);

        (string Signature, string Key, byte[] Data)[] blocks = [
            .. Enumerable.InfiniteSequence(0, 1).TakeWhile(_ => reader.BaseStream.Position < extraEnd)
                .Select(_ => (ReadFourCc(reader), ReadFourCc(reader), reader.ReadBytes((int)reader.ReadUInt32()))),
        ];
        Assert.Equal(extraEnd, reader.BaseStream.Position);
        Assert.All(blocks, static block => Assert.Equal("MIB8", block.Signature));
        byte[] name = blocks.Last(static block => block.Key is "inul").Data;
        return (
            Encoding.Unicode.GetString(name, 4, (int)BinaryPrimitives.ReadUInt32LittleEndian(name) * 2),
            [.. channels.Select(static channel => channel.Id)],
            [.. channels.Select(static channel => channel.Length)],
            blocks.Where(static block => block.Key is "tcsl").Select(static block => BinaryPrimitives.ReadUInt32LittleEndian(block.Data)).LastOrDefault());
    }

    private static byte[] DecompressZlib(ReadOnlySpan<byte> compressed) {
        using MemoryStream input = new(compressed.ToArray());
        using ZLibStream zlib = new(input, CompressionMode.Decompress);
        using MemoryStream output = new();
        zlib.CopyTo(output);
        return output.ToArray();
    }

    [Fact]
    public async Task ReopeningKeepsTheEditableMaskAndInkApartFromTheMergedPixels() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelFrame mask = PixelFrame.Row([new(0f, 0f, 0f, 0.25003f), Vector4.UnitW], new PixelContent.Values()).ThrowIfFail();
        DocumentLayer.Raster ink = new("Ink", SolidFrame(extent, new(1f, 0f, 0f, 1f)), BlendingMode.Multiply, 1f, Visible: true) { Mask = Some<PixelReader>(mask) };
        DocumentLayer.Raster hidden = new("Draft", SolidFrame(extent, Vector4.UnitW), BlendingMode.Normal, 1f, Visible: false);
        DocumentLayer.Folder group = new("試し", None, 1f, Visible: true, Open: false, [ink, hidden]);
        PixelFrame preview = PixelFrame.Row([new(1f, 0.74997f, 0.74997f, 1f), new(1f, 0f, 0f, 1f)],
            new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb)).ThrowIfFail();
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        PictureFile.Document document = await PictureFile.Document.From(OutputDepth.Float32,
            [new DocumentLayer.Raster("Paper", SolidFrame(extent, Vector4.One), BlendingMode.Normal, 1f, Visible: true), group],
            (_, _) => IO.pure(preview)).RunAsync(cancellation);
        string path = await fixtures.PathAsync("reopened.tif");
        await document.Save(path, FileMetadata.Empty).RunAsync(cancellation);

        PictureFile.Document reopened = await PictureFile.Document.Read(path).RunAsync(cancellation);
        DocumentLayer.Folder folderLayer = Assert.IsType<DocumentLayer.Folder>(reopened.Layers[1]);
        DocumentLayer.Raster painted = Assert.IsType<DocumentLayer.Raster>(folderLayer.Children[0]);
        (PixelFrame coverage, PixelFrame color, PixelFrame merged) = (await Assert.Single(painted.Mask.ToSeq()).Cut().RunAsync(cancellation),
            await painted.Pixels.Cut().RunAsync(cancellation), await reopened.Merged.Cut().RunAsync(cancellation));

        Assert.Equal(["Paper", "Ink", "Draft", "試し"], await PictureFile.Layers(path).RunAsync(cancellation), StringComparer.Ordinal);
        Assert.Equal("試し", folderLayer.Name);
        Assert.False(folderLayer.Open);
        Assert.False(folderLayer.Children[1].Visible);
        Assert.Equal("Ink", painted.Name);
        Assert.Equal(BlendingMode.Multiply, painted.Mode);
        Assert.Equal(0.25003f, coverage.View.Span[0, 0].W);
        Assert.Equal(1f, coverage.View.Span[0, 1].W);
        Assert.Equal(0f, color.View.Span[0, 0].Y);
        Assert.Equal(0.74997f, merged.View.Span[0, 0].Y);
    }

    [Fact]
    public async Task AMaskShowsTheLayerWhereItWasNeverPaintedIfItsRecordSaysSo() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelFrame mask = new(Point.Empty, PixelExtent.Validated(1, 1).ThrowIfFail(), extent, new PixelContent.Values(), PixelSamples.Fill(1, 1, new Vector4(0f, 0f, 0f, 0.2f)));
        PixelFrame ink = SolidFrame(extent, Vector4.One);
        await using MemoryStream stream = new();
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        PictureFile.Document document = await PictureFile.Document.From(OutputDepth.UInt8,
            [new DocumentLayer.Raster("Ink", ink, BlendingMode.Normal, 1f, Visible: true) { Mask = Some<PixelReader>(mask) }], (_, _) => IO.pure(ink)).RunAsync(cancellation);
        await document.Write(FileMetadata.Empty, stream).RunAsync(cancellation);
        byte[] file = stream.ToArray();
        byte[] record = [20, 0, 0, 0, .. new byte[8], 1, 0, 0, 0, 1, 0, 0, 0];
        file[file.AsSpan().IndexOf(record) + record.Length] = byte.MaxValue;

        PictureFile.Document reopened = await PictureFile.Document.Read(new ImageLocation("mask.tif", file)).RunAsync(cancellation);
        PixelFrame coverage = await Assert.Single(Assert.IsType<DocumentLayer.Raster>(Assert.Single(reopened.Layers)).Mask.ToSeq()).Cut().RunAsync(cancellation);

        Assert.Equal([0.2f, 1f], [coverage[0].W, coverage[1].W]);
    }

    [Fact]
    public async Task LayerDiscoveryReadsNamesEvenWhenTheMergedStripIsCorrupt() {
        PixelFrame frame = SolidFrame(PixelExtent.Validated(2, 1).ThrowIfFail(), Vector4.One);
        string path = await fixtures.PathAsync("corrupt-preview.tif");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        PictureFile.Document document = await PictureFile.Document.From(OutputDepth.UInt8,
            [new DocumentLayer.Raster("試し", frame, BlendingMode.Normal, 1f, Visible: true)], (_, _) => IO.pure(frame)).RunAsync(cancellation);
        await document.Save(path, FileMetadata.Empty).RunAsync(cancellation);

        long strip;
        await using (FileStream source = File.OpenRead(path))
            strip = await TiffFiles.Opened(source, path, "r")
                .Map(static tiff => Assert.Single(tiff.GetField(TiffTag.STRIPOFFSETS)[0].TolongArray())).Bracket().RunAsync(cancellation);
        await using (FileStream stream = File.OpenWrite(path)) {
            stream.Position = strip;
            stream.Write([0, 0]);
        }

        Assert.Equal("試し", Assert.Single(await PictureFile.Layers(path).RunAsync(cancellation)));
    }

    public static TheoryData<OutputDepth, int, ImagingReason> Refused { get; } = new() {
        { OutputDepth.Float16, 1, ImagingReason.Unsupported },
        { OutputDepth.UInt8, 0, ImagingReason.NoSamples },
        { OutputDepth.UInt8, 8001, ImagingReason.Oversize },
        { OutputDepth.UInt8, 1, ImagingReason.Mismatch },
    };

    [Theory]
    [MemberData(nameof(Refused), DisableDiscoveryEnumeration = true)]
    public async Task ADepthOrLayerCountIsRefusedAheadOfAMergedPictureOfTheWrongExtent(OutputDepth depth, int count, ImagingReason reason) {
        DocumentLayer.Raster layer = new("Ink", SolidFrame(PixelExtent.Validated(1, 1).ThrowIfFail(), Vector4.One), BlendingMode.Normal, 1f, Visible: true);

        _ = await Expect.FailReasonAsync(PictureFile.Document.From(depth, toSeq(Enumerable.Repeat<DocumentLayer>(layer, count)),
            static (_, _) => IO.pure(SolidFrame(PixelExtent.Validated(3, 2).ThrowIfFail(), Vector4.One))).Bind(static document => document.Merged.Cut()), reason);
    }

    private static PixelFrame SolidFrame(PixelExtent extent, Vector4 color)
        => new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb),
            PixelSamples.Fill(extent.Width, extent.Height, color));

    private static string ReadFourCc(BinaryReader reader) => Encoding.ASCII.GetString(reader.ReadBytes(4));
}
