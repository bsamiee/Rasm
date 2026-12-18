using System.Numerics;
using Xunit;

namespace Rasm.Testing.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PixelSamplesTests {
    [Fact]
    public void SamplesRunAlongARowBeforeTheNextRowBegins()
        => Assert.Equal<Vector4>(
            [new(0f, 0f, 0f, 0f), new(1f, 0f, 1f, 0f), new(2f, 0f, 2f, 0f), new(0f, 1f, 3f, 0f), new(1f, 1f, 4f, 0f), new(2f, 1f, 5f, 0f)],
            PixelSamples.Create(3, 2, static at => new Vector4(at.X, at.Y, at.Index, 0f)));
}
