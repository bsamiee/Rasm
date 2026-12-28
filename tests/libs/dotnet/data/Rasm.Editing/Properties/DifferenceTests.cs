using System.Globalization;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Editing.Tests.Properties;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record Lot(double Heat, Unicolour Clay, Option<double> Flash);

internal sealed record Wall(double Joint, Lot Red, Lot Burnt);

internal sealed record Band(double Low, double High) : IDomains<Band> {
    public static Seq<DomainRule<Band>> Domains { get; } = [
        DomainRule.Of(static (Band band) => band.Low, static band => Scale.Free.Within(0d, band.High)),
        DomainRule.Of(static (Band band) => band.High, static band => Scale.Free.Within(band.Low, 1d)),
    ];
}

internal sealed record Stop(double At, double Value);

internal closed record Mask {
    internal sealed record Disc(double Radius) : Mask;
    internal sealed record Frame(double Width) : Mask;
}

internal sealed record Layer(Mask Mask, bool Inverted, Seq<Stop> Stops);

internal abstract record Figure {
    public double Width { get; init; }
}

internal sealed record Ring(double Bore) : Figure;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DifferenceTests {
    private static readonly QuantityFormat s_invariant = new(CultureInfo.InvariantCulture);

    private static readonly Wall s_wall = new(0.01d,
        new Lot(1_200d, new Unicolour(ColourSpace.Oklab, 0.5d, 0.1d, 0.05d), None),
        new Lot(1_280d, new Unicolour(ColourSpace.Oklab, 0.3d, 0.05d, 0.02d), Some(0.2d)));

    private static readonly Layer s_layer = new(new Mask.Disc(1d), Inverted: false, [new Stop(0d, 1d), new Stop(1d, 3d)]);

    // --- [CARRYING]

    [Fact]
    public void HalfTheHeatOfOneLotReachesAThirdDesignAlone() {
        Wall hotter = s_wall with { Joint = 0.012d, Burnt = s_wall.Burnt with { Heat = 1_380d } };
        Wall third = s_wall with { Red = s_wall.Red with { Heat = 1_100d }, Burnt = s_wall.Burnt with { Heat = 1_260d } };

        Difference<Wall> heat = Assert.Single(Differences.Between(s_wall, hotter).Rows, static row => row.Place == Seq("Burnt", "Heat"));

        Assert.Equal(third with { Burnt = third.Burnt with { Heat = 1_310d } }, heat.Over(third, 0.5d).ThrowIfFail());
        Assert.Equal((Some(s_invariant.Write(Scale.Free.Notation, 1_280d)), Some(s_invariant.Write(Scale.Free.Notation, 1_380d))), heat.Values(s_invariant));
    }

    [Fact]
    public void ALibraryUpdateLeavesWhatThePersonSetAlone() {
        Wall updated = new(0.008d, s_wall.Red with { Heat = 1_250d, Flash = Some(0.4d) }, s_wall.Burnt with { Flash = None });
        Wall own = s_wall with { Red = s_wall.Red with { Heat = 1_150d } };

        Wall taken = Differences.Between(s_wall, updated).Except(Differences.Between(s_wall, own)).Over(own).ThrowIfFail();

        Assert.Equal(new Wall(0.008d, own.Red with { Flash = Some(0.4d) }, s_wall.Burnt with { Flash = None }), taken);
    }

    [Fact]
    public void BothEndsOfARangePassTheLimitsTheOtherHadBefore() {
        Band low = new(0.1d, 0.2d);
        Band high = new(0.5d, 0.6d);
        Differences<Band> change = Differences.Between(low, high);

        Assert.Equal(high, change.Over(low).ThrowIfFail());
        Assert.Equal(low, change.Without(high).ThrowIfFail());
    }

    [Theory]
    [InlineData(1d, 10d)]
    [InlineData(0.5d, 7.5d)]
    [InlineData(0.8d, 8d)]
    public void AValueItsOwnStateHoldsPastTheLimitArrivesWholeAndStopsThereByAShare(double share, double expected) {
        Property<Stop, double> edge = Property.Of(static (Stop stop) => stop.Value) with { Domain = static _ => new Domain<double>.Measured(Scale.Free.Within(0d, 8d)) };

        Assert.Equal(expected, Assert.Single(edge.Differences(new Stop(0d, 5d), new Stop(0d, 10d))).Over(new Stop(0d, 5d), share).ThrowIfFail().Value);
    }

