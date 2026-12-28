using System.Numerics;
using Rasm.Geometry.Curves;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests.Layouts;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialOrderTests : IDisposable {
    private readonly MaterialLibrary _library = MaterialLibrary.Open().Run();

    public void Dispose() => _library.Dispose();

    [Theory]
    [InlineData(0.83f, 24, 0, 24, 0.24)]
    [InlineData(0.725f, 18, 6, 21, 0.2085)]
    public async Task SixCoursesOfStackedBricksTakeEachHalfFromAWholeOne(float width, int whole, int cut, int bought, double area) {
        CancellationToken token = TestContext.Current.CancellationToken;
        MaterialDesign design = Stacked();
        LayoutRequest request = new() {
            Instance = MaterialInstance.Of(new LayoutWall { High = new Vector3(width, 0.35f, 0.1f) }),
            Saw = UnitsNet.Length.FromMillimeters(5),
        };

        MaterialPieces listed = await MaterialPieces.Of(design, request).RunAsync(token);
        MaterialOrder order = await MaterialOrder.Of(design, request).RunAsync(token);

        Assert.Equal((whole, cut, bought), (order.Laid.Sum(static laid => laid.Whole), order.Laid.Sum(static laid => laid.Cut), order.Bought.Sum(static units => units.Count)));
        Assert.Equal(area, order.Laid.Sum(static laid => laid.Area.SquareMeters), 1e-6);
        Assert.Equal(order, listed.Order);
        Assert.Equal((whole, cut), (listed.Pieces.Count(static piece => !piece.IsCut), listed.Pieces.Count(static piece => piece.IsCut)));
        Expect.Close(new Complex(width, 0.35), listed.Drawing().Bounds.Map(static box => box.Max.Planar).IfNone(Complex.Zero), 1e-6);
    }

    [Fact]
    public async Task JointsOfAStackedWallRunFromCrossingToCrossingAndEndAtItsEdges() {
        Seq<double> across = [0d, 0.205, 0.415, 0.625, 0.83];
        Seq<double> up = [0d, 0.055, 0.115, 0.175, 0.235, 0.295, 0.35];
        Seq<(double, double, double, double)> beds = up.Tail.Init.Bind(height => across.Zip(across.Tail).Map(ends => (ends.First, height, ends.Second, height)));
        Seq<(double, double, double, double)> perpends = across.Tail.Init.Bind(place => up.Zip(up.Tail).Map(ends => (place, ends.First, place, ends.Second)));

        MaterialPieces listed = await MaterialPieces.Of(Stacked(), new LayoutRequest { Instance = MaterialInstance.Of(new LayoutWall { High = new Vector3(0.83f, 0.35f, 0.1f) }) })
            .RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal((beds + perpends).Order(), listed.Middles().Subpaths.Map(static line => Ends(line.Start, line.Segments[^1].End)).Order());
        Assert.All(listed.Joints, static joint => Assert.Equal(0.01, joint.Width, 1e-6));
        Assert.All(listed.Joints, joint => Assert.Equal(1, int.Abs(joint.First.Place.Along - joint.Second.Place.Along) + int.Abs(joint.First.Place.Course - joint.Second.Place.Course)));

        static (double, double, double, double) Ends(Complex start, Complex end)
            => (Tenths(double.Min(start.Real, end.Real)), Tenths(double.Min(start.Imaginary, end.Imaginary)),
                Tenths(double.Max(start.Real, end.Real)), Tenths(double.Max(start.Imaginary, end.Imaginary)));

        static double Tenths(double meters) => double.Round(meters, 4);
    }

    [Fact]
    public async Task UnitsTakenFromOtherPlacesOfAnotherWallBringTheirLotsAlong() {
        MaterialDesign stacked = Stacked();
        MaterialDesign design = stacked.Edit(
            stacked.Control<material_fired_clay>("wall").Rows(static (ref material_fired_clay stage) => ref stage.units.lots).Set(("red", new material_lot { share = 1f, gathered = 1f }), ("pale", new material_lot { share = 1f, gathered = 1f })),
            MaterialEdit.Set("wall.units.gathering.pack", 0.42, 0.18)).ThrowIfFail();
        LayoutWall first = new() { High = new Vector3(0.83f, 0.71f, 0.1f), Object = 1u };
        LayoutWall second = first with { Object = 2u };

        MaterialPieces given = await Listed(first);
        MaterialPieces own = await Listed(second);
        MaterialPieces taken = await Listed(second with {
            Choices = given.Pieces.Zip(given.Pieces.Rev()).Map(static row => new LayoutChoice(row.First.Place) { Drawn = Some(new LayoutDraw(row.Second.Place, 1u)) }).Strict(),
        });

        Assert.NotEqual(Lots(given), Lots(own));
        Assert.Equal(Lots(given).Rev(), Lots(taken));

        Task<MaterialPieces> Listed(LayoutWall wall) => MaterialPieces.Of(design, new LayoutRequest { Instance = MaterialInstance.Of(wall) }).RunAsync(TestContext.Current.CancellationToken).AsTask();

        static Seq<Option<string>> Lots(MaterialPieces pieces) => pieces.Pieces.Map(static piece => piece.Lot.Bind(static lot => lot.Name)).Strict();
    }

    [Fact]
    public async Task ADesignOnNoWallListsOneRepeatOfItsBondWithAWholeJointAcrossEachBorder() {
        MaterialPieces listed = await MaterialPieces.Of(Stacked(), new LayoutRequest()).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(0.01, Assert.Single(listed.Pieces).Outline.Area, 1e-6);
        Assert.Equal([0.06, 0.21], listed.Middles().Subpaths.Map(static line => double.Round(Complex.Abs(line.Segments[^1].End - line.Start), 6)).Order());
        Assert.Equal((0.21, 0.06), (listed.Repeat.Width.Map(static side => double.Round(side.Meters, 6)).IfNone(0d), listed.Repeat.Height.Map(static side => double.Round(side.Meters, 6)).IfNone(0d)));
    }

    [Fact]
    public async Task AWallWithAnArchAndTwoWindowsIsCutWhereGeometryCutsItsGrid() {
        CancellationToken token = TestContext.Current.CancellationToken;
        const double tolerance = 1e-6;
        const double sliver = 1e-4;
        ArcPolygon arch = new([new(new(0.5, 0.2)), new(new(1.1, 0.2)), new(new(1.1, 0.9), 1d), new(new(0.5, 0.9))]);
        ArcPolygon window = ArcPolygon.Rectangle(1.3, 0.3, 1.6, 0.8);
        ArcPolygon oculus = new([new(new(1.35, 1.35), 1d), new(new(1.85, 1.35), 1d)]);
        ArcPolygon outline = Seq(arch, window, oculus).Fold(ArcPolygon.Rectangle(0d, 0d, 2.09, 1.79), static (wall, opening) => Assert.Single(wall.Difference(opening, tolerance)));
        LayoutRequest request = new() { Instance = MaterialInstance.Of(new LayoutWall { High = new Vector3(2.09f, 1.79f, 0.1f), Outlines = [outline] }) };
        Seq<double> expected = toSeq(Enumerable.Range(0, 30)).Bind(static course => toSeq(Enumerable.Range(0, 10)).Map(place => (Left: place * 0.21, Foot: course * 0.06)))
            .Bind(at => ArcPolygon.Rectangle(at.Left, at.Foot, at.Left + 0.2, at.Foot + 0.05).Intersection(outline, tolerance)).Map(static piece => piece.Area).Filter(static area => area > sliver).Strict();

        MaterialPieces listed = await MaterialPieces.Of(Stacked(), request).RunAsync(token);
        Seq<double> areas = listed.Pieces.Map(static piece => piece.Outline.Area).Filter(static area => area > sliver).Strict();

        Assert.Equal(expected.Count, areas.Count);
        Assert.Equal(expected.Order(), areas.Order(), static (one, other) => double.Abs(one - other) < 1e-5);
        Assert.InRange(listed.Order.Bought.Sum(static units => units.Count), (int)double.Ceiling(expected.Sum(static area => area) / 0.01), expected.Count);
    }

    [Fact]
    public async Task AnOpeningOfOneWallCarriesARingOfAsManyVoussoirsAsStatedAndNoUnitReachesIntoIt() {
        const double radius = 0.45;
        const double thickness = 0.2;
        const int count = 15;
        Complex center = new(1.045, 0.8);
        LayoutEntry voussoir = LayoutEntry.Of("voussoir");
        ArcChain soffit = ArcChain.Validated([CircularArc.Between(center - radius, center + radius, -1d)], 1e-6).ThrowIfFail();
        ArcPolygon opening = new([new(center + new Complex(-radius, -0.8)), new(center + new Complex(radius, -0.8)), new(center + radius, 1d), new(center - radius)]);
        LayoutZone arch = new(soffit, new LayoutRing { Crown = UnitsNet.Length.FromMeters(thickness), Voussoirs = count, Kind = voussoir }) { Jamb = UnitsNet.Length.FromMeters(0.8) };

        MaterialPieces listed = await MaterialPieces.Of(Stacked(), new LayoutRequest { Instance = MaterialInstance.Of(new LayoutWall { High = new Vector3(2.09f, 1.79f, 0.1f), Zones = [arch] }) })
            .RunAsync(TestContext.Current.CancellationToken);
        Seq<Complex> ring = listed.Pieces.Filter(piece => piece.Kind.Exists(kind => kind.Number == voussoir.Number)).Map(piece => piece.Middle - center).Strict();

        Assert.Equal(Enumerable.Range(0, count).Select(static place => (place + 0.5) * double.Pi / count), ring.Map(static middle => middle.Phase).Order(), static (one, other) => double.Abs(one - other) < 1e-4);
        Assert.All(ring, static middle => Assert.InRange(Complex.Abs(middle), radius, radius + thickness));
        Assert.All(listed.Pieces, piece => Assert.Equal(0d, piece.Outline.Intersection(opening, 1e-6).Sum(static part => part.Area), 1e-5));
    }

    // --- [FIXTURES]

    private MaterialDesign Stacked()
        => MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_extruded, _library).Bind(static wall => wall.Edit(
            MaterialEdit.Preset("wall.units.bond", "stack"),
            MaterialEdit.Set("wall.units.bond.divisions.stretchers.cut", nameof(material_row_cut.last)),
            MaterialEdit.Set("wall.units.size", 0.2, 0.05),
            MaterialEdit.Set("wall.units.joint", 0.01, 0.01))).ThrowIfFail();
}
