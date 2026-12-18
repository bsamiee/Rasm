using System.Numerics;
using System.Runtime.InteropServices;
using Xunit;

namespace Rasm.Testing.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PixelSamplesTests {
    [Fact]
    public void SamplesRunAlongARowBeforeTheNextRowBegins()
        => Assert.Equal(
            [new(0f, 0f, 0f, 0f), new(1f, 0f, 1f, 0f), new(2f, 0f, 2f, 0f), new(0f, 1f, 3f, 0f), new(1f, 1f, 4f, 0f), new(2f, 1f, 5f, 0f)],
            PixelSamples.Create(3, 2, static at => new Vector4(at.X, at.Y, at.Index, 0f)));

    [Fact]
    public void GeneratedSamplesFillOnlyTheRequestedRgbaBlock() {
        Action<Span<float>> fill = PixelSamples.Fill(3, 2, static at => new(at.X + 2f, at.Y - 1f, at.Index, 0.25f));
        float[] storage = [.. Enumerable.Repeat(float.NaN, 26)];

        fill(storage.AsSpan(1, 24));

        Assert.Equal([
            float.NaN,
            2f, -1f, 0f, 0.25f, 3f, -1f, 1f, 0.25f, 4f, -1f, 2f, 0.25f,
            2f, 0f, 3f, 0.25f, 3f, 0f, 4f, 0.25f, 4f, 0f, 5f, 0.25f,
            float.NaN,
        ], storage);
    }

    [Fact]
    public void UniformSamplesRepeatAllFourLanes() {
        Vector4 value = new(-2f, 0.5f, 4f, 0.25f);
        Vector4[] pixels = PixelSamples.Create(3, 1, value);
        float[] channels = [.. Enumerable.Repeat(float.NaN, 10)];

        PixelSamples.Fill(2, 1, value)(channels.AsSpan(1, 8));

        Assert.Equal([value, value, value], pixels);
        Assert.Equal([float.NaN, -2f, 0.5f, 4f, 0.25f, -2f, 0.5f, 4f, 0.25f, float.NaN], channels);
    }

    [Theory]
    [InlineData(7)]
    [InlineData(9)]
    public void FillersRejectIncorrectChannelCountsBeforeWriting(int length) {
        Action<Span<float>> generated = PixelSamples.Fill(1, 2, static _ => throw new InvalidOperationException());
        Action<Span<float>> repeated = PixelSamples.Fill(1, 2, Vector4.One);
        Action<Span<float>> borrowed = PixelSamples.Fill(new Vector4[] { Vector4.UnitW, Vector4.One });
        float[] storage = new float[length];

        Assert.Throws<ArgumentOutOfRangeException>("block", () => generated(storage));
        Assert.Throws<ArgumentOutOfRangeException>("block", () => repeated(storage));
        Assert.Throws<ArgumentOutOfRangeException>("block", () => borrowed(storage));
        Assert.Equal(new float[length], storage);
    }

    [Fact]
    public void FillRejectsAnExtentWhoseRgbaChannelsCannotFitInASpan()
        => Assert.Throws<OverflowException>(static () => _ = PixelSamples.Fill(int.MaxValue / 4 + 1, 1, Vector4.One));

    [Fact]
    public void BorrowedSamplesReadTheSourceSliceAtFillTimeAndPermitOverlap() {
        Vector4 first = new(-0.5f, 2f, 0.75f, 0.25f);
        Vector4 last = new(0.5f, -1f, 3f, 0.75f);
        Vector4[] storage = [Vector4.Zero, Vector4.Zero, last, Vector4.UnitW];
        Action<Span<float>> fill = PixelSamples.Fill(storage.AsMemory(1, 2));

        storage[1] = first;
        fill(MemoryMarshal.Cast<Vector4, float>(storage.AsSpan(2)));

        Assert.Equal([Vector4.Zero, first, first, last], storage);
    }
}
