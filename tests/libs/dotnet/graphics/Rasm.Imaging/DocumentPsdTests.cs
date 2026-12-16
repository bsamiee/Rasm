using System.Buffers.Binary;
using System.Drawing;
using System.IO.Compression;
using System.Numerics;
using System.Text;
using BitMiracle.LibTiff.Classic;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests;


[Collection<ImageProbeGroup>]
public sealed class DocumentPsdTests(Fixtures fixtures) {
    private static readonly FileMetadata s_metadata = new("Studio", DateTimeOffset.UnixEpoch, 72d, Empty);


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
        PixelFrame maskFrame = SolidFrame(extent, new(0f, 0f, 0f, 0.75f));

        Seq<DocumentLayer> layers = [
            new DocumentLayer.Raster("Base", baseFrame, BlendingMode.Normal, 1f, Visible: true),
            new DocumentLayer.Folder("Group α", Some(BlendingMode.Multiply), 0.5f, Visible: true, Open: true, [
                new DocumentLayer.Raster("Masked", topFrame, BlendingMode.Screen, 0.8f, Visible: true) { Mask = Some(maskFrame) },
                new DocumentLayer.Raster("Hidden", topFrame, BlendingMode.Normal, 1f, Visible: false),
            ]),
        ];

        CancellationToken cancellation = TestContext.Current.CancellationToken;
        ImageFile.Document document = await ImageFile.Document.From(
            depth, layers,
            static (_, size) => IO.pure(SolidFrame(size, new(0.5f, 0.5f, 0.5f, 1f)))).RunAsync(cancellation);

        string path = await fixtures.PathAsync("layers.tif");
        await using (FileStream stream = File.Create(path))
            await document.Write(s_metadata, stream).RunAsync(cancellation);

        byte[] raw = ReadTag37724(path);
        ReadOnlySpan<byte> header = "Adobe Photoshop Document Data Block\0"u8;
        Assert.True(raw.AsSpan().StartsWith(header));

        using BinaryReader reader = new(new MemoryStream(raw, header.Length, raw.Length - header.Length));
        Assert.Equal("MIB8", ReadFourCc(reader));
        Assert.Equal(transparencyKey, ReadFourCc(reader));
        Assert.Equal(0u, reader.ReadUInt32());

        Assert.Equal("MIB8", ReadFourCc(reader));
        Assert.Equal(layerKey, ReadFourCc(reader));
        uint layerSectionLength = reader.ReadUInt32();
        Assert.True(layerSectionLength > 0);
        Assert.Equal(0u, layerSectionLength & 1u);

        short signedCount = reader.ReadInt16();
        Assert.Equal(-5, signedCount);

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

