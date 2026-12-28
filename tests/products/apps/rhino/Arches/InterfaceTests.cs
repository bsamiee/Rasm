using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using CsCheck;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Masonry;
using Rasm.RhinoCommon.Widgets.Interaction;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InterfaceTests {
    private static ArchState InMetres(Arch arch) => new(arch, [], 1d);

    // --- [SHAPES]

    [Fact]
    public void ANamedLancetStopsAtTheEquilateralThatAFreeCrownPasses() {
        ArchState free = InMetres(new Arch(ArchShape.First(ArchType.Lancet), Springings.Span));
        ArchState named = free with { Draft = new ArchDraft(Springings.Span, Springings.Span.Start, InMetres, None) { Named = true } };
        double quintPoint = double.Sqrt(55d);
        Expect.FailedReason(ArchParameters.Rise.Written(named, quintPoint), MasonryReason.ShortOfEquilateral);
        Arch drop = ArchParameters.Rise.Written(free, quintPoint).ThrowIfFail().Arch;
        Assert.Equal(ArchType.Drop, drop.Shape.Type);
        Assert.Equal(8d, drop.Shape.Profile.Arcs[0].Circle.Radius * drop.Length, 1e-9);
    }

    [Fact]
    public void AnArchTakesTheRiseOfTheNameTypedAndHangsAsItDid() {
        ArchState hung = InMetres(Springings.Semicircle with { Shape = ArchShape.First(ArchType.Semicircular).Oriented(-1d) });
        ArchShape named = ArchParameters.Name.Written(hung, "panj-o-haft tond").ThrowIfFail().Arch.Shape;
        Assert.Equal(ArchType.PanjOHaft, named.Type);
        Assert.Equal(double.Sqrt(0.5) - double.Sqrt(4.25 - 2d * double.Sqrt(2d)), named.Rise, 1e-12);
        Assert.All(["no such arch", " "], text => Expect.FailedReason(ArchParameters.Name.Written(hung, text), MasonryReason.NameUnknown));
    }

    [Fact]
    public void ChangingRelativesKeepsOnlyTheProportionsTheNextTypeCanTake() {
        ArchState lobed = ArchParameters.Type.Written(InMetres(new Arch(ArchShape.First(ArchType.Horseshoe).Risen(-1.2), Springings.Span)), ArchType.LobedHorseshoe).ThrowIfFail();
        RhinoHost.PointsClose(new(0d, -12d, 0d), lobed.Arch.Top, 1e-8);
        ArchState trefoil = ArchParameters.Type.Written(lobed with { Menu = new ProfileMenu(ArchFamily.Multifoil) }, ArchType.Trefoil).ThrowIfFail();
        ArchState pointed = ArchParameters.Crown.Written(trefoil, ArchCrown.Pointed).ThrowIfFail();
        RhinoHost.PointsClose(new(0d, -2.5 * (1d + double.Sqrt(3d)), 0d), pointed.Arch.Top, 1e-8);
        Assert.Equal(ArchCrown.Pointed, ArchParameters.Type.Written(pointed, ArchType.Cinquefoil).ThrowIfFail().Crown);
    }

    [Fact]
    public void RepeatedEditsKeepTheGothicTypeDeterminedByItsCompassRadius()
        => Gen.Bool.Select(Gen.Int[2, 16], Gen.OneOf(-1d, 1d)).Array[2, 14].Sample(static edits => {
            ArchState start = InMetres(new Arch(ArchShape.First(ArchType.Equilateral), Springings.Span));
            Seq<(ArchState Held, double Span, double Ratio)> states = toSeq(edits).Scan(
                (Held: start, Span: 10d, Ratio: double.Sqrt(3d) / 2d), static (previous, edit) => {
                    (bool resize, int size, double side) = edit;
                    double ratio = side * (0.5 + size / 20d);
                    return resize
                        ? (ArchParameters.Span.Written(previous.Held, size).ThrowIfFail(), size, previous.Ratio)
                        : (ArchParameters.Rise.Written(previous.Held, previous.Span * ratio).ThrowIfFail(), previous.Span, ratio);
                });
            Assert.All(states.Tail, static row => {
                Arch arch = row.Held.Arch;
                RhinoHost.PointsClose(new(-5d + row.Span, 0d, 0d), arch.Span.End, 1e-8);
                RhinoHost.PointsClose(new(-5d + row.Span / 2d, row.Span * row.Ratio, 0d), arch.Top, 1e-8);
                double radius = 0.25 + row.Ratio * row.Ratio;
                Assert.Equal(radius, arch.Shape.Profile.Arcs[0].Circle.Radius, 1e-9);
                Assert.Equal(double.Abs(radius - 1d) < 1e-9 ? ArchType.Equilateral : radius < 1d ? ArchType.Drop : ArchType.Lancet, row.Held.Type);
            });
        }, iter: 48);

    // --- [SIZES]

    [Fact]
    public void PullingOneSpringingKeepsTheOppositeFootAndTheStoneSizesWhileScalingOnlyTheRise()
        => Gen.Int[4, 20].Sample(static length => {
            Arch arch = new(ArchShape.First(ArchType.Parabolic).Risen(0.4), ArchSpan.Create(new(1d, 2d, 3d), new(1d, 12d, 3d), Vector3d.XAxis)) {
                Ring = new ArchRing(0.3, 0.5) { Taper = 1.5, Joint = 0.014 }, Stilt = 1.2,
            };
            Arch pulled = ArchParameters.Span.Written(InMetres(arch), length).ThrowIfFail().Arch;
            Assert.Equal(arch.Span.Start, pulled.Span.Start);
            RhinoHost.PointsClose(new(1d, 2d + length / 2d, 4.2 + length * 0.4), pulled.Top, ModelGrid.Model.Absolute);
            Assert.Equal(arch.Ring, pulled.Ring);
        }, iter: 24);

    [Fact]
    public void AFixedBasketHandleChangesSpanAboutItsMiddleWhenTheCrownCrossesTheFloor()
        => Gen.Int[1, 100].Sample(static rise => {
            Arch moved = ArchParameters.Rise.Written(InMetres(new Arch(ArchShape.First(ArchType.BasketHandle), Springings.Span)), -rise).ThrowIfFail().Arch;
            Assert.Equal(4d * rise / (3d - double.Sqrt(3d)), moved.Length, 1e-9);
            RhinoHost.PointsClose(new(0d, -rise, 0d), moved.Top, 1e-9);
        }, iter: 32);

    [Fact]
    public void MatchingANeighborsCrownAccountsForBothFloorLevelsAndBothStilts() {
        Arch neighbor = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Create(new(1d, 2d, 3d), new(5d, 2d, 3d), -Vector3d.YAxis)) { Stilt = 0.75 };
        Arch arch = new(ArchShape.First(ArchType.Parabolic), ArchSpan.Create(new(0d, 0d, 1d), new(7d, 0d, 1d), -Vector3d.YAxis)) { Stilt = 1.5 };
        ArchState state = InMetres(arch) with { Beside = ArchState.Nearest(arch, [(Guid.Empty, neighbor)]) };
        Detent place = Assert.Single(Assert.IsType<Domain<double>.Measured>(ArchParameters.Rise.Domain(state)).Scale.Detents, static mark => mark.Of.IsSome);
        RhinoHost.PointsClose(new(3.5, 0d, 5.75), ArchParameters.Rise.Written(state, place.At).ThrowIfFail().Arch.Top, 1e-9);
    }

    // --- [STONES]

    [Fact]
    public void AKeystoneMakesTheCountOddAndLeavesTheRingAsItWasOnceRemoved() {
        ArchState plain = InMetres(Springings.Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 4 } });
        ArchState keyed = ArchParameters.Keystone.Written(plain, value: true).ThrowIfFail();
        Assert.Equal((5, true), (keyed.Stone.Count, keyed.Stone.Keystone));
        Assert.Equal(plain.Arch, ArchParameters.Keystone.Written(keyed, value: false).Bind(static removed => ArchParameters.StoneCount.Written(removed, 4)).ThrowIfFail().Arch);
    }

    [Fact]
    public void AGripBesideAKeystoneRestsOnItsBedAtTheCountItChanges() {
        ArchState state = InMetres(new Arch(ArchShape.First(ArchType.Flat), Springings.Span) {
            Ring = new ArchRing(1d, 2d) { Count = 5, Joint = 0.5, Keystone = true, KeyWidth = 2d },
        });
        Scale scale = Assert.IsType<Domain<int>.Measured>(ArchParameters.StoneCount.Domain(state)).Scale;
        Seq<(int Index, Track Track, Line Bed)> guides = ArchGuides.JointGuides(state.Arch, state.Arch.Section.ToFin().ThrowIfFail(), scale);
        Assert.Equal([1, 4], guides.Map(static guide => guide.Index));
        Assert.All(guides, static guide => RhinoHost.PointsClose(guide.Bed.PointAt(0.5), guide.Track.At(5d).ThrowIfFail().Origin, 1e-8));
    }

    [Fact]
    public void ThickeningTheFeetMayWidenAnAutomaticPierButCannotOverlapAFixedOne() {
        Arch arch = Springings.Semicircle with { Ring = new ArchRing(1d, 2d), Row = new Arcade(2) };
        Arch wider = ArchParameters.Foot.Written(InMetres(arch), 1.5).ThrowIfFail().Arch;
        RhinoHost.PointsClose(new(8d, 0d, 0d), wider.Stood[1].Span.Start, 1e-9);
        Expect.FailedReason(ArchParameters.Foot.Written(InMetres(arch with { Row = new Arcade(2) { Piers = [2d] } }), 1.5), ArchReason.RingsOverlap);
    }

    // --- [SCALES]

    private static Seq<Property<ArchState, double>> Offered(ArchState state)
        => toSeq(ArchParts.All.OfType<PropertyHandle<ArchState, double>>()).Filter(handle => handle.Offered(state)).Map(static handle => handle.Member).Strict();

    private static Scale Scaled(Property<ArchState, double> part, ArchState state) => Assert.IsType<Domain<double>.Measured>(part.Domain(state)).Scale;

    [Fact]
    public void AHandlePulledToEitherEndOfItsScaleStillGivesAnArchThatCanBeBuilt() {
        ArchState state = InMetres(Springings.Semicircle with { Ring = new ArchRing(1d, 10d) { Count = 9, Keystone = true, Rings = 2 }, Row = new Arcade(2) });
        Seq<(Key Part, double End, Fin<ArchState> Reached)> pulled = Offered(state).Bind(part => Seq(Scaled(part, state).Low.At, Scaled(part, state).High.At)
            .Filter(static end => double.Abs(end) < 1e3).Map(end => (part.Key, end, part.Written(state, end)))).Strict();
        Assert.Contains(pulled, static row => row.Part == ArchParameters.RingStep.Key);
        Assert.All(pulled, static row => row.Reached.ThrowIfFail());
    }

    public static TheoryData<string> Profiles => [.. ArchType.Items.Select(static type => type.Key)];

    [Theory]
    [MemberData(nameof(Profiles))]
    public void EveryDetentOfAHandleGivesTheSameArchInBothUnitSystems(string type) {
        ArchShape shape = ArchShape.First(ArchType.Get(type));
        ArchState metres = InMetres(new Arch(shape, Springings.Span) {
            Ring = new ArchRing(0.75, 1d) { Taper = 1.5, Keystone = true }, Row = new Arcade(2),
        });
        ArchState millimetres = new(new Arch(shape, Springings.Span.Reaching(10_000d).ThrowIfFail()) {
            Ring = new ArchRing(750d, 1000d) { Taper = 1.5, Keystone = true }, Row = new Arcade(2),
        }, [], 0.001);
        Assert.All(Offered(metres), part => {
            (Scale scale, Seq<Detent> marks) = (Scaled(part, metres), Scaled(part, millimetres).Detents);
            double current = part.Read(metres).ToFin().ThrowIfFail();
            Assert.InRange(scale.Signed ? double.Abs(current) : current, scale.Low.At, scale.High.At);
            Assert.Equal(current, part.Read(millimetres).ToFin().ThrowIfFail(), 1e-9);
            Assert.Equal(scale.Detents.Count, marks.Count);
            Assert.All(scale.Detents, (place, index) => {
                Assert.Equal(place.At, marks[index].At, 1e-9);
                ArchState expected = part.Written(metres, place.At).ThrowIfFail();
                ArchState changed = part.Written(millimetres, place.At).ThrowIfFail();
                Assert.Equal(place.At, part.Read(changed).ToFin().ThrowIfFail(), 1e-8);
                Assert.Equal(expected.Arch.Contour.Count, changed.Arch.Contour.Count);
                Assert.All(expected.Arch.Contour.Zip(changed.Arch.Contour), static pair => RhinoHost.PointsClose(pair.First, pair.Second / 1000d, 1e-8));
                Assert.Equal(expected.Pier, changed.Pier / 1000d, 1e-8);
            });
        });
    }
}
