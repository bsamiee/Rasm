using CsCheck;
using Rasm.UI.Input;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GestureTests {

    [Fact]
    public void AccumulatedComposesMagnifyMultiplicativelyAndPressUpdatedEnforcesSlop() {
        Gen.Float[-0.4f, 2f].Select(Gen.Float[-0.4f, 2f], Gen.Float[-0.4f, 2f]).Sample(static (m1, m2, m3) => {
            Gesture.Magnify g1 = new(SKPoint.Empty, m1);
            Gesture.Magnify g2 = new(SKPoint.Empty, m2);
            Gesture.Magnify g3 = new(SKPoint.Empty, m3);

            Gesture.Magnify left = Assert.IsType<Gesture.Magnify>(g1.Accumulated(g2).Bind(g => g.Accumulated(g3)).IfNone(static () => throw new InvalidOperationException()));
            Gesture inner = g2.Accumulated(g3).IfNone(static () => throw new InvalidOperationException());
            Gesture.Magnify right = Assert.IsType<Gesture.Magnify>(g1.Accumulated(inner).IfNone(static () => throw new InvalidOperationException()));
            float expected = (1f + m1) * (1f + m2) * (1f + m3) - 1f;
            Assert.Equal(expected, left.Magnification, 1e-3f);
            Assert.Equal(left.Magnification, right.Magnification, 1e-3f);
        });

        Gesture.Press start = new(new SKPoint(10f, 10f), None, PointerButton.Primary, 1);
        Gesture.Press withinSlop = start.Updated(new PointerSample(new SKPoint(11f, 11f)), slop: 5f, NodaTime.Duration.Zero);
        Assert.True(withinSlop.Dragged.IsNone);

        Gesture.Press beyondSlop = withinSlop.Updated(new PointerSample(new SKPoint(20f, 10f)), slop: 5f, NodaTime.Duration.Zero);
        Assert.Equal(Some(new SKPoint(20f, 10f)), beyondSlop.Dragged);
        Assert.Single(beyondSlop.Trail);
    }
}
