using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Parts;
using Xunit;

namespace Rasm.UI.Tests.Parts;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GripsTests {

    // --- [UNIT_VALUES]

    [Fact]
    public void RectMovedSupportsAllNineAnchorsAndAspectLock() {
        UnitRect initial = new(new UnitPoint(Fraction.Clamped(0.2f), Fraction.Clamped(0.2f)), new UnitPoint(Fraction.Clamped(0.6f), Fraction.Clamped(0.6f)));

        UnitRect translated = Grips.Rect(None).Moved(initial, [new Grip(new Key.Ordinal(4u), new Vector2(0.95f, 0.95f))], KeyModifiers.None).Value;
        Assert.Equal(0.4f, Width(translated), 3);
        Assert.Equal(0.4f, Height(translated), 3);
        Assert.Equal(1f, (float)translated.High.X, 3);
        Assert.Equal(1f, (float)translated.High.Y, 3);

        UnitRect locked = Grips.Rect(Factor.Validated(2f).ToOption()).Moved(initial, [new Grip(new Key.Ordinal(8u), new Vector2(0.8f, 0.5f))], KeyModifiers.None).Value;
        Assert.Equal(0.6f, Width(locked), 3);
        Assert.Equal(0.3f, Height(locked), 3);
        Assert.Equal(2f, Width(locked) / Height(locked), 3);

        UnitRect topEdge = Grips.Rect(Factor.Validated(2f).ToOption()).Moved(initial, [new Grip(new Key.Ordinal(1u), new Vector2(0.5f, 0.3f))], KeyModifiers.None).Value;
        Assert.Equal(0.3f, Height(topEdge), 3);
        Assert.Equal(0.6f, Width(topEdge), 3);
    }

    // --- [FIXTURES]

    private static float Width(UnitRect rect) => (float)rect.High.X - (float)rect.Low.X;

    private static float Height(UnitRect rect) => (float)rect.High.Y - (float)rect.Low.Y;
}
