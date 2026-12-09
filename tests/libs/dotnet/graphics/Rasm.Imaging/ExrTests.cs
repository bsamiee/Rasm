using System.Drawing;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ExrTests : IDisposable {

    // --- [WRITING]

    [Fact]
    public async Task CroppedExrStoresAssociatedHalfColorAndFullPrecisionDepth() {
        Point origin = new(2, 1);
        PixelExtent size = (PixelExtent)PixelExtent.Validated(3, 2);
        PixelExtent extent = (PixelExtent)PixelExtent.Validated(7, 5);
        float[] colors = [
            4f, 2f, -1f, 0.25f, 0.5f, 3f, 5f, 0f, 6f, -2f, 1f, 1f,
            2f, 1f, 0.25f, 0.5f, 3f, 6f, 2f, 1f, 8f, 10f, -4f, 0.125f,
        ];
        float[] distances = [
            1.0001f, 1.0001f, 1.0001f, 0.25f, 72719f, 72719f, 72719f, 0f, 4.25f, 4.25f, 4.25f, 1f,
            13.625f, 13.625f, 13.625f, 1f, 3.75f, 3.75f, 3.75f, 0.5f, 9.375f, 9.375f, 9.375f, 0.125f,
        ];
        PixelFrame beauty = new(origin, size, extent, block => colors.CopyTo(block));
        PixelFrame depth = new(origin, size, extent, block => distances.CopyTo(block));
        ImageFile file = new ImageFile.Exr([new(None, beauty, ExrChannels.Rgba), new("depth", depth, ExrChannels.Z)], OutputDepth.Float16, ExrCompression.Zip, None, Multipart: false);
        string path = Path.Combine(_folder.FullName, "crop.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await file.Write(new FileMetadata("Rasm.Imaging.Tests", DateTimeOffset.UnixEpoch, 72, Empty), stream).RunAsync(cancellation);
        await ImageProbe.RunAsync("inspect-exr", path, cancellation);
    }

    // --- [READING]

    [Fact]
    public async Task NamedExrLayerUsesDisplayWindowOriginAndPreservesEmissivePixels() {
        string path = Path.Combine(_folder.FullName, "offset.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await ImageProbe.RunAsync("write-exr", path, cancellation);

        PixelFrame frame = await ImageFile.Read(path, "beauty").RunAsync(cancellation);

        Assert.Equal(new Rectangle(0, 0, 4, 3), frame.Window);
        Assert.Equal([
            0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f,
            0.5f, 3f, 5f, 0f, 3f, -2f, 6f, 1f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f,
            -2f, 5f, 6f, 0.25f, 8f, -2f, 3f, 0.5f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f,
        ], frame.Block.ToArray());
    }

    // --- [FIXTURES]

    private readonly DirectoryInfo _folder = Directory.CreateTempSubdirectory();

    public void Dispose() => _folder.Delete(recursive: true);
}
