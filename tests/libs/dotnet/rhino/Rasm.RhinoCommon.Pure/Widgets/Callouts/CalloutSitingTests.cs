using Rasm.RhinoCommon.Widgets.Callouts;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Widgets.Callouts;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CalloutSitingTests {
    private const double Radius = 10d;
    private const double Margin = 2d;

    private static readonly CalloutFootprint s_disc = new(Radius, None, default);
    private static readonly Box2d s_room = Box2d.Around(200d);

    [Fact]
    public void PriorSiteHoldsWithinTheMarginAndYieldsBeyondIt() {
        CalloutField field = new(s_disc, s_room, Margin);
        Seq<Vector2d> sites = [new(0d, 30d), new(0d, 35d)];
        Option<Vector2d> prior = Some(new Vector2d(0d, 35d));

        Assert.Equal(prior, field.Sited(sites, prior, 10d));
        Assert.Equal(Some(new Vector2d(0d, 30d)), field.Sited(sites, prior, 2d));
        Assert.Equal(Some(new Vector2d(0d, 30d)), field.Sited(sites, None, 10d));
    }

    [Fact]
    public void PriorSiteYieldsToAStrictlyBetterTierWhateverTheMargin() {
        Box2d other = new(new Interval(-15d, 15d), new Interval(25d, 50d));
        CalloutField field = new(s_disc, s_room, Margin) { Reserved = [other] };

        Assert.Equal(Some(new Vector2d(0d, -60d)), field.Sited([new(0d, 30d), new(0d, -60d)], Some(new Vector2d(0d, 30d)), double.MaxValue));
    }

    [Fact]
    public void AProtectedPointDisqualifiesAnOtherwiseValidPriorSite() {
        Vector2d clear = new(24d, 0d);
        CalloutField field = new(s_disc, s_room, Margin) { Protected = [Vector2d.Zero], Clear = [Vector2d.Zero] };

        Assert.Equal(Some(clear), field.Sited([Vector2d.Zero, clear], Some(Vector2d.Zero), double.MaxValue));
    }

    [Fact]
    public void SitesClampInsideTheRoomLessFootprintAndMargin() {
        Box2d caption = new(new Interval(-30d, 30d), new Interval(14d, 24d));

        Assert.Equal(Some(new Vector2d(38d, 0d)), new CalloutField(s_disc, Box2d.Around(50d), Margin).Sited([new(100d, 0d)], None, 0d));
        Assert.Equal(Some(new Vector2d(0d, 26d)), new CalloutField(s_disc with { Caption = caption }, Box2d.Around(50d), 0d).Sited([new(0d, 100d)], None, 0d));
        Assert.Equal(Option<Vector2d>.None, new CalloutField(s_disc, Box2d.Around(Radius + 1d), Margin).Sited([Vector2d.Zero], None, 0d));
    }

    [Fact]
    public void PreferredDirectionClearsObstaclesInItsBand() {
        (Vector2d From, Vector2d To) wall = (new Vector2d(-100d, 20d), new Vector2d(100d, 20d));
        CalloutField field = new(s_disc, s_room, Margin) { Obstacles = [wall], Clear = [Vector2d.Zero], Toward = Some(new Vector2d(0d, 1d)) };

        Assert.Equal(Some(new Vector2d(0d, wall.From.Y + Radius + Margin)), field.Sited([], None, 0d));
    }

    [Fact]
    public void SquareOutlineReachesItsCornersAndSignsItsInterior() {
        LensOutline square = Assert.Single(LensOutline.Of([new(-1d, -1d), new(1d, -1d), new(1d, 1d), new(-1d, 1d)]).ToSeq());
        Vector2d diagonal = new Vector2d(1d, 1d) / double.Sqrt(2d);

        Assert.Equal(1d, square.Reach(new Vector2d(1d, 0d)), 12);
        Assert.Equal(double.Sqrt(2d), square.Reach(diagonal), 12);
        Assert.Equal(double.Sqrt(2d), square.Support(diagonal), 12);
        Assert.Equal(1d, square.Signed(Vector2d.Zero), 12);
        Assert.Equal(-1d, square.Signed(new Vector2d(2d, 0d)), 12);
        Assert.True(LensOutline.Of([new(0.2d, 0.2d), new(0.8d, 0.2d), new(0.8d, 0.8d)]).IsNone);
    }

    [Fact]
    public void AClippedFootprintReachesFartherAlongItsCornerThanADisc() {
        Vector2d diagonal = new Vector2d(1d, 1d) / double.Sqrt(2d);
        CalloutFootprint square = s_disc with { Outline = LensOutline.Of([new(-1d, -1d), new(1d, -1d), new(1d, 1d), new(-1d, 1d)]) };

        Assert.Equal(Radius, s_disc.Reach(diagonal), 12);
        Assert.Equal(Radius * double.Sqrt(2d), square.Reach(diagonal), 9);
    }
}
