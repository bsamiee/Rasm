using MaterialStudio.Editing;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Plotting;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HistoryEditorTests {
    private static readonly Key s_years = new Key.Named("years");

    private static AgedEvent Aged(params Seq<Knot<double>> knots)
        => new(new Key.Named("soot"), "Soot", new Driven<double>(0d).Follow(s_years, Some(new Response<double>(knots))));

    private static AxisRange Years(AgedEvent aged) => Assert.IsType<Cue.Clip>(AgedEvent.Timed.Get(aged)).Span;

    private static double Amount(AgedEvent aged, double years) => aged.Amount.In(driver => driver == s_years ? Some(years) : None);

    [Fact]
    public void AnEventLastsFromItsFirstChangeToItsLast() {
        AxisRange years = Years(Aged(new(0d, 0d), new(12d, 0d), new(30d, 0.8), new(50d, 0.8)));

        Assert.Equal((12f, 30f), (years.From, years.To));
    }

    [Fact]
    public void AMovedEventComesOnTheSameWayOnlyLater() {
        AgedEvent soot = Aged(new(0d, 0d), new(12d, 0d), new(20d, 0.6), new(30d, 0.8), new(50d, 0.8));
        AgedEvent moved = AgedEvent.Timed.Set(new Cue.Clip(AxisRange.Validated(17f, 35f).ThrowIfFail()), soot);

        Assert.Equal((17f, 35f), (Years(moved).From, Years(moved).To));
        Assert.All([6d, 14d, 20d, 26d, 40d], year => Assert.Equal(Amount(soot, year), Amount(moved, year + 5d), 9));
    }

    [Fact]
    public void AnEventDraggedByItsEndKeepsItsStartAndReachesItsAmountSooner() {
        AgedEvent soot = Aged(new(0d, 0d), new(10d, 0d), new(30d, 0.8));
        AgedEvent sooner = AgedEvent.Timed.Set(new Cue.Clip(AxisRange.Validated(10f, 20f).ThrowIfFail()), soot);

        Assert.Equal(0d, Amount(sooner, 10d), 9);
        Assert.Equal(0.8, Amount(sooner, 20d), 9);
        Assert.True(Amount(sooner, 15d) > Amount(soot, 15d));
    }

    [Fact]
    public void AnEventOfOneDateIsAPointThatMovesWhole() {
        AgedEvent repair = Aged(new Knot<double>(22d, 1d));
        AgedEvent later = AgedEvent.Timed.Set(new Cue.Point(31f), repair);

        Assert.Equal(new Cue.Point(22f), AgedEvent.Timed.Get(repair));
        Assert.Equal(new Cue.Point(31f), AgedEvent.Timed.Get(later));
    }
}
