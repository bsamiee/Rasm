using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Xunit;

namespace Arches.Tests;

public sealed class InterfaceTests(Springings feet) {
    public static TheoryData<string, double, double, IFaultReason> Limits
        => new() {
            { nameof(ArchType.Segmental), 5d, 5.001, ArchReason.HalfCirclePassed },
            { nameof(ArchType.Segmental), -5d, -5.001, ArchReason.HalfCirclePassed },
            { nameof(ArchType.Segmental), 0.2, 0d, ArchReason.Sunk },
            { nameof(ArchType.Segmental), -0.2, -0.199, ArchReason.Sunk },
            { nameof(ArchType.Horseshoe), 5d, 4.999, ArchReason.HalfCircleMissed },
            { nameof(ArchType.PointedHorseshoe), double.Sqrt(125d / 3d), 6.45, ArchReason.NothingReturns },
            { nameof(ArchType.LobedHorseshoe), 5d, 4.999, ArchReason.LobeUnfooted },
            { nameof(ArchType.Drop), 5d, 4.999, ArchReason.HalfCircleMissed },
            { nameof(ArchType.ThreeCenteredOgee), 5d, 4.999, ArchReason.HaunchSinks },
            { nameof(ArchType.FourCenteredOgee), 5d / double.TanPi(1d / 8d), 12.072, ArchReason.HaunchStraightens },
            { nameof(ArchType.FourCenteredOgee), 5d, 4.999, ArchReason.HaunchSinks },
            { nameof(ArchType.ThreeCenteredOgee), 5d / double.TanPi(1d / 8d), 12.072, ArchReason.HaunchStraightens },
            { nameof(ArchType.Depressed), 5d, 5.001, ArchReason.HalfEllipse },
            { nameof(ArchType.ReverseOgee), 0.4, 0.399, ArchReason.Sunk },
            { nameof(ArchType.ReverseOgee), 5d, 5.001, ArchReason.HaunchFolds },
            { nameof(ArchType.Depressed), 0.4, 0.399, ArchReason.Sunk },
            { nameof(ArchType.PseudoElliptical), 5d, 5.001, ArchReason.HalfEllipse },
            { nameof(ArchType.Tudor), 2.5, 2.499, ArchReason.CrownLevel },
            { nameof(ArchType.Tudor), 10d * (double.Sqrt(4.25 - 2d * double.Sqrt(2d)) - double.Sqrt(0.5)), 4.853, ArchReason.PersianPassed },
            { nameof(ArchType.Catenary), 0.5, 0.499, ArchReason.Sunk },
            { nameof(ArchType.Parabolic), 0.5, 0.499, ArchReason.Sunk },
            { nameof(ArchType.Elliptical), 0.5, 0.499, ArchReason.Sunk },
            { nameof(ArchType.CamberedJack), 10d / 12d, 0.834, ArchReason.CamberPassed },
        };

    [Theory]
    [MemberData(nameof(Limits), DisableDiscoveryEnumeration = true)]
    public void TheCrownStopsAtTheLastConstructibleRiseAndTypingPastItExplainsWhy(string type, double limit, double past, IFaultReason reason) {
        ArchState state = new(new Arch(ArchShape.First(ArchType.Get(type)), feet.Span), [], 1d);
        ArchReason expected = Assert.IsType<ArchReason>(reason);
        Expect.FailedReason(ArchGuides.Rise.Written(state, past), expected);
        (double stop, Option<Error> refused) = ArchGuides.Rise.Domain(state).Nearest(past);
        Assert.Equal(limit, stop, 1e-9);
        Assert.Equal(expected, refused.ToFin().ThrowIfFail().Single<Fault<ArchReason>>().Reason.ToFin().ThrowIfFail());
        Arch reached = ArchGuides.Rise.Written(state, limit).ThrowIfFail().Arch;
        RhinoHost.PointsClose(new(0d, limit, 0d), reached.At(reached.Shape.Profile.Line.At(1d)), 1e-8);
    }

