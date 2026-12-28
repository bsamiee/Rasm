using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Viewport.Drawing;
using CsCheck;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rhino;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InterfaceTests(Fixtures fixtures) {
    [Theory]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [InlineData(nameof(ArchType.Semicircular), 3600d, 300d)]
    [InlineData(nameof(ArchType.Flat), 3000d, 300d)]
    [InlineData(nameof(ArchType.CamberedJack), 1200d, 220d)]
    public async Task PressingAddStonesSizesTheCrownInMillimetresAndClosesTheMenu(string type, double span, double crown) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Arch arch = new(ArchShape.First(ArchType.Get(type)), Springings.Span.Reaching(span).ThrowIfFail());
        ArchState changed = await RhinoHost.RunAsync(RhinoHost.Native(
            from units in Scopes.Changed(() => doc.ModelUnitSystem, value => doc.ModelUnitSystem = value, UnitSystem.Millimeters)
            from view in Calls.Of(() => doc.Views.ActiveView)
            from framed in Calls.Accepted(() => view.ActiveViewport.ZoomBoundingBox(new BoundingBox(-span, -span, -span, span, span, span)))
            let source = StateSource.Held(new ArchState(arch, [], RhinoMath.UnitScale(doc.ModelUnitSystem, UnitSystem.Meters)) { Menu = new ProfileMenu(arch.Shape.Type.Family, Row: int.MaxValue) })
            from menu in atomIO(Widget.Empty)
            let author = ArchWidget.Definition with {
                InViewport = ArchWidget.Definition.InViewport.Map<Func<WidgetState<ArchState>, ViewportRef, Widget>>(draw =>
                    (state, row) => menu.Swap(_ => draw(state, row))),
            }
            from shown in author.Show(new WidgetSource<ArchState>.State(source, new WidgetHost.Overlay {
                Document = Some(doc), In = new ViewportTarget.Id(view.ActiveViewportID),
            }))
            let owner = Assert.Single(menu.Value.Parts, static part => part.FocusKey == Some(ArchParameters.Ring.Key) && part.Input is PartInput.Press)
            from pressed in Assert.IsType<PartInput.Press>(owner.Input).Run.Ran([], arch.Top)
            from targets in source.Read
            select Assert.Single(targets)));
        Assert.Equal(crown, changed.Arch.Ring.ToFin().ThrowIfFail().Crown, 1e-9);
        Assert.True(changed.Menu.IsNone);
    }

    public static TheoryData<string, double, double, MasonryReason> Limits
        => new() {
            { nameof(ArchType.Segmental), 5d, 5.001, MasonryReason.HalfCirclePassed },
            { nameof(ArchType.Segmental), -5d, -5.001, MasonryReason.HalfCirclePassed },
            { nameof(ArchType.Segmental), 0.2, 0d, MasonryReason.Sunk },
            { nameof(ArchType.Segmental), -0.2, -0.199, MasonryReason.Sunk },
            { nameof(ArchType.Horseshoe), 5d, 4.999, MasonryReason.HalfCircleMissed },
            { nameof(ArchType.PointedHorseshoe), double.Sqrt(125d / 3d), 6.45, MasonryReason.NothingReturns },
            { nameof(ArchType.LobedHorseshoe), 5d, 4.999, MasonryReason.LobeUnfooted },
            { nameof(ArchType.Drop), 5d, 4.999, MasonryReason.HalfCircleMissed },
            { nameof(ArchType.ThreeCenteredOgee), 5d, 4.999, MasonryReason.HaunchSinks },
            { nameof(ArchType.FourCenteredOgee), 5d / double.TanPi(1d / 8d), 12.072, MasonryReason.HaunchStraightens },
            { nameof(ArchType.FourCenteredOgee), 5d, 4.999, MasonryReason.HaunchSinks },
            { nameof(ArchType.ThreeCenteredOgee), 5d / double.TanPi(1d / 8d), 12.072, MasonryReason.HaunchStraightens },
            { nameof(ArchType.Depressed), 5d, 5.001, MasonryReason.HalfEllipse },
            { nameof(ArchType.ReverseOgee), 0.4, 0.399, MasonryReason.Sunk },
            { nameof(ArchType.ReverseOgee), 5d, 5.001, MasonryReason.HaunchFolds },
            { nameof(ArchType.Depressed), 0.4, 0.399, MasonryReason.Sunk },
            { nameof(ArchType.PseudoElliptical), 5d, 5.001, MasonryReason.HalfEllipse },
            { nameof(ArchType.Tudor), 2.5, 2.499, MasonryReason.CrownLevel },
            { nameof(ArchType.Tudor), 5d * double.Sqrt(2d), 7.072, MasonryReason.CentersLevel },
            { nameof(ArchType.Catenary), 0.5, 0.499, MasonryReason.Sunk },
            { nameof(ArchType.Parabolic), 0.5, 0.499, MasonryReason.Sunk },
            { nameof(ArchType.Elliptical), 0.5, 0.499, MasonryReason.Sunk },
            { nameof(ArchType.CamberedJack), 10d / 12d, 0.834, MasonryReason.CamberPassed },
        };

    [Theory]
    [MemberData(nameof(Limits), DisableDiscoveryEnumeration = true)]
    public void TheCrownStopsAtTheLastConstructibleRiseAndTypingPastItExplainsWhy(string type, double limit, double past, MasonryReason reason) {
        ArchState state = new(new Arch(ArchShape.First(ArchType.Get(type)), Springings.Span), [], 1d);
        Expect.FailedReason(ArchParameters.Rise.Written(state, past), reason);
        (double stop, Option<Error> refused) = ArchParameters.Rise.Domain(state).Nearest(past);
        Assert.Equal(limit, stop, 1e-9);
        Assert.Equal(reason, refused.ToFin().ThrowIfFail().Single<Fault<MasonryReason>>().Reason.ToFin().ThrowIfFail());
        Arch reached = ArchParameters.Rise.Written(state, limit).ThrowIfFail().Arch;
        RhinoHost.PointsClose(new(0d, limit, 0d), reached.At(reached.Shape.Profile.Line.At(1d)), 1e-8);
    }

    [Fact]
    public void TheFiveCenteredProfileStopsBeforeItsMiddleCentersCanNoLongerMeet() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.PseudoElliptical), Springings.Span), [], 1d);
        Arch last = ArchParameters.Rise.Written(state, 1.4).ThrowIfFail().Arch;
        Assert.Equal(3, last.Shape.Profile.Line.Arcs.Count);
        RhinoHost.PointsClose(new(0d, 1.4, 0d), last.At(last.Shape.Profile.Line.At(1d)), 1e-8);
        Expect.FailedReason(ArchParameters.Rise.Written(state, 1.399), MasonryReason.CentersMiss);
    }

    [Fact]
    public void NamingALancetForbidsADropRiseThatTheFreeCrownCanReach() {
        PlacementSession stage = ArchPlacement.Type.Written(PlacementSession.First(ArchType.Drop), ArchType.Lancet).ThrowIfFail() with {
            Plane = ArchPlane.CPlane,
            Site = new PlacementSite.Springing(new ArchGround(Point3d.Origin,
                new ViewFrame(new ViewportTarget.Active(), Plane.WorldXY) { Direction = -Vector3d.ZAxis }, None)),
        };
        ArchState across = ArchParameters.Span.Written(stage.Begun.ThrowIfFail(), 10d).ThrowIfFail();
        PlacementSession spanned = stage.Reached(across).ThrowIfFail();
        ArchState named = spanned.Risen(spanned.AtSpan.ToFin().ThrowIfFail());
        double fifth = double.Sqrt(55d);
        Expect.FailedReason(ArchParameters.Rise.Written(named, fifth), MasonryReason.ShortOfEquilateral);
        double equilateral = 5d * double.Sqrt(3d);
        Assert.Equal(equilateral, ArchParameters.Rise.Domain(named).Nearest(fifth).At, 1e-9);
        Assert.Equal(ArchType.Lancet, ArchParameters.Rise.Written(named, equilateral).ThrowIfFail().Type);
        Arch free = ArchParameters.Rise.Written(named with { Draft = None }, fifth).ThrowIfFail().Arch;
        Assert.Equal(ArchType.Drop, free.Shape.Type);
        Assert.Equal(8d, free.Shape.Profile.Arcs[0].Circle.Radius * free.Length, 1e-9);
    }

    [Theory]
    [InlineData("panj-o-haft tond")]
    [InlineData("پنج او هفت تند")]
    public void ANameInEitherScriptSetsTheProfileAndItsRiseWithoutTurningTheArchOver(string name) {
        double rise = ArchName.Search(name)[0].Shape.Rise;
        ArchState hung = new(Springings.Semicircle with { Shape = ArchShape.First(ArchType.Semicircular).Oriented(-1d) }, [], 1d);
        ArchShape named = ArchParameters.Name.Written(hung, name).ThrowIfFail().Arch.Shape;
        Assert.Equal(ArchType.PanjOHaft, named.Type);
        Assert.Equal(-rise, named.Rise, 1e-12);
        Expect.FailedReason(ArchParameters.Name.Written(hung, "no such arch"), ArchReason.NameUnknown);
        Expect.FailedReason(ArchParameters.Name.Written(hung, " "), ArchReason.NameUnknown);
    }

    [Fact]
    public void AFixedBasketHandleChangesSpanAboutItsMiddleWhenTheCrownCrossesTheFloor()
        => Gen.Int[1, 100].Sample(static rise => {
            ArchState state = new(new Arch(ArchShape.First(ArchType.BasketHandle), Springings.Span), [], 1d);
            Arch moved = ArchParameters.Rise.Written(state, -rise).ThrowIfFail().Arch;
            Assert.Equal(0d, moved.Span.Start.X + moved.Span.End.X, 1e-9);
            Assert.Equal(4d * rise / (3d - double.Sqrt(3d)), moved.Length, 1e-9);
            RhinoHost.PointsClose(new(0d, -rise, 0d), moved.Top, 1e-9);
        }, iter: 32);

    [Fact]
    public void RemovingTheKeyRestoresEqualVoussoirsAndAllowsAnEvenCount() {
        ArchState plain = new(Springings.Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 4 } }, [], 1d);
        ArchState keyed = ArchParameters.Keystone.Written(plain, value: true).ThrowIfFail();
        RingSection section = keyed.Arch.Section.ToFin().ThrowIfFail();
        Assert.Equal(5, section.Stones.Count);
        Assert.Equal(1.25, (section.Stones[2].To - section.Stones[2].From) / section.Stones[0].To, 1e-9);
        Assert.Equal(6.25, section.Outer(1d, section.Raised(2)).Imaginary * keyed.Span, 1e-9);
        ArchState removed = ArchParameters.Keystone.Written(keyed, value: false).ThrowIfFail();
        Assert.False(removed.Stone.Keystone);
        ArchState even = ArchParameters.StoneCount.Written(removed, 4).ThrowIfFail();
        Assert.Equal(plain.Arch, even.Arch);
    }

    [Fact]
    public void AKeyKeepsCountDragRailsAlignedAndEnforcesJointLimits() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.Flat), Springings.Span) {
            Ring = new ArchRing(1d, 2d) { Count = 5, Joint = 0.5, Keystone = true, KeyWidth = 2d },
        }, [], 1d);
        Expect.FailedReason(ArchParameters.StoneCount.Written(state, 8), MasonryReason.StonesThin);
        Expect.FailedReason(ArchParameters.StoneCount.Written(state, 1), MasonryReason.KeystoneAlone);
        RingSection section = state.Arch.Section.ToFin().ThrowIfFail();
        Scale scale = Assert.IsType<Domain<int>.Measured>(ArchParameters.StoneCount.Domain(state)).Scale;
        Seq<(int Index, Track Track, Line Bed)> guides = ArchGuides.JointGuides(state.Arch, section, scale);
        Assert.Equal(2, guides.Count);
        Assert.All(guides, guide => RhinoHost.PointsClose(guide.Bed.PointAt(0.5), guide.Track.At(section.Ring.Count).ThrowIfFail().Origin, 1e-8));
    }

    [Fact]
    public void AKeelRefusesAnOffsetThatWouldEraseItsHollowQuarterCircle() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.Keel), Springings.Span) { Ring = new ArchRing(1d, 2d) }, [], 1d);
        Expect.FailedReason(ArchParameters.Ring.Written(state, 2.5), MasonryReason.HollowPassed);
        Expect.FailedReason(ArchParameters.Foot.Written(state, 2.5), MasonryReason.HollowPassed);
    }

    [Fact]
    public void RecessedOrdersStopBeforeTheInnerRingIsTooThinWhicheverSizeIsTyped() {
        ArchState state = new(Springings.Semicircle with { Ring = new ArchRing(1d, 2d) { Rings = 3 } }, [], 1d);
        Expect.FailedReason(ArchParameters.RingStep.Written(state, 1d), ArchReason.OrdersDeep);
        Assert.Equal(0.975, ArchParameters.RingStep.Domain(state).Nearest(1d).At, 1e-9);
        Expect.FailedReason(ArchParameters.Rings.Written(state, 21), MasonryReason.RingsThin);

        ArchState stepped = ArchParameters.RingStep.Written(state, 0.5).ThrowIfFail();
        Assert.Equal(0.5, stepped.Stone.Step, 1e-9);
        Expect.FailedReason(ArchParameters.Rings.Written(stepped, 5), ArchReason.OrdersDeep);
        Expect.FailedReason(ArchParameters.Depth.Written(stepped, 1d), ArchReason.DepthClosed);
        Assert.Equal(4, ArchParameters.Rings.Written(stepped, 4).ThrowIfFail().Stone.Rings);
    }

    [Fact]
    public void AnOgeeRefusesAKeystoneProjectionPastItsHollowCrownCenter() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.ThreeCenteredOgee), Springings.Span) {
            Ring = new ArchRing(4d, 2d) { Count = 13, Keystone = true },
        }, [], 1d);
        Expect.FailedReason(ArchParameters.KeyProjection.Written(state, 1.5), MasonryReason.HollowPassed);
    }

    [Fact]
    public void ThickeningTheFeetMayWidenAnAutomaticPierButCannotOverlapAFixedOne() {
        Arch arch = Springings.Semicircle with { Ring = new ArchRing(1d, 2d), Row = new Arcade(2) };
        ArchState automatic = new(arch, [], 1d);
        Arch wider = ArchParameters.Foot.Written(automatic, 1.5).ThrowIfFail().Arch;
        RhinoHost.PointsClose(new(8d, 0d, 0d), wider.Stood[1].Span.Start, 1e-9);
        ArchState fixedPier = new(arch with { Row = new Arcade(2) { Piers = [2d] } }, [], 1d);
        Expect.FailedReason(ArchParameters.Foot.Written(fixedPier, 1.5), ArchReason.RingsOverlap);
    }

    [Fact]
    public void MatchingANeighborsCrownAccountsForBothFloorLevelsAndBothStilts() {
        Arch neighbor = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Validated(new(1d, 2d, 3d), new(5d, 2d, 3d), -Vector3d.YAxis).ThrowIfFail()) { Stilt = 0.75 };
        Arch arch = new(ArchShape.First(ArchType.Parabolic), ArchSpan.Validated(new(0d, 0d, 1d), new(7d, 0d, 1d), -Vector3d.YAxis).ThrowIfFail()) { Stilt = 1.5 };
        ArchState state = new(arch, ArchState.Nearest(arch, [(Guid.Empty, neighbor)]), 1d);
        Scale scale = Assert.IsType<Domain<double>.Measured>(ArchParameters.Rise.Domain(state)).Scale;
        Detent place = Assert.Single(scale.Detents, static mark => mark.Of.IsSome);
        RhinoHost.PointsClose(new(3.5, 0d, 5.75), ArchParameters.Rise.Written(state, place.At).ThrowIfFail().Arch.Top, 1e-9);
    }

    public static TheoryData<Key, double, double, IFaultReason> Stops
        => new() {
            { ArchParameters.Span.Key, 0.3, 0.299, ArchReason.SpanClosed },
            { Property.Of(static (ArchState state) => state.Arch.Stilt).Key, 0d, -0.01, ArchReason.SpringingSunk },
            { ArchParameters.Ring.Key, 0d, -0.01, ArchReason.NoStones },
            { ArchParameters.Foot.Key, 0.25, 0.249, MasonryReason.FootBreaks },
            { ArchParameters.Depth.Key, -0.05, -0.049, ArchReason.DepthClosed },
            { ArchParameters.Joint.Key, double.Tau / 9d, 0.70, MasonryReason.JointsWide },
            { Property.Of(static (ArchState state) => state.Pier).Key, 2d, 1.999, ArchReason.RingsOverlap },
            { Property.Of(static (ArchState state) => state.Tilt).Key, double.Pi, 3.15, ArchReason.FlatOnFloor },
            { ArchParameters.KeyWidth.Key, 0.5, 0.49, MasonryReason.KeystoneNarrow },
            { ArchParameters.KeyWidth.Key, 2d, 2.01, MasonryReason.KeystoneWide },
            { ArchParameters.KeyProjection.Key, 0d, -0.01, MasonryReason.KeystoneSunk },
            { Property.Of(static (ArchState state) => state.Arch.Ring, static ring => ring.LeftJamb).Key, double.Pi / 3d, 1.05, ArchReason.JambLevel },
            { Property.Of(static (ArchState state) => state.Arch.Ring, static ring => ring.RightJamb).Key, double.Atan(-0.99), -0.8, ArchReason.JambsCross },
        };

    [Theory]
    [MemberData(nameof(Stops), DisableDiscoveryEnumeration = true)]
    public void AHandleStopsAtThePhysicalLimitThatTypingPastItNames(Key key, double limit, double beyond, IFaultReason reason) {
        ArchState state = new(Springings.Semicircle with { Ring = new ArchRing(1d, 10d) { Count = 9, Keystone = true }, Row = new Arcade(2) }, [], 1d);
        Property<ArchState, double> part = Assert.Single(ArchParts.All.OfType<PropertyHandle<ArchState, double>>(),
            handle => handle.Offered(state) && handle.Value.Key == key).Member;
        Assert.Equal(reason, Assert.Single(part.Written(state, beyond).RequireFailure().Reasons<IFaultReason>()));
        (double stopped, Option<Error> why) = part.Domain(state).Nearest(beyond);
        Assert.Equal(limit, stopped, 1e-9);
        Assert.Equal(reason, Assert.Single(why.ToFin().ThrowIfFail().Reasons<IFaultReason>()));
        _ = part.Written(state, stopped).ThrowIfFail();
    }

    public static TheoryData<string> Profiles => [.. ArchType.Items.Select(static type => type.Key)];

    [Theory]
    [MemberData(nameof(Profiles))]
    public void AReachableDetentHasTheSameGeometryInBothUnitSystems(string type) {
        ArchShape shape = ArchShape.First(ArchType.Get(type));
        ArchState metres = new(new Arch(shape, Springings.Span) {
            Ring = new ArchRing(0.75, 1d) { Taper = 1.5, Keystone = true }, Row = new Arcade(2),
        }, [], 1d);
        ArchState millimetres = new(new Arch(shape, Springings.Span.Reaching(10000d).ThrowIfFail()) {
            Ring = new ArchRing(750d, 1000d) { Taper = 1.5, Keystone = true }, Row = new Arcade(2),
        }, [], 0.001);
        Property<ArchState, double>[] offered = [.. ArchParts.All.OfType<PropertyHandle<ArchState, double>>()
            .Where(handle => handle.Offered(metres)).Select(static handle => handle.Member)];
        Assert.Contains(offered, static part => part.Key == ArchParameters.Rise.Key);
        Assert.Contains(offered, static part => part.Key == ArchParameters.Ring.Key);
        Assert.All(offered, part => {
            Scale scale = Assert.IsType<Domain<double>.Measured>(part.Domain(metres)).Scale;
            double current = part.Read(metres).ToFin().ThrowIfFail();
            Assert.InRange(scale.Signed ? double.Abs(current) : current, scale.Low.At, scale.High.At);
            Assert.Equal(current, part.Read(millimetres).ToFin().ThrowIfFail(), 1e-9);
            Seq<Detent> marks = Assert.IsType<Domain<double>.Measured>(part.Domain(millimetres)).Scale.Detents;
            Assert.Equal(scale.Detents.Count, marks.Count);
            Assert.All(scale.Detents, (place, index) => {
                Assert.Equal(place.At, marks[index].At, 1e-9);
                ArchState expected = part.Written(metres, place.At).ThrowIfFail();
                ArchState changed = part.Written(millimetres, place.At).ThrowIfFail();
                Assert.Equal(place.At, part.Read(changed).ToFin().ThrowIfFail(), 1e-8);
                Assert.Equal(expected.Arch.Contour.Count, changed.Arch.Contour.Count);
                Assert.All(expected.Arch.Contour.Zip(changed.Arch.Contour), static pair => RhinoHost.PointsClose(pair.First, pair.Second / 1000d, 1e-8));
                Assert.Equal(expected.Pier, changed.Pier / 1000d, 1e-8);
                Assert.Equal(expected.Stone.KeyWidth, changed.Stone.KeyWidth, 1e-8);
                Assert.Equal(expected.Stone.KeyProjection, changed.Stone.KeyProjection / 1000d, 1e-8);
            });
        });
    }

    [Fact]
    public void APointedRingOffersEachExtradosCornerAsAnEditableChoice() {
        Arch arch = new(ArchShape.First(ArchType.Lancet), Springings.Span) { Ring = new ArchRing(1d, 2d) };
        ArchState pointed = new(arch, [], 1d);
        PropertyHandle<ArchState, ArcCorner> handle = Assert.Single(ArchParts.All.OfType<PropertyHandle<ArchState, ArcCorner>>());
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
        ArchState jack = new(new Arch(ArchShape.First(ArchType.Flat), Springings.Span) { Ring = new ArchRing(1d, 2d) }, [], 1d);
        Seq<PropertyHandle<ArchState>> offered = ArchParts.All.Filter(handle => handle.Offered(jack));
        Assert.DoesNotContain(offered, static handle => handle.Value.Key == ArchParameters.Foot.Key);
        Assert.Contains(offered, static handle => handle.Value.Key == ArchParameters.Slope.Key);
        Expect.FailedReason(ArchParameters.Slope.Written(jack, double.DegreesToRadians(44d)), MasonryReason.AbutmentFlat);
        Expect.FailedReason(ArchParameters.Slope.Written(jack, double.DegreesToRadians(86d)), MasonryReason.AbutmentSteep);
    }

    [Fact]
    public void ChangingRelativesKeepsOnlyTheProportionsTheNextTypeCanTake() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.Horseshoe).Risen(-1.2), Springings.Span), [], 1d);
        ArchState lobed = ArchParameters.Type.Written(state, ArchType.LobedHorseshoe).ThrowIfFail();
        Assert.Equal(9, lobed.Lobes);
        RhinoHost.PointsClose(new(0d, -12d, 0d), lobed.Arch.At(lobed.Arch.Shape.Profile.Line.At(1d)), 1e-8);
        ArchState trefoil = lobed with { Menu = new ProfileMenu(ArchFamily.Multifoil) };
        ArchState chosen = ArchParameters.Type.Written(trefoil, ArchType.Trefoil).ThrowIfFail();
        ArchState pointed = ArchParameters.Crown.Written(chosen, ArchCrown.Pointed).ThrowIfFail();
        RhinoHost.PointsClose(new(0d, -2.5 * (1d + double.Sqrt(3d)), 0d), pointed.Arch.Top, 1e-8);
        Assert.Equal(ArchCrown.Pointed, ArchParameters.Type.Written(pointed, ArchType.Cinquefoil).ThrowIfFail().Crown);
    }

    [Fact]
    public void RepeatedEditsKeepTheGothicTypeDeterminedByItsCompassRadius()
        => Gen.Bool.Select(Gen.Int[2, 16], Gen.OneOf(-1d, 1d)).Array[2, 14].Sample(static edits => {
            ArchState start = new(new Arch(ArchShape.First(ArchType.Equilateral), Springings.Span), [], 1d);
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
                RhinoHost.PointsClose(new(-5d + row.Span / 2d, row.Span * row.Ratio, 0d), arch.At(arch.Shape.Profile.Line.At(1d)), 1e-8);
                double radius = 0.25 + row.Ratio * row.Ratio;
                Assert.Equal(radius, arch.Shape.Profile.Arcs[0].Circle.Radius, 1e-9);
                ArchType expected = double.Abs(radius - 1d) < 1e-9 ? ArchType.Equilateral : radius < 1d ? ArchType.Drop : ArchType.Lancet;
                Assert.Equal(expected, row.Held.Type);
            });
        }, iter: 48);

    [Fact]
    public void AnEchoNamesTheFirstChangeInTheOrderTheDesignReadsThem() {
        ArchState plain = new(new Arch(ArchShape.First(ArchType.Semicircular), Springings.Span), [], 1d);
        ArchState before = plain.With(plain.Arch with { Ring = Some(plain.Stone with { Joint = 0.01d }) });
        ArchState jointed = before.With(before.Arch with { Ring = Some(before.Stone with { Joint = 0.02d }) });
        ArchState both = jointed.With(jointed.Arch with { Span = jointed.Arch.Span.Reaching(1.5d * jointed.Span).ThrowIfFail() });
        static Option<string> Named(Widget echo)
            => echo.Parts.Bind(static part => part.Primitives).Choose(static primitive => Optional(primitive as Primitive.Label))
                .Bind(static label => label.Readout.Runs).Choose(static run => Optional(run as ReadoutRun.Text)).Head.Map(static run => run.Content.Trim());
        Assert.Equal(Some("Joint"), Named(ArchMotion.Echo(before, jointed)));
        Assert.Equal(Some("Span"), Named(ArchMotion.Echo(before, both)));
        Assert.Empty(ArchMotion.Echo(before, before).Parts);
    }
}
