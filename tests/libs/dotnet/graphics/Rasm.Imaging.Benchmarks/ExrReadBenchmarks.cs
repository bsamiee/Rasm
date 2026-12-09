using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[MedianColumn]
[StdDevColumn]
[MemoryDiagnoser]
public class ExrReadBenchmarks {

    // --- [FIXTURES]

    private readonly string _path = Path.Combine(Path.GetTempPath(), $"rasm-imaging-{Guid.NewGuid():N}.exr");

    [GlobalSetup]
    public async Task PrepareFixtureAsync() {
        PixelExtent size = (PixelExtent)PixelExtent.Validated(1440, 960);
        PixelExtent extent = (PixelExtent)PixelExtent.Validated(1536, 1024);
        Vector4 topLeft = new(0.75f, 0.5f, 1.25f, 0.5f);
        Vector4 bottomLeft = new(-1f, 2f, 4f, 0f);
        Vector4 bottomRight = new(1.5f, -0.5f, 2f, 0.25f);
        PixelFrame frame = new(new Point(32, 16), size, extent, block => {
            Span<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(block);
            for (int index = 0; index < pixels.Length; index++)
                pixels[index] = new Vector4(index % 2053 / 1024f, index % 509 / 256f, index % 1021 / 512f, ((index % 8) + 1) / 8f);
            pixels[0] = topLeft;
            pixels[^size.Width] = bottomLeft;
            pixels[^1] = bottomRight;
        });
        ImageFile file = new ImageFile.Exr([new("beauty", frame, ExrChannels.Rgba)], OutputDepth.Float16, ExrCompression.Zip, None, Multipart: false);
        try {
            await using (FileStream stream = File.Create(_path))
                await file.Write(new FileMetadata("Rasm.Imaging.Benchmarks", DateTimeOffset.UnixEpoch, 72, Empty), stream).RunAsync(CancellationToken.None).ConfigureAwait(false);

            PixelFrame decoded = await ReadExrAsync().ConfigureAwait(false);
            Rectangle crop = frame.Window;
            if (decoded.Window != new Rectangle(0, 0, extent.Width, extent.Height)
                || decoded.View.Span[0, 0] != Vector4.Zero
                || decoded.View.Span[crop.Top, crop.Left] != topLeft
                || decoded.View.Span[crop.Bottom - 1, crop.Left] != bottomLeft
                || decoded.View.Span[crop.Bottom - 1, crop.Right - 1] != bottomRight)
                throw new InvalidDataException($"EXR fixture {_path} did not decode to its expected display window and corner samples");
        } catch {
            DeleteFixture();
            throw;
        }
    }

    [GlobalCleanup]
    public void DeleteFixture() => File.Delete(_path);

    // --- [READING]

    [Benchmark]
    public ValueTask<PixelFrame> ReadExrAsync() => ImageFile.Read(_path, "beauty").RunAsync(CancellationToken.None);
}
