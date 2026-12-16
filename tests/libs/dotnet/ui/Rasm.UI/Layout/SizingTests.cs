using CsCheck;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using Xunit;

namespace Rasm.UI.Tests.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SizingTests {

    // --- [FIXTURES]

    private static Limits Within(float least, float most) => new(Some<Metric>(new Metric.Points(least)), Some<Metric>(new Metric.Points(most)));

    // --- [LIMITS]

    [Fact]
    public void LimitsClampedHoldsValuesWithinMinAndMaxAndRaisesMaxBelowMin() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));

        Limits inverted = Within(10f, 5f);
        Assert.Equal(10f, inverted.Clamped(1f, theme));
        Assert.Equal(10f, inverted.Clamped(100f, theme));

        Limits unbounded = new(Some<Metric>(new Metric.Points(4f)), None);
        Assert.Equal(4f, unbounded.Clamped(1f, theme));
        Assert.Equal(100f, unbounded.Clamped(100f, theme));

        Gen.Float[0f, 50f].Select(Gen.Float[0f, 50f], Gen.Float[-100f, 200f]).Sample((least, span, x) => {
            float clamped = Within(least, least + span).Clamped(x, theme);
            Assert.InRange(clamped, least, least + span);
        });
    }

    // --- [SHARES]

    [Fact]
    public void SizingSharedShrinksGrowTierBeforeFitAndLeavesFixedUnchanged() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Seq<Sizing> sizes = [
            new Sizing.Fixed(new Metric.Points(60f)),
            Sizing.Content with { Limits = Within(20f, 100f) },
            Sizing.Fill with { Limits = Within(10f, 200f) },
        ];
        Seq<float> content = [60f, 80f, 80f];

        Seq<float> mildDeficit = Sizing.Shared(sizes, content, 170f, theme);
        Assert.Equal(60f, mildDeficit[0], precision: 3);
        Assert.Equal(80f, mildDeficit[1], precision: 3);
        Assert.Equal(30f, mildDeficit[2], precision: 3);

        Seq<float> deepDeficit = Sizing.Shared(sizes, content, 120f, theme);
        Assert.Equal(60f, deepDeficit[0], precision: 3);
        Assert.Equal(50f, deepDeficit[1], precision: 3);
        Assert.Equal(10f, deepDeficit[2], precision: 3);
    }

    [Fact]
    public void SizingSharedWaterFillsGrowWeightsRespectingMaxCaps() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Seq<Sizing> sizes = [
            new Sizing.Grow(Factor.Validated(1f).ThrowIfFail()) { Limits = Within(0f, 50f) },
            new Sizing.Grow(Factor.Validated(1f).ThrowIfFail()) { Limits = Within(0f, 200f) },
            new Sizing.Grow(Factor.Validated(2f).ThrowIfFail()) { Limits = Within(0f, 200f) },
        ];
        Seq<float> allocated = Sizing.Shared(sizes, [0f, 0f, 0f], 200f, theme);

        Assert.Equal(50f, allocated[0], precision: 3);
        Assert.Equal(50f, allocated[1], precision: 3);
        Assert.Equal(100f, allocated[2], precision: 3);
    }

    [Fact]
    public void SizingSharedConservesSpaceAndRespectsLimitsAcrossGeneratedInputs() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Gen.Float[1f, 5f].Select(Gen.Float[1f, 5f], Gen.Float[10f, 80f], Gen.Float[10f, 80f], Gen.Float[0f, 200f]).Sample((w1, w2, cap1, cap2, space) => {
            Seq<Sizing> sizes = [
                new Sizing.Grow(Factor.Validated(w1).ThrowIfFail()) { Limits = Within(0f, cap1) },
                new Sizing.Grow(Factor.Validated(w2).ThrowIfFail()) { Limits = Within(0f, cap2) },
            ];
            Seq<float> result = Sizing.Shared(sizes, [0f, 0f], space, theme);
            Assert.InRange(result[0], 0f, cap1 + 1e-3f);
            Assert.InRange(result[1], 0f, cap2 + 1e-3f);
            Assert.Equal(float.Min(space, cap1 + cap2), result[0] + result[1], precision: 2);
        });
    }

    [Fact]
    public void SizingSharedReturnsBasisOnInfiniteSpace() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Seq<Sizing> sizes = [new Sizing.Fixed(new Metric.Points(40f)), Sizing.Content, new Sizing.Share(Fraction.Half)];
        Seq<float> result = Sizing.Shared(sizes, [40f, 25f, 30f], float.PositiveInfinity, theme);
        Assert.Equal([40f, 25f, 30f], result);
    }
}
