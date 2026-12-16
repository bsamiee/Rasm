using System.Buffers.Binary;
using System.Drawing;
using System.Globalization;
using System.IO.Compression;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using BitMiracle.LibTiff.Classic;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Testing;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Imaging.Tests;


public sealed class DocumentPsdTests(Fixtures fixtures) {
    private static readonly FileMetadata s_metadata = new("Studio", DateTimeOffset.UnixEpoch, 72d, Empty);


    [Theory]
    [InlineData("uint8", "nrTM", "ryaL", 1)]
    [InlineData("uint16", "61tM", "61rL", 2)]
    [InlineData("float32", "23tM", "23rL", 4)]
    public async Task DocumentWritesSpecCompliantLittleEndianPhotoshopTiff37724AcrossDepths(string depthKey, string expectedTransKey, string expectedLayerKey, int sampleBytes) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputDepth depth = OutputDepth.Get(depthKey);
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelFrame baseFrame = SolidFrame(extent, new(0.25f, 0.5f, 0.75f, 1f));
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

        string path = Path.Combine(folder.FullName, $"doc-{depthKey}.tif");
        await using (FileStream stream = File.Create(path))
            await document.Write(s_metadata, stream).RunAsync(cancellation);

        byte[] raw = ReadTag37724(path);
        ReadOnlySpan<byte> header = "Adobe Photoshop Document Data Block\0"u8;
        Assert.True(raw.AsSpan().StartsWith(header));

        using BinaryReader reader = new(new MemoryStream(raw, header.Length, raw.Length - header.Length));
        Assert.Equal("MIB8", ReadFourCc(reader));
        Assert.Equal(expectedTransKey, ReadFourCc(reader));
        Assert.Equal(0u, reader.ReadUInt32());

        Assert.Equal("MIB8", ReadFourCc(reader));
        Assert.Equal(expectedLayerKey, ReadFourCc(reader));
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

        byte[] baseAlphaCompressed = reader.ReadBytes((int)parsed[0].ChannelLengths[0]);
        Assert.Equal((ushort)(sampleBytes is sizeof(byte) ? 2 : 3), BinaryPrimitives.ReadUInt16LittleEndian(baseAlphaCompressed));
        byte[] baseAlphaRaw = DecompressZlib(baseAlphaCompressed.AsSpan(2));
        Assert.Equal(extent.Width * extent.Height * sampleBytes, baseAlphaRaw.Length);

        byte[] baseRedCompressed = reader.ReadBytes((int)parsed[0].ChannelLengths[1]);
        byte[] baseRedRaw = DecompressZlib(baseRedCompressed.AsSpan(2));
        Assert.Equal(extent.Width * extent.Height * sampleBytes, baseRedRaw.Length);
        float decodedRed = sampleBytes switch {
            sizeof(byte) when baseRedRaw is [var sample, ..] => (float)sample / byte.MaxValue,
            sizeof(ushort) when BinaryPrimitives.TryReadUInt16BigEndian(baseRedRaw, out ushort sample) => (float)sample / ushort.MaxValue,
            sizeof(float) => BinaryPrimitives.ReadSingleBigEndian([.. Enumerable.Sequence(0, 6, 2).Select(at => (byte)(baseRedRaw.Take(at + 1).Sum(static sample => sample) % 256))]),
            _ => throw FailException.ForFailure(string.Create(CultureInfo.InvariantCulture, $"Could not read a {sampleBytes}-byte sample from the red channel")),
        };
        Assert.Equal(0.25f, decodedRed, depth == OutputDepth.UInt8 ? 1e-2f : 1e-4f);
    }

    [Theory]
    [InlineData("uint8")]
    [InlineData("uint16")]
    [InlineData("float32")]
    public async Task ReopeningPreservesTheEditableMaskSeparatelyFromTheFlattenedPreview(string depthKey) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelFrame mask = new(Point.Empty, extent, extent, new PixelContent.Values(),
            static block => ((float[])[0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f]).CopyTo(block));
        DocumentLayer.Raster ink = new("Ink", SolidFrame(extent, new(1f, 0f, 0f, 1f)), BlendingMode.Multiply, 1f, Visible: true) { Mask = Some(mask) };
        DocumentLayer.Raster hidden = new("Draft", SolidFrame(extent, Vector4.UnitW), BlendingMode.Normal, 1f, Visible: false);
        DocumentLayer.Folder group = new("試し", None, 1f, Visible: true, Open: false, [ink, hidden]);
        PixelFrame preview = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb),
            static block => ((float[])[1f, 0f, 0f, 1f, 1f, 1f, 1f, 1f]).CopyTo(block));
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        ImageFile.Document document = await ImageFile.Document.From(OutputDepth.Get(depthKey),
            [new DocumentLayer.Raster("Paper", SolidFrame(extent, Vector4.One), BlendingMode.Normal, 1f, Visible: true), group],
            (_, _) => IO.pure(preview)).RunAsync(cancellation);
        string path = Path.Combine(folder.FullName, "layers.tif");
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
        Assert.Equal(1f, coverage.View.Span[0, 0].W);
        Assert.Equal(0f, coverage.View.Span[0, 1].W);
        Assert.Equal(0f, painted.Frame.View.Span[0, 1].Y);
        Assert.Equal(1f, reopened.Merged.View.Span[0, 1].Y);
        Assert.Contains("Ink", await ImageFile.Layers(path).RunAsync(cancellation), StringComparer.Ordinal);
    }


    [Fact]
    public async Task DocumentRejectsUnsupportedDepthOversizeCountEmptyLayersAndRenderMismatch() {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelFrame frame = SolidFrame(extent, Vector4.One);
        DocumentLayer.Raster layer = new("Layer", frame, BlendingMode.Normal, 1f, Visible: true);
        Func<PixelPass, PixelExtent, IO<PixelFrame>> okRender = static (_, size) => IO.pure(SolidFrame(size, Vector4.One));

        _ = await Expect.FailReasonAsync(ImageFile.Document.From(OutputDepth.Float16, [layer], okRender), ImagingReason.Unsupported);
        _ = await Expect.FailReasonAsync(ImageFile.Document.From(OutputDepth.UInt8, [], okRender), ImagingReason.NoSamples);

        Seq<DocumentLayer> tooMany = toSeq(Enumerable.Repeat<DocumentLayer>(layer, 8001));
        _ = await Expect.FailReasonAsync(ImageFile.Document.From(OutputDepth.UInt8, tooMany, okRender), ImagingReason.Oversize);

        PixelExtent wrong = PixelExtent.Validated(4, 4).ThrowIfFail();
        _ = await Expect.FailReasonAsync(ImageFile.Document.From(OutputDepth.UInt8, [layer], (_, _) => IO.pure(SolidFrame(wrong, Vector4.One))), ImagingReason.Mismatch);
    }


    private static PixelFrame SolidFrame(PixelExtent extent, Vector4 color)
        => new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb), block => MemoryMarshal.Cast<float, Vector4>(block).Fill(color));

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
