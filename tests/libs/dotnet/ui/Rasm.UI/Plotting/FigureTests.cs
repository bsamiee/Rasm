using System.Collections.Generic;
using System.Numerics;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.UI.Tests.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FigureTests {

    [Theory]
    [InlineData(-100_000f, 100_000f, 0f, 1f)]
    [InlineData(100_000f, -100_000f, 1f, 0f)]
    public void GraphEdgesSampleOnlyVisibleDeviceColumns(float from, float to, float start, float end) {
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(1_000f, 100f));
        List<float> evaluated = [];
        Figure.Graph graph = new(AxisRange.Validated(from, to).ThrowIfFail(), x => {
            evaluated.Add(x);
            return x;
        });
        Pen pen = Pen.Hit with { Device = SKMatrix.CreateScale(2f, 8f) };
        using SKPathBuilder builder = new();
        graph.Edges(builder, frame, pen);
        using SKPath path = builder.Detach();

        Assert.Equal(2_001, evaluated.Count);
        Assert.Equal(start, evaluated[0]);
        Assert.Equal(end, evaluated[^1]);
        Assert.All(evaluated, static x => Assert.InRange(x, 0f, 1f));
        Assert.Equal(frame.Point(new Vector2(start)), path.GetPoint(0));
        Assert.Equal(frame.Point(new Vector2(end)), path.LastPoint);
    }

    [Fact]
    public void GraphEdgesInvertReversedLogColumnsAndKeepGaps() {
        Axis.Log horizontal = Axis.Log.Validated(AxisRange.Validated(256f, 1f).ThrowIfFail(), 2f).ThrowIfFail();
        PlotPlane.Cartesian plane = new(horizontal, new Axis.Linear(AxisRange.Validated(0f, 8f).ThrowIfFail()));
        PlotFrame frame = plane.In(SKRect.Create(128f, 64f));
        List<float> evaluated = [];
        Figure.Graph graph = new(AxisRange.Validated(0f, 16f).ThrowIfFail(), x => {
            evaluated.Add(x);
            return x is > 2f and < 8f ? float.NaN : MathF.Log2(x);
        });
        using SKPathBuilder builder = new();
        graph.Edges(builder, frame, Pen.Hit);
        using SKPath path = builder.Detach();

        Assert.Equal(1f, evaluated[0]);
        Assert.Equal(16f, evaluated[^1]);
        Assert.All(evaluated.Zip(evaluated.Skip(1)), pair =>
            Assert.InRange((horizontal.Fraction(pair.First) - horizontal.Fraction(pair.Second)) * frame.Pixels(PhysicalAxis.Horizontal), 0.98f, 1.001f));
        Assert.Equal(frame.Point(new Vector2(1f, 0f)), path.GetPoint(0));
        Assert.Equal(frame.Point(new Vector2(16f, 4f)), path.LastPoint);
        Assert.True(graph.Hits(frame, frame.Point(new Vector2(1.5f, MathF.Log2(1.5f))), 0.1f));
        Assert.False(graph.Hits(frame, frame.Point(new Vector2(4f, 2f)), 0.1f));
        Assert.True(graph.Hits(frame, frame.Point(new Vector2(12f, MathF.Log2(12f))), 0.1f));
        Assert.True(graph.Nearest(frame, frame.Point(new Vector2(32f, 5f)), None).IsNone);
    }

    [Fact]
    public void GraphOutsideVisibleDomainSkipsEvaluation() {
        Axis.Warped horizontal = new(AxisRange.Unit,
            static x => x is >= 0f and <= 1f ? x : throw FailException.ForFailure("the axis transform is defined on its display domain"),
            static x => x);
        PlotFrame frame = new PlotPlane.Cartesian(horizontal, new Axis.Linear(AxisRange.Unit)).In(SKRect.Create(256f, 128f));
        Figure.Graph graph = new(AxisRange.Validated(2f, 4f).ThrowIfFail(), static _ => throw FailException.ForFailure("the graph domain lies outside the view"));
        using SKPathBuilder builder = new();
        graph.Edges(builder, frame, Pen.Hit);
        using SKPath path = builder.Detach();

        Assert.True(path.IsEmpty);
        Assert.False(graph.Hits(frame, new SKPoint(128f, 64f), 1f));
        Assert.True(graph.Nearest(frame, new SKPoint(128f, 64f), None).IsNone);
    }
}
