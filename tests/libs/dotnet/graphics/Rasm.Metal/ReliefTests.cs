using System.Numerics;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ReliefTests(TestHost host) {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(5, 4).ThrowIfFail();

    private async Task<Vector3[]> NormalsAsync(Vector2 rise, Vector2 texel, WrapMode edges) {
        CancellationToken token = TestContext.Current.CancellationToken;
        using IMTLTexture heights = TextureSamples.Texture(host.Device, s_extent, PixelSamples.Create(s_extent.Width, s_extent.Height,
            sample => new Vector4(sample.X * rise.X + sample.Y * rise.Y)));
        using IMTLTexture normals = TextureSamples.Texture(host.Device, s_extent, new Vector4[s_extent.Width * s_extent.Height]);
        using Submission drawn = await TestHost.Renderer.HeightNormals(heights, texel, normals, (edges, edges)).RunAsync(token);
        _ = await drawn.Completed.RunAsync(token);
        return [.. TextureSamples.Read(normals).Select(static normal => normal.AsVector3())];
    }

    [Theory]
    [InlineData(0.001f, 0.002f, -2f, 0.5f)]
    [InlineData(0.004f, 0.0005f, -0.5f, 2f)]
    public async Task ARampLeansItsNormalByItsRiseOverTheTexelSizeInMeters(float width, float height, float left, float up) {
        Vector3[] normals = await NormalsAsync(rise: new(0.002f, 0.001f), texel: new(width, height), WrapMode.Clamp);

        Vector3 expected = Vector3.Normalize(new(left, up, 1f));
        Assert.All(normals, normal => Expect.Close(expected, normal, 1e-4));
    }

    [Fact]
    public async Task APeriodicEdgeTakesItsSlopeAcrossTheSeam() {
        Vector3[] normals = await NormalsAsync(rise: new(0.001f, 0f), texel: new(0.001f), WrapMode.Periodic);

        Expect.Close(Vector3.Normalize(new(1.5f, 0f, 1f)), normals[0], 1e-4);
        Expect.Close(Vector3.Normalize(new(-1f, 0f, 1f)), normals[s_extent.Width / 2], 1e-4);
    }
}
