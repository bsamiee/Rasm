using CsCheck;
using Rasm.RhinoCommon.Widgets;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DetailSitingTests {
    private const double Radius = 10d;
    private const double Margin = 2d;

    private static readonly DetailFootprint s_disc = new(Radius, None, default);
    private static readonly Box2d s_room = Box2d.Around(200d);

    [Fact]
    public void PriorSiteHoldsWithinTheMarginAndYieldsBeyondIt() {
        DetailField field = new(s_disc, s_room, Margin);
        Seq<Vector2d> sites = [new(0d, 30d), new(0d, 35d)];
        Option<Vector2d> prior = Some(new Vector2d(0d, 35d));

        Assert.Equal(prior, field.Sited(sites, prior, 10d));
        Assert.Equal(Some(new Vector2d(0d, 30d)), field.Sited(sites, prior, 2d));
        Assert.Equal(Some(new Vector2d(0d, 30d)), field.Sited(sites, None, 10d));
    }

    [Fact]
    public void PriorSiteYieldsToAStrictlyBetterTierWhateverTheMargin() {
        Box2d other = new(new Interval(-15d, 15d), new Interval(25d, 50d));
        DetailField field = new(s_disc, s_room, Margin) { Reserved = [other] };

        Assert.Equal(Some(new Vector2d(0d, -60d)), field.Sited([new(0d, 30d), new(0d, -60d)], Some(new Vector2d(0d, 30d)), double.MaxValue));
    }

    [Fact]
    public void ProtectedPointsAreNeverCovered()
        => Gen.Double[-150d, 150d].Select(Gen.Double[-150d, 150d]).Array[1, 6].Select(Gen.Double[-150d, 150d], Gen.Double[-150d, 150d], Gen.Double[0d, 50d])
            .Sample(static (sites, x, y, hold) => {
                Vector2d point = new(x, y);
                DetailField field = new(s_disc, s_room, Margin) { Protected = [point], Clear = [point] };
                Option<Vector2d> sited = field.Sited(toSeq(sites).Map(static site => new Vector2d(site.Item1, site.Item2)), Some(Vector2d.Zero), hold);

                Assert.True(sited.ForAll(site => (point - site).Length > Radius));
            });

    [Fact]
    public void SitesClampInsideTheRoomLessFootprintAndMargin() {
        Box2d caption = new(new Interval(-30d, 30d), new Interval(14d, 24d));

        Assert.Equal(Some(new Vector2d(38d, 0d)), new DetailField(s_disc, Box2d.Around(50d), Margin).Sited([new(100d, 0d)], None, 0d));
        Assert.Equal(Some(new Vector2d(0d, 26d)), new DetailField(s_disc with { Caption = caption }, Box2d.Around(50d), 0d).Sited([new(0d, 100d)], None, 0d));
        Assert.Equal(Option<Vector2d>.None, new DetailField(s_disc, Box2d.Around(Radius + 1d), Margin).Sited([Vector2d.Zero], None, 0d));
    }

    [Fact]
    public void PreferredDirectionClearsObstaclesInItsBand() {
        (Vector2d From, Vector2d To) wall = (new Vector2d(-100d, 20d), new Vector2d(100d, 20d));
        DetailField field = new(s_disc, s_room, Margin) { Obstacles = [wall], Clear = [Vector2d.Zero], Toward = Some(new Vector2d(0d, 1d)) };

        Assert.Equal(Some(new Vector2d(0d, wall.From.Y + Radius + Margin)), field.Sited([], None, 0d));
    }

    [Fact]
    public void SquareOutlineReachesItsCornersAndSignsItsInterior() {
        Option<LensOutline> square = LensOutline.Of([new(-1d, -1d), new(1d, -1d), new(1d, 1d), new(-1d, 1d)]);
        Vector2d diagonal = new Vector2d(1d, 1d) / double.Sqrt(2d);

        Assert.True(square.IsSome);
        square.Iter(outline => {
            Assert.Equal(1d, outline.Reach(new Vector2d(1d, 0d)), 12);
            Assert.Equal(double.Sqrt(2d), outline.Reach(diagonal), 12);
            Assert.Equal(double.Sqrt(2d), outline.Support(diagonal), 12);
            Assert.Equal(1d, outline.Signed(Vector2d.Zero), 12);
            Assert.Equal(-1d, outline.Signed(new Vector2d(2d, 0d)), 12);
        });
        Assert.True(LensOutline.Of([new(0.2d, 0.2d), new(0.8d, 0.2d), new(0.8d, 0.8d)]).IsNone);
    }

    [Fact]
    public void ClippedFootprintReachFollowsTheOutlineAndTheDiscStaysRound()
        => Gen.Double[0d, double.Tau].Sample(static angle => {
            (double sine, double cosine) = double.SinCos(angle);
            Vector2d direction = new(cosine, sine);
            DetailFootprint square = s_disc with { Outline = LensOutline.Of([new(-1d, -1d), new(1d, -1d), new(1d, 1d), new(-1d, 1d)]) };

            Assert.Equal(Radius, s_disc.Reach(direction), 12);
            Assert.Equal(Radius / double.Max(double.Abs(cosine), double.Abs(sine)), square.Reach(direction), 9);
        });

    [Fact]
    public void SiteInterpolationIsLinearAndMeasuresItsGap() {
        DetailSite from = new(new Vector2d(0d, 0d));
        DetailSite to = new(new Vector2d(30d, 40d));

        Assert.Equal(Some(new DetailSite(new Vector2d(15d, 20d))), from.Toward(to, 0.5f));
        Assert.Equal(50f, from.Distance(to));
        Assert.True(from.Toward(to, float.NaN).IsNone);
    }
}