    [Fact]
    public async Task ReopeningKeepsTheEditableMaskAndInkApartFromTheMergedPixels() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelFrame mask = new(Point.Empty, extent, extent, new PixelContent.Values(),
            PixelSamples.Fill(new Vector4[] { new(0f, 0f, 0f, 0.25003f), Vector4.UnitW }));
        DocumentLayer.Raster ink = new("Ink", SolidFrame(extent, new(1f, 0f, 0f, 1f)), BlendingMode.Multiply, 1f, Visible: true) { Mask = Some(mask) };
        DocumentLayer.Raster hidden = new("Draft", SolidFrame(extent, Vector4.UnitW), BlendingMode.Normal, 1f, Visible: false);
        DocumentLayer.Folder group = new("試し", None, 1f, Visible: true, Open: false, [ink, hidden]);
        PixelFrame preview = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb),
            PixelSamples.Fill(new Vector4[] { new(1f, 0.74997f, 0.74997f, 1f), new(1f, 0f, 0f, 1f) }));
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        ImageFile.Document document = await ImageFile.Document.From(OutputDepth.Float32,
            [new DocumentLayer.Raster("Paper", SolidFrame(extent, Vector4.One), BlendingMode.Normal, 1f, Visible: true), group],
            (_, _) => IO.pure(preview)).RunAsync(cancellation);
        string path = await fixtures.PathAsync("reopened.tif");
        await using (FileStream stream = File.Create(path))
            await document.Write(s_metadata, stream).RunAsync(cancellation);

        ImageFile.Document reopened = await ImageFile.Document.Read(path).RunAsync(cancellation);
        DocumentLayer.Folder folderLayer = Assert.IsType<DocumentLayer.Folder>(reopened.Layers[1]);
        DocumentLayer.Raster painted = Assert.IsType<DocumentLayer.Raster>(folderLayer.Children[0]);
        PixelFrame coverage = Assert.Single(painted.Mask.ToSeq());

        Assert.Equal("試し", folderLayer.Name);
        Assert.False(folderLayer.Open);
        Assert.False(folderLayer.Children[1].Visible);
        Assert.Equal("Ink", painted.Name);
        Assert.Equal(BlendingMode.Multiply, painted.Mode);
        Assert.Equal(0.25003f, coverage.View.Span[0, 0].W);
        Assert.Equal(1f, coverage.View.Span[0, 1].W);
        Assert.Equal(0f, painted.Frame.View.Span[0, 0].Y);
        Assert.Equal(0.74997f, reopened.Merged.View.Span[0, 0].Y);
    }

    [Fact]
    public async Task LayerDiscoveryReadsNamesEvenWhenTheMergedStripIsCorrupt() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        const string layerName = "試し";
        PixelFrame frame = SolidFrame(extent, Vector4.One);
        DocumentLayer.Raster layer = new(layerName, frame, BlendingMode.Normal, 1f, Visible: true);
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        ImageFile.Document document = await ImageFile.Document.From(OutputDepth.UInt8, [layer], (_, _) => IO.pure(frame)).RunAsync(cancellation);
        string path = await fixtures.PathAsync("corrupt-preview.tif");
        await using (FileStream stream = File.Create(path))
            await document.Write(s_metadata, stream).RunAsync(cancellation);

        long stripOffset;
        using (Tiff? tiff = Tiff.Open(path, "r")) {
            Assert.NotNull(tiff);
            stripOffset = Assert.Single(tiff.GetField(TiffTag.STRIPOFFSETS)[0].TolongArray());
        }
        await using (FileStream stream = File.OpenWrite(path)) {
            stream.Position = stripOffset;
            stream.Write([0, 0]);
        }

        Assert.Equal(layerName, Assert.Single(await ImageFile.Layers(path).RunAsync(cancellation)));
    }

    public static TheoryData<OutputDepth, int, ImagingReason> UnrenderableDocuments { get; } = new() {
        { OutputDepth.Float16, 1, ImagingReason.Unsupported },
        { OutputDepth.UInt8, 0, ImagingReason.NoSamples },
        { OutputDepth.UInt8, 8001, ImagingReason.Oversize },
    };

    [Theory]
    [MemberData(nameof(UnrenderableDocuments), DisableDiscoveryEnumeration = true)]
    public async Task ADocumentWithInvalidDepthOrLayerCountIsRefusedBeforeRendering(OutputDepth depth, int count, ImagingReason reason) {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        DocumentLayer.Raster layer = new("Ink", SolidFrame(extent, Vector4.One), BlendingMode.Normal, 1f, Visible: true);
        Seq<DocumentLayer> layers = toSeq(Enumerable.Repeat<DocumentLayer>(layer, count));

        _ = await Expect.FailReasonAsync(ImageFile.Document.From(depth, layers,
            static (_, _) => throw new InvalidOperationException("Invalid documents cannot render")), reason);
    }

    [Fact]
    public async Task APreviewOfTheWrongExtentCannotCompleteDocumentCreation() {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelExtent wrong = PixelExtent.Validated(3, 2).ThrowIfFail();
        DocumentLayer.Raster layer = new("Ink", SolidFrame(extent, Vector4.One), BlendingMode.Normal, 1f, Visible: true);

        _ = await Expect.FailReasonAsync(ImageFile.Document.From(OutputDepth.UInt8, [layer],
            (_, _) => IO.pure(SolidFrame(wrong, Vector4.One))), ImagingReason.Mismatch);
    }

    private static PixelFrame SolidFrame(PixelExtent extent, Vector4 color)
        => new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb), PixelSamples.Fill(PixelSamples.Create(extent.Width, extent.Height, _ => color)));

    private static byte[] ReadTag37724(string path) {
        using Tiff tiff = TiffTests.OpenTagged(path, new TiffFieldInfo((TiffTag)37724, TiffFieldInfo.Variable2, TiffFieldInfo.Variable2, TiffType.UNDEFINED, FieldBit.Custom, okToChange: true, passCount: true, "ImageSourceData"));
        FieldValue[] field = tiff.GetField((TiffTag)37724);
        Assert.NotNull(field);
        return field[1].GetBytes();
    }

    private static string ReadFourCc(BinaryReader reader) => Encoding.ASCII.GetString(reader.ReadBytes(4));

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
        return (
            blocks.Where(static block => block.Key is "inul").Select(static block => Encoding.Unicode.GetString(block.Data, 4, (int)BinaryPrimitives.ReadUInt32LittleEndian(block.Data) * 2)).Last(),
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
}