    [Fact]
    public void ANumberMovesAlongTheCurveOfItsScale() {
        Property<Stop, double> grain = Property.Of(static (Stop stop) => stop.Value) with {
            Domain = static _ => new Domain<double>.Measured(Scale.Free with { Curve = new ScaleCurve.Log() }),
        };

        Difference<Stop> change = Assert.Single(grain.Differences(new Stop(0d, 1e-4d), new Stop(0d, 1e-3d)));

        Assert.Equal(5e-3d * double.Sqrt(10d), change.Over(new Stop(0d, 5e-3d), 0.5d).ThrowIfFail().Value, 1e-12d);
    }

    [Fact]
    public void AColorCarriesItsOpacityWithItsShade() {
        static Lot Tinted(double light, double red, double yellow, double opacity)
            => new(0d, new Unicolour(ColourSpace.Oklab, light, red, yellow, opacity), None);

        Unicolour moved = Differences.Between(Tinted(0.4d, 0d, 0d, 1d), Tinted(0.6d, 0.1d, 0d, 0.5d)).Over(Tinted(0.5d, 0d, 0.1d, 0.8d), 0.5d).ThrowIfFail().Clay;

        (double light, double red, double yellow) = moved.GetRepresentation(ColourSpace.Oklab);
        Assert.Equal(0.6d, light, 1e-9d);
        Assert.Equal(0.05d, red, 1e-9d);
        Assert.Equal(0.1d, yellow, 1e-9d);
        Assert.Equal(0.55d, moved.Alpha.A, 1e-9d);
    }

    [Fact]
    public void AMixKeepsItsWholeWhereAThirdMixTakesHalfAChange() {
        Shares moved = Differences.Between(Shares.Of([6d, 3d, 1d]).ThrowIfFail(), Shares.Of([4d, 5d, 1d]).ThrowIfFail())
            .Over(Shares.Of([2d, 2d, 6d]).ThrowIfFail(), 0.5d).ThrowIfFail();

        Assert.All(moved.Rows.Map(static row => row.Part).Zip(Seq(0.1d, 0.3d, 0.6d)), static pair => Assert.Equal(pair.Second, pair.First, 1e-6d));
    }

    // --- [CHOICES]

    [Fact]
    public void ACaseOpensToItsOwnSettingsAndAnotherCaseGoesAcrossWhole() {
        Layer wider = s_layer with { Mask = new Mask.Disc(2d) };
        Differences<Layer> framed = Differences.Between(s_layer, s_layer with { Mask = new Mask.Frame(4d) });

        Assert.Equal(Seq("Mask", "Radius"), Assert.Single(Differences.Between(s_layer, wider).Rows).Place);
        Assert.Equal(new Mask.Disc(1d), framed.Over(s_layer, 0.4d).ThrowIfFail().Mask);
        Assert.Equal(new Mask.Frame(4d), framed.Over(wider, 0.5d).ThrowIfFail().Mask);
    }

    [Fact]
    public void ASwitchFlipsWhereTheShareCrossesItsTurnHoweverManyStepsTheMoveTakes() {
        Differences<Layer> change = Differences.Between(s_layer, s_layer with { Inverted = true });
        Layer near = change.Moved(s_layer, 0d, 0.3d).ThrowIfFail();
        Layer past = change.Moved(near, 0.3d, 0.6d).ThrowIfFail();

        Assert.Equal((false, true, false), (near.Inverted, past.Inverted, change.Moved(past, 0.6d, 0.2d).ThrowIfFail().Inverted));
    }

    [Fact]
    public void AListMovesByAmountsOnlyWhereItsItemsAnswerOneAnother() {
        Layer steeper = s_layer with { Stops = [new Stop(0d, 1d), new Stop(0.5d, 5d)] };
        Layer longer = s_layer with { Stops = s_layer.Stops.Add(new Stop(2d, 0d)) };

        Assert.Equal<Stop>([new Stop(0d, 1d), new Stop(0.75d, 4d)], Differences.Between(s_layer, steeper).Over(s_layer, 0.5d).ThrowIfFail().Stops);
        Assert.Equal<Stop>(longer.Stops, Differences.Between(s_layer, longer).Over(s_layer, 0.5d).ThrowIfFail().Stops);
    }

    // --- [ABSTRACT_OWNERS]

    [Fact]
    public void AMemberOfAnAbstractRecordIsWrittenOntoTheRecordItWasReadFrom()
        => Assert.Equal(new Ring(2d) { Width = 7d }, Property.Of(static (Figure figure) => figure.Width).Written(new Ring(2d) { Width = 3d }, 7d).ThrowIfFail());
}
