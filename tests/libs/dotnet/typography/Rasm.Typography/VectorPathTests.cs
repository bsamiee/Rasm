using Rasm.Geometry.Curves;
using SkiaSharp;
using Xunit;

namespace Rasm.Typography.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VectorPathTests {
    [Fact]
    public void DrawingAnOutlineKeepsEachConicWeightAndClosesOnlyItsOwnContour() {
        using SKPathBuilder builder = new();
        builder.MoveTo(1f, 2f);
        builder.ConicTo(3f, 9f, 6f, 4f, 0.5f);
        builder.LineTo(6f, 1f);
        builder.Close();
        builder.MoveTo(-5f, -4f);
        builder.QuadTo(-2f, 7f, 0f, 1f);
        builder.CubicTo(2f, 3f, 3f, 6f, 4f, 2f);
        builder.ConicTo(5f, 1f, 7f, 2f, 1.5f);
        builder.MoveTo(8f, 1f);
        builder.LineTo(9f, 5f);
        builder.LineTo(10f, 1f);
        builder.Close();
        using SKPath native = builder.Detach();
        VectorPath expected = new(
            new VectorSubpath(new(1, 2), [
                new VectorSegment.Quadratic(new(3, 9), new(6, 4)) { Weight = 0.5d },
                new VectorSegment.Line(new(6, 1)),
            ], Closed: true),
            new VectorSubpath(new(-5, -4), [
                new VectorSegment.Quadratic(new(-2, 7), new(0, 1)),
                new VectorSegment.Cubic(new(2, 3), new(3, 6), new(4, 2)),
                new VectorSegment.Quadratic(new(5, 1), new(7, 2)) { Weight = 1.5d },
            ]),
            new VectorSubpath(new(8, 1), [new VectorSegment.Line(new(9, 5)), new VectorSegment.Line(new(10, 1))], Closed: true));

        Assert.Equal(expected, native.Outline());
        RoundTrip(native, expected);
    }

    [Fact]
    public void AnObliqueQuarterEllipseReachesItsVerticalExtremeBetweenTheEndpoints() {
        double rotation = double.RadiansToDegrees(double.Atan2(6d, 8d));
        VectorSegment.Arc arc = new(-10d, 5d, rotation, Large: false, Sweep: true, new(-3, 4));
        VectorPath path = new(new VectorSubpath(new(8, 6), [arc]));

        using SKPath drawn = path.Drawn();
        SKRect bounds = drawn.TightBounds;

        Assert.Equal(-3f, bounds.Left, 0.0001f);
        Assert.Equal(8f, bounds.Right, 0.0001f);
        Assert.Equal(4f, bounds.Top, 0.0001f);
        Assert.Equal(float.Hypot(6f, 4f), bounds.Bottom, 0.0001f);
        RoundTrip(drawn, drawn.Outline());
    }

    [Theory]
    [InlineData(false, true, 6f, 2f)]
    [InlineData(false, false, 2f, 2f)]
    [InlineData(true, true, 12f, 4f)]
    [InlineData(true, false, -4f, 0f)]
    public void ARotatedEllipseKeepsItsSweepAndExtentThroughSkia(bool large, bool sweep, float x, float y) {
        VectorSegment.Arc arc = new(4d, 8d, 90d, large, sweep, new(0, 4));
        VectorPath path = new(new VectorSubpath(new(8, 0), [arc]));
        using SKPath drawn = path.Drawn();
        VectorPath outline = drawn.Outline();

        Assert.True(drawn.Contains(x, y));
        Assert.False(drawn.Contains(8f - x, 4f - y));
        Assert.False(Assert.Single(outline.Subpaths).Closed);
        Assert.Equal(path.Length, outline.Length, 0.0001d);
        RoundTrip(drawn, outline);
    }

    private static void RoundTrip(SKPath original, VectorPath outline) {
        using SKPath redrawn = outline.Drawn();
        Assert.Equal(original.Points, redrawn.Points);
        Assert.Equal(original.VerbCount, redrawn.VerbCount);
        Assert.Equal(outline, redrawn.Outline());
    }
}