    [Fact]
    public void TheFiveCenteredProfileStopsBeforeItsMiddleCentersCanNoLongerMeet() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.PseudoElliptical), feet.Span), [], 1d);
        Arch last = ArchGuides.Rise.Written(state, 1.4).ThrowIfFail().Arch;
        Assert.Equal(3, last.Shape.Profile.Line.Arcs.Count);
        RhinoHost.PointsClose(new(0d, 1.4, 0d), last.At(last.Shape.Profile.Line.At(1d)), 1e-8);
        Error refusal = ArchGuides.Rise.Written(state, 1.399).RequireFailure();
        Assert.Equal("Flatter and its five centers no longer meet", refusal.Single<Fault<ArchReason>>().Reason.ToFin().ThrowIfFail().Message);
    }

    [Fact]
    public void NamingALancetForbidsADropRiseThatTheFreeCrownCanReach() {
        Placing stage = ArchPlacement.Type.Written(Placing.First(ArchFamily.Gothic), ArchType.Lancet).ThrowIfFail() with {
            Plane = ArchPlane.CPlane,
            Ground = Some(new ArchGround(Point3d.Origin, Plane.WorldXY, -Vector3d.ZAxis)),
        };
        ArchState across = ArchGuides.Span.Written(stage.Begun.ThrowIfFail(), 10d).ThrowIfFail();
        ArchState named = stage.Reached(across).Rising.ToFin().ThrowIfFail();
        double fifth = double.Sqrt(55d);
        _ = ArchGuides.Rise.Written(named, fifth).RequireFailure();
        double equilateral = 5d * double.Sqrt(3d);
        Assert.Equal(equilateral, ArchGuides.Rise.Domain(named).Nearest(fifth).At, 1e-9);
        Assert.Equal(ArchType.Lancet, ArchGuides.Rise.Written(named, equilateral).ThrowIfFail().Type);
        Arch free = ArchGuides.Rise.Written(named with { Draft = None }, fifth).ThrowIfFail().Arch;
        Assert.Equal(ArchType.Drop, free.Shape.Type);
        Assert.Equal(8d, free.Shape.Profile.Arcs[0].Circle.Radius * free.Length, 1e-9);
    }

    [Fact]
    public void AFixedBasketHandleChangesSpanAboutItsMiddleWhenTheCrownCrossesTheFloor()
        => Gen.Int[1, 100].Sample(rise => {
            ArchState state = new(new Arch(ArchShape.First(ArchType.BasketHandle), feet.Span), [], 1d);
            Arch moved = ArchGuides.Rise.Written(state, -rise).ThrowIfFail().Arch;
            Assert.Equal(0d, moved.Span.Start.X + moved.Span.End.X, 1e-9);
            Assert.Equal(4d * rise / (3d - double.Sqrt(3d)), moved.Length, 1e-9);
            RhinoHost.PointsClose(new(0d, -rise, 0d), moved.Top, 1e-9);
        }, iter: 32);

    [Fact]
    public void RemovingTheKeyRestoresEqualVoussoirsAndAllowsAnEvenCount() {
        ArchState plain = new(feet.Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 4 } }, [], 1d);
        ArchState keyed = ArchGuides.Keystone.Written(plain, value: true).ThrowIfFail();
        RingSection section = keyed.Arch.Section.ToFin().ThrowIfFail();
        Assert.Equal(5, section.Stones.Count);
        Assert.Equal(1.25, (section.Stones[2].To - section.Stones[2].From) / section.Stones[0].To, 1e-9);
        Assert.Equal(6.25, section.Outer(1d, section.Raised(2)).Imaginary * keyed.Span, 1e-9);
        ArchState removed = ArchGuides.Keystone.Written(keyed, value: false).ThrowIfFail();
        Assert.False(removed.Stone.Keystone);
        ArchState even = ArchGuides.Count.Written(removed, 4).ThrowIfFail();
        Assert.Equal(plain.Arch, even.Arch);
    }

    [Fact]
    public void AKeyCannotRoundTheLastAvailableStoneUpPastTheJointLimit() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.Flat), feet.Span) { Ring = new ArchRing(1d, 2d) { Count = 7, Joint = 0.5, Keystone = true } }, [], 1d);
        Expect.FailedReason(ArchGuides.Count.Written(state, 8), ArchReason.StonesThin);
        Expect.FailedReason(ArchGuides.Count.Written(state, 1), ArchReason.KeystoneAlone);
    }

    [Fact]
    public void AKeelRefusesAnOffsetThatWouldEraseItsHollowQuarterCircle() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.Keel), feet.Span) { Ring = new ArchRing(1d, 2d) }, [], 1d);
        Expect.FailedReason(ArchGuides.Ring.Written(state, 2.5), ArchReason.HollowPassed);
        Expect.FailedReason(ArchGuides.Foot.Written(state, 2.5), ArchReason.HollowPassed);
    }

    [Fact]
    public void AnOgeeRefusesAKeystoneProjectionPastItsHollowCrownCenter() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.ThreeCenteredOgee), feet.Span) {
            Ring = new ArchRing(4d, 2d) { Count = 13, Keystone = true },
        }, [], 1d);
        Expect.FailedReason(ArchGuides.KeyProjection.Written(state, 1.5), ArchReason.HollowPassed);
    }

    [Fact]
    public void ThickeningTheFeetMayWidenAnAutomaticPierButCannotOverlapAFixedOne() {
        Arch arch = feet.Semicircle with { Ring = new ArchRing(1d, 2d), Row = new ArchRow(2) };
        ArchState automatic = new(arch, [], 1d);
        Arch wider = ArchGuides.Foot.Written(automatic, 1.5).ThrowIfFail().Arch;
        RhinoHost.PointsClose(new(8d, 0d, 0d), wider.Stood[1].Span.Start, 1e-9);
        ArchState fixedPier = new(arch with { Row = new ArchRow(2) { Pier = Some(2d) } }, [], 1d);
        Expect.FailedReason(ArchGuides.Foot.Written(fixedPier, 1.5), ArchReason.RingsOverlap);
    }

    [Fact]
    public void MatchingANeighborsCrownAccountsForBothFloorLevelsAndBothStilts() {
        Arch neighbor = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Validated(new(1d, 2d, 3d), new(5d, 2d, 3d), -Vector3d.YAxis).ThrowIfFail()) { Stilt = 0.75 };
        Arch arch = new(ArchShape.First(ArchType.Parabolic), ArchSpan.Validated(new(0d, 0d, 1d), new(7d, 0d, 1d), -Vector3d.YAxis).ThrowIfFail()) { Stilt = 1.5 };
        ArchState state = new(arch, [neighbor], 1d);
        Scale scale = Assert.IsType<Domain<double>.Measured>(ArchGuides.Rise.Domain(state)).Scale;
        Landmark place = Assert.Single(scale.Landmarks, static mark => mark.Of.IsSome);
        RhinoHost.PointsClose(new(3.5, 0d, 5.75), ArchGuides.Rise.Written(state, place.At).ThrowIfFail().Arch.Top, 1e-9);
    }

    public static TheoryData<Key, double, double, IFaultReason> Stops
        => new() {
            { ArchGuides.Span.Key, 0.3, 0.299, ArchReason.SpanClosed },
            { Property.Of(static (ArchState state) => state.Arch.Stilt).Key, 0d, -0.01, ArchReason.SpringingSunk },
            { ArchGuides.Ring.Key, 0d, -0.01, ArchReason.NoStones },
            { ArchGuides.Foot.Key, 0.25, 0.249, ArchReason.FootBreaks },
            { ArchGuides.Depth.Key, -0.05, -0.049, ArchReason.DepthClosed },
            { ArchGuides.Joint.Key, double.Tau / 9d, 0.70, ArchReason.JointsWide },
            { Property.Of(static (ArchState state) => state.Pier).Key, 2d, 1.999, ArchReason.RingsOverlap },
            { Property.Of(static (ArchState state) => state.Tilt).Key, double.Pi, 3.15, ArchReason.FlatOnFloor },
            { ArchGuides.KeyWidth.Key, 0.5, 0.49, ArchReason.KeystoneNarrow },
            { ArchGuides.KeyWidth.Key, 2d, 2.01, ArchReason.KeystoneWide },
            { ArchGuides.KeyProjection.Key, 0d, -0.01, ArchReason.KeystoneSunk },
            { Property.Of(static (ArchState state) => state.Arch.Ring, static ring => ring.LeftJamb).Key, double.Pi / 3d, 1.05, ArchReason.JambLevel },
            { Property.Of(static (ArchState state) => state.Arch.Ring, static ring => ring.RightJamb).Key, double.Atan(-0.99), -0.8, ArchReason.JambsCross },
        };

    [Theory]
    [MemberData(nameof(Stops), DisableDiscoveryEnumeration = true)]
    public void AHandleStopsAtThePhysicalLimitThatTypingPastItNames(Key key, double limit, double beyond, IFaultReason reason) {
        ArchState state = new(feet.Semicircle with { Ring = new ArchRing(1d, 10d) { Count = 9, Keystone = true }, Row = new ArchRow(2) }, [], 1d);
        Property<ArchState, double> part = Assert.Single(ArchParts.All.OfType<Handle<ArchState, double>>(),
            handle => handle.Offered(state) && handle.Value.Key == key).Member;
        Expect.FailedReason(part.Written(state, beyond), Assert.IsType<ArchReason>(reason));
        (double stopped, Option<Error> why) = part.Domain(state).Nearest(beyond);
        Assert.Equal(limit, stopped, 1e-9);
        Assert.Equal<IFaultReason>(reason, why.ToFin().ThrowIfFail().Single<Fault<ArchReason>>().Reason.ToFin().ThrowIfFail());
        _ = part.Written(state, stopped).ThrowIfFail();
    }

    public static TheoryData<string> Profiles => [.. ArchType.Items.Select(static type => type.Key)];

    [Theory]
    [MemberData(nameof(Profiles))]
    public void AReachableLandmarkHasTheSameGeometryInBothUnitSystems(string type) {
        Arch arch = new(ArchShape.First(ArchType.Get(type)), feet.Span) {
            Ring = new ArchRing(0.75, 1d) { Foot = 1.125, Keystone = true }, Row = new ArchRow(2),
        };
        ArchState state = new(arch, [], 0.1);
        Handle<ArchState, double>[] offered = [.. ArchParts.All.OfType<Handle<ArchState, double>>().Where(handle => handle.Offered(state))];
        Assert.Contains(offered, static part => part.Value.Key == ArchGuides.Rise.Key);
        Assert.Contains(offered, static part => part.Value.Key == ArchGuides.Ring.Key);
        Assert.All(offered, part => {
            Scale scale = Assert.IsType<Domain<double>.Measured>(part.Member.Domain(state)).Scale;
            double current = part.Member.Read(state).ToFin().ThrowIfFail();
            Assert.InRange(scale.Signed ? double.Abs(current) : current, scale.Low.At, scale.High.At);
            Assert.All(scale.Landmarks, place => {
                ArchState changed = part.Member.Written(state, place.At).ThrowIfFail();
                ArchState metres = part.Member.Written(state with { Metres = 1d }, scale.Notation is Notation.Spatial ? place.At * 10d : place.At).ThrowIfFail();
                Assert.Equal(metres.Arch.Contour.Count, changed.Arch.Contour.Count);
                Assert.All(metres.Arch.Contour.Zip(changed.Arch.Contour), static pair => RhinoHost.PointsClose(pair.First, pair.Second, 1e-8));
                Assert.Equal(metres.Pier, changed.Pier, 1e-8);
                Assert.Equal(metres.Stone.KeyWidth, changed.Stone.KeyWidth, 1e-8);
                Assert.Equal(metres.Stone.KeyProjection, changed.Stone.KeyProjection, 1e-8);
            });
        });
    }

    [Fact]
    public void APointedRingOffersEachExtradosCornerAsAnEditableChoice() {
        Arch arch = new(ArchShape.First(ArchType.Lancet), feet.Span) { Ring = new ArchRing(1d, 2d) };
        ArchState pointed = new(arch, [], 1d);
        Handle<ArchState, ArcCorner> handle = Assert.Single(ArchParts.All.OfType<Handle<ArchState, ArcCorner>>());
        Assert.True(handle.Offered(pointed));
        Assert.False(handle.Offered(pointed with { Arch = arch with { Ring = None } }));
        Assert.False(handle.Offered(pointed with { Arch = arch with { Shape = ArchShape.First(ArchType.Semicircular) } }));
        Assert.Equal(ArcCorner.Extended, handle.Member.Read(pointed).ToFin().ThrowIfFail());
        Assert.All(ArcCorner.Items, corner => {
            ArchState changed = handle.Member.Written(pointed, corner).ThrowIfFail();
            Assert.Equal(corner, changed.Stone.Corner);
            Assert.Equal(arch.Shape, changed.Arch.Shape);
        });
    }

    [Fact]
    public void AJackOffersItsSkewbackInsteadOfAFootAndCannotSlidePastEitherEnd() {
        ArchState jack = new(new Arch(ArchShape.First(ArchType.Flat), feet.Span) { Ring = new ArchRing(1d, 2d) }, [], 1d);
        Seq<Handle<ArchState>> offered = ArchParts.All.Filter(handle => handle.Offered(jack));
        Assert.DoesNotContain(offered, static handle => handle.Value.Key == ArchGuides.Foot.Key);
        Assert.Contains(offered, static handle => handle.Value.Key == ArchGuides.Slope.Key);
        Expect.FailedReason(ArchGuides.Slope.Written(jack, double.DegreesToRadians(44d)), ArchReason.AbutmentFlat);
        Expect.FailedReason(ArchGuides.Slope.Written(jack, double.DegreesToRadians(86d)), ArchReason.AbutmentSteep);
    }

    [Fact]
    public void ChangingRelativesKeepsOnlyTheProportionsTheNextTypeCanTake() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.Horseshoe).Risen(-1.2), feet.Span), [], 1d);
        ArchState lobed = ArchGuides.Type.Written(state, ArchType.LobedHorseshoe).ThrowIfFail();
        Assert.Equal(9, lobed.Lobes);
        RhinoHost.PointsClose(new(0d, -12d, 0d), lobed.Arch.At(lobed.Arch.Shape.Profile.Line.At(1d)), 1e-8);
        ArchState trefoil = lobed with { Relatives = Some(ArchFamily.Multifoil) };
        ArchState chosen = ArchGuides.Type.Written(trefoil, ArchType.Trefoil).ThrowIfFail();
        ArchState pointed = ArchGuides.Crown.Written(chosen, ArchCrown.Pointed).ThrowIfFail();
        RhinoHost.PointsClose(new(0d, -2.5 * (1d + double.Sqrt(3d)), 0d), pointed.Arch.Top, 1e-8);
        Assert.Equal(ArchCrown.Pointed, ArchGuides.Type.Written(pointed, ArchType.Cinquefoil).ThrowIfFail().Crown);
    }

    [Fact]
    public void RepeatedEditsKeepTheGothicTypeDeterminedByItsCompassRadius()
        => Gen.Bool.Select(Gen.Int[2, 16], Gen.OneOf(-1d, 1d)).Array[2, 14].Sample(edits => {
            ArchState start = new(new Arch(ArchShape.First(ArchType.Equilateral), feet.Span), [], 1d);
            Seq<(ArchState Held, double Span, double Ratio)> states = toSeq(edits).Scan(
                (Held: start, Span: 10d, Ratio: double.Sqrt(3d) / 2d), static (previous, edit) => {
                    (bool resize, int size, double side) = edit;
                    double ratio = side * (0.5 + size / 20d);
                    return resize
                        ? (ArchGuides.Span.Written(previous.Held, size).ThrowIfFail(), size, previous.Ratio)
                        : (ArchGuides.Rise.Written(previous.Held, previous.Span * ratio).ThrowIfFail(), previous.Span, ratio);
                });
            Assert.All(states.Tail, row => {
                Arch arch = row.Held.Arch;
                RhinoHost.PointsClose(new(-5d + row.Span, 0d, 0d), arch.Span.End, 1e-8);
                RhinoHost.PointsClose(new(-5d + row.Span / 2d, row.Span * row.Ratio, 0d), arch.At(arch.Shape.Profile.Line.At(1d)), 1e-8);
                double radius = 0.25 + row.Ratio * row.Ratio;
                Assert.Equal(radius, arch.Shape.Profile.Arcs[0].Circle.Radius, 1e-9);
                ArchType expected = double.Abs(radius - 1d) < 1e-9 ? ArchType.Equilateral : radius < 1d ? ArchType.Drop : ArchType.Lancet;
                Assert.Equal(expected, row.Held.Type);
            });
        }, iter: 48);

    [Fact]
    public void AnEchoNamesTheFirstChangeInTheOrderTheDesignReadsThem() {
        ArchState plain = new(new Arch(ArchShape.First(ArchType.Semicircular), feet.Span), [], 1d);
        ArchState before = plain.With(plain.Arch with { Ring = Some(plain.Stone) });
        ArchState jointed = before.With(before.Arch with { Ring = Some(before.Stone with { Joint = 2d * before.Stone.Joint }) });
        ArchState both = jointed.With(jointed.Arch with { Span = jointed.Arch.Span.Reaching(1.5d * jointed.Span).ThrowIfFail() });
        static Option<string> Named(Widget echo)
            => echo.Parts.Bind(static part => part.Primitives).Choose(static primitive => Optional(primitive as Primitive.Label))
                .Bind(static label => label.Readout.Runs).Choose(static run => Optional(run as ReadoutRun.Text)).Head.Map(static run => run.Content.Trim());
        Assert.Equal(Some("Joint"), Named(ArchMotion.Echo(before, jointed)));
        Assert.Equal(Some("Span"), Named(ArchMotion.Echo(before, both)));
        Assert.Empty(ArchMotion.Echo(before, before).Parts);
    }
}
