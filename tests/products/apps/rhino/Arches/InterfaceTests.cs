using System.Globalization;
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
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rhino;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InterfaceTests(Fixtures fixtures) {
    private static ArchState InMetres(Arch arch) => new(arch, [], 1d);

    // --- [MENU]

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
                Document = Some(doc), In = (ViewportTarget)view.ActiveViewportID,
            }))
            let owner = Assert.Single(menu.Value.Parts, static part => part.FocusKey == Some(ArchParameters.Ring.Key) && part.Input is PartInput.Press)
            from pressed in Assert.IsType<PartInput.Press>(owner.Input).Run.Ran([], arch.Top)
            from targets in source.Read
            select Assert.Single(targets)));
        Assert.Equal(crown, changed.Arch.Ring.ToFin().ThrowIfFail().Crown, 1e-9);
        Assert.True(changed.Menu.IsNone);
    }

    // --- [RISES]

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
        ArchState state = InMetres(new Arch(ArchShape.First(ArchType.Get(type)), Springings.Span));
        Expect.FailedReason(ArchParameters.Rise.Written(state, past), reason);
        (double stop, Option<Error> refused) = ArchParameters.Rise.Domain(state).Nearest(past);
        Assert.Equal(limit, stop, 1e-9);
        Assert.Equal(reason, refused.ToFin().ThrowIfFail().Single<Fault<MasonryReason>>().Reason.ToFin().ThrowIfFail());
        Arch reached = ArchParameters.Rise.Written(state, limit).ThrowIfFail().Arch;
        RhinoHost.PointsClose(new(0d, limit, 0d), reached.At(reached.Shape.Profile.Line.At(1d)), 1e-8);
    }

    [Fact]
    public void TheFiveCenteredProfileStopsBeforeItsMiddleCentersCanNoLongerMeet() {
        ArchState state = InMetres(new Arch(ArchShape.First(ArchType.PseudoElliptical), Springings.Span));
        Arch last = ArchParameters.Rise.Written(state, 1.4).ThrowIfFail().Arch;
        Assert.Equal(3, last.Shape.Profile.Line.Arcs.Count);
        RhinoHost.PointsClose(new(0d, 1.4, 0d), last.At(last.Shape.Profile.Line.At(1d)), 1e-8);
        Expect.FailedReason(ArchParameters.Rise.Written(state, 1.399), MasonryReason.CentersMiss);
    }

    [Fact]
    public void NamingALancetForbidsADropRiseThatTheFreeCrownCanReach() {
        PlacementSession stage = ArchPlacement.Type.Written(PlacementSession.First(ArchType.Drop), ArchType.Lancet).ThrowIfFail() with {
            Plane = ArchPlane.CPlane,
            Site = new PlacementSite.Springing(new ArchGround(Point3d.Origin, ArchGround.Coordinates, None)),
        };
        ArchState across = ArchParameters.Span.Written(stage.Begun.ThrowIfFail(), 10d).ThrowIfFail();
        PlacementSession spanned = stage.Reached(across).ThrowIfFail();
        ArchState named = spanned.Risen(spanned.AtSpan.ToFin().ThrowIfFail().Draft);
        double fifth = double.Sqrt(55d);
        Expect.FailedReason(ArchParameters.Rise.Written(named, fifth), MasonryReason.ShortOfEquilateral);
        double equilateral = 5d * double.Sqrt(3d);
        Assert.Equal(equilateral, ArchParameters.Rise.Domain(named).Nearest(fifth).At, 1e-9);
        Assert.Equal(ArchType.Lancet, ArchParameters.Rise.Written(named, equilateral).ThrowIfFail().Type);
        Arch free = ArchParameters.Rise.Written(named with { Draft = None }, fifth).ThrowIfFail().Arch;
        Assert.Equal(ArchType.Drop, free.Shape.Type);
        Assert.Equal(8d, free.Shape.Profile.Arcs[0].Circle.Radius * free.Length, 1e-9);
    }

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

    // --- [TYPES]

    [Fact]
    public void ChangingRelativesKeepsOnlyTheProportionsTheNextTypeCanTake() {
        ArchState lobed = ArchParameters.Type.Written(InMetres(new Arch(ArchShape.First(ArchType.Horseshoe).Risen(-1.2), Springings.Span)), ArchType.LobedHorseshoe).ThrowIfFail();
        Assert.Equal(9, lobed.Lobes);
        RhinoHost.PointsClose(new(0d, -12d, 0d), lobed.Arch.At(lobed.Arch.Shape.Profile.Line.At(1d)), 1e-8);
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
                RhinoHost.PointsClose(new(-5d + row.Span / 2d, row.Span * row.Ratio, 0d), arch.At(arch.Shape.Profile.Line.At(1d)), 1e-8);
                double radius = 0.25 + row.Ratio * row.Ratio;
                Assert.Equal(radius, arch.Shape.Profile.Arcs[0].Circle.Radius, 1e-9);
                Assert.Equal(double.Abs(radius - 1d) < 1e-9 ? ArchType.Equilateral : radius < 1d ? ArchType.Drop : ArchType.Lancet, row.Held.Type);
            });
        }, iter: 48);

    // --- [RINGS]

    [Fact]
    public void RemovingTheKeyRestoresEqualVoussoirsAndAllowsAnEvenCount() {
        ArchState plain = InMetres(Springings.Semicircle with { Ring = new ArchRing(1d, 2d) { Count = 4 } });
        ArchState keyed = ArchParameters.Keystone.Written(plain, value: true).ThrowIfFail();
        RingSection section = keyed.Arch.Section.ToFin().ThrowIfFail();
        Assert.Equal(5, section.Stones.Count);
        Assert.Equal(1.25, (section.Spans[2].To - section.Spans[2].From) / section.Spans[0].To, 1e-9);
        Assert.Equal(6.25, section.Outer(1d, section.Raised(2)).Imaginary * keyed.Span, 1e-9);
        ArchState removed = ArchParameters.Keystone.Written(keyed, value: false).ThrowIfFail();
        Assert.False(removed.Stone.Keystone);
        Assert.Equal(plain.Arch, ArchParameters.StoneCount.Written(removed, 4).ThrowIfFail().Arch);
    }

    [Fact]
    public void AKeyKeepsCountDragRailsAlignedAndEnforcesJointLimits() {
        ArchState state = InMetres(new Arch(ArchShape.First(ArchType.Flat), Springings.Span) {
            Ring = new ArchRing(1d, 2d) { Count = 5, Joint = 0.5, Keystone = true, KeyWidth = 2d },
        });
        Expect.FailedReason(ArchParameters.StoneCount.Written(state, 8), MasonryReason.StonesThin);
        Expect.FailedReason(ArchParameters.StoneCount.Written(state, 1), MasonryReason.KeystoneAlone);
        Scale scale = Assert.IsType<Domain<int>.Measured>(ArchParameters.StoneCount.Domain(state)).Scale;
        Seq<(int Index, Track Track, Line Bed)> guides = ArchParts.JointGuides(state.Arch, state.Arch.Section.ToFin().ThrowIfFail(), scale);
        Assert.Equal(2, guides.Count);
        Assert.All(guides, static guide => RhinoHost.PointsClose(guide.Bed.PointAt(0.5), guide.Track.At(5d).ThrowIfFail().Origin, 1e-8));
    }

    [Fact]
    public void AKeelRefusesAnOffsetThatWouldEraseItsHollowQuarterCircle() {
        ArchState state = InMetres(new Arch(ArchShape.First(ArchType.Keel), Springings.Span) { Ring = new ArchRing(1d, 2d) });
        Expect.FailedReason(ArchParameters.Ring.Written(state, 2.5), MasonryReason.HollowPassed);
        Expect.FailedReason(ArchParameters.Foot.Written(state, 2.5), MasonryReason.HollowPassed);
    }

    [Fact]
    public void AnOgeeRefusesAKeystoneProjectionPastItsHollowCrownCenter() {
        ArchState state = InMetres(new Arch(ArchShape.First(ArchType.ThreeCenteredOgee), Springings.Span) { Ring = new ArchRing(4d, 2d) { Count = 13, Keystone = true } });
        Expect.FailedReason(ArchParameters.KeyProjection.Written(state, 1.5), MasonryReason.HollowPassed);
    }

    [Fact]
    public void ThickeningTheFeetWidensAnAutomaticPierAndEndsTheRingsOverAFixedOne() {
        Arch arch = Springings.Semicircle with { Ring = new ArchRing(1d, 2d), Row = new Arcade(2) };
        Arch wider = ArchParameters.Foot.Written(InMetres(arch), 1.5).ThrowIfFail().Arch;
        RhinoHost.PointsClose(new(8d, 0d, 0d), wider.Stood[1].Span.Start, 1e-9);
        Arch ended = ArchParameters.Foot.Written(InMetres(arch with { Row = new Arcade(2) { Piers = [2d] } }), 1.5).ThrowIfFail().Arch;
        Assert.All([ended.Stood[0].Ends.Right, ended.Stood[1].Ends.Left], static line => Assert.Equal(1d, line.IfNone(0d), 1e-9));
        Assert.All(ended.Stood, static bay => {
            ArcPolygon opening = bay.Stonework.ThrowIfFail().Opening(0d, ArchStone.Drawn, bay.Floor);
            double reach = bay.Ends.Right.IsSome ? opening.Bounds.Max.X : -opening.Bounds.Min.X;
            Assert.Equal(1d, (reach - 0.5d) * bay.Length, 1e-9);
        });
    }

    // --- [HANDLES]

    [Fact]
    public void PullingOneSpringingKeepsTheOppositeFootAndTheStoneSizesWhileScalingOnlyTheRise()
        => Gen.Int[4, 20].Sample(static length => {
            Arch arch = new(ArchShape.First(ArchType.Parabolic).Risen(0.4), ArchSpan.Create(new(1d, 2d, 3d), new(1d, 12d, 3d), Vector3d.XAxis)) {
                Ring = new ArchRing(0.3, 0.5) { Taper = 1.5, Joint = 0.014 }, Stilt = 1.2,
            };
            ArchState pulled = ArchParameters.Span.Written(InMetres(arch), length).ThrowIfFail();
            Assert.Equal(arch.Span.Start, pulled.Arch.Span.Start);
            RhinoHost.PointsClose(new(1d, 2d + length / 2d, 4.2 + length * 0.4), pulled.Arch.Top, ModelGrid.Model.Absolute);
            Assert.Equal(arch.Ring, pulled.Arch.Ring);
            Assert.Equal(0.9, pulled.Pier, 1e-9);
        }, iter: 24);

    public static TheoryData<Key, double, double, IFaultReason> Stops
        => new() {
            { ArchParameters.Span.Key, 0.3, 0.299, ArchReason.SpanClosed },
            { ArchParameters.Stilt.Key, 0d, -0.01, ArchReason.FeetSunk },
            { ArchParameters.Ring.Key, 0d, -0.01, ArchReason.NoStones },
            { ArchParameters.Foot.Key, 0.25, 0.249, MasonryReason.FootBreaks },
            { ArchParameters.Depth.Key, -0.05, -0.049, ArchReason.DepthClosed },
            { ArchParameters.Joint.Key, double.Tau / 9d, 0.70, MasonryReason.JointsWide },
            { ArchParameters.Pier.Key, 0d, -0.001, ArchReason.PierUnmeasured },
            { ArchParameters.Tilt.Key, double.Pi, 3.15, ArchReason.FlatOnFloor },
            { ArchParameters.KeyWidth.Key, 0.5, 0.49, MasonryReason.KeystoneNarrow },
            { ArchParameters.KeyWidth.Key, 2d, 2.01, MasonryReason.KeystoneWide },
            { ArchParameters.KeyProjection.Key, 0d, -0.01, MasonryReason.KeystoneSunk },
            { ArchParts.Left.Value.Key, double.Pi / 3d, 1.05, ArchReason.JambLevel },
            { ArchParts.Right.Value.Key, double.Atan(-0.99), -0.8, ArchReason.JambsCross },
        };

    [Theory]
    [MemberData(nameof(Stops), DisableDiscoveryEnumeration = true)]
    public void AHandleStopsAtThePhysicalLimitThatTypingPastItNames(Key key, double limit, double beyond, IFaultReason reason) {
        ArchState state = InMetres(Springings.Semicircle with { Ring = new ArchRing(1d, 10d) { Count = 9, Keystone = true }, Row = new Arcade(2) });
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
        ArchState metres = InMetres(new Arch(shape, Springings.Span) {
            Ring = new ArchRing(0.75, 1d) { Taper = 1.5, Keystone = true }, Row = new Arcade(2),
        });
        ArchState millimetres = new(new Arch(shape, Springings.Span.Reaching(10_000d).ThrowIfFail()) {
            Ring = new ArchRing(750d, 1000d) { Taper = 1.5, Keystone = true }, Row = new Arcade(2),
        }, [], 0.001);
        Property<ArchState, double>[] offered = [ArchParameters.OrderDepth(0), .. ArchParts.All.OfType<PropertyHandle<ArchState, double>>()
            .Where(handle => handle.Offered(metres)).Select(static handle => handle.Member)];
        Assert.Contains(offered, static part => part.Key == ArchParameters.Rise.Key);
        Assert.Contains(offered, static part => part.Key == ArchParameters.Ramp.Key);
        Assert.Contains(offered, static part => part.Key == ArchParameters.Ring.Key);
        Assert.All(offered, part => {
            Scale scale = Assert.IsType<Domain<double>.Measured>(part.Domain(metres)).Scale;
            Seq<Detent> marks = Assert.IsType<Domain<double>.Measured>(part.Domain(millimetres)).Scale.Detents;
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
                Assert.Equal(expected.Stone.KeyWidth, changed.Stone.KeyWidth, 1e-8);
                Assert.Equal(expected.Stone.KeyProjection, changed.Stone.KeyProjection / 1000d, 1e-8);
            });
        });
    }

    [Fact]
    public void APointedRingOffersEachExtradosCornerAsAnEditableChoice() {
        Arch arch = new(ArchShape.First(ArchType.Lancet), Springings.Span) { Ring = new ArchRing(1d, 2d) };
        ArchState pointed = InMetres(arch);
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
        ArchState jack = InMetres(new Arch(ArchShape.First(ArchType.Flat), Springings.Span) { Ring = new ArchRing(1d, 2d) });
        Seq<PropertyHandle<ArchState>> offered = ArchParts.All.Filter(handle => handle.Offered(jack));
        Assert.DoesNotContain(offered, static handle => handle.Value.Key == ArchParameters.Foot.Key);
        Assert.Contains(offered, static handle => handle.Value.Key == ArchParameters.Slope.Key);
        Expect.FailedReason(ArchParameters.Slope.Written(jack, double.DegreesToRadians(44d)), MasonryReason.AbutmentFlat);
        Expect.FailedReason(ArchParameters.Slope.Written(jack, double.DegreesToRadians(86d)), MasonryReason.AbutmentSteep);
    }

    // --- [ECHO]

    [Fact]
    public void AnEchoNamesTheFirstChangeInTheOrderTheDesignReadsThem() {
        ArchState plain = InMetres(new Arch(ArchShape.First(ArchType.Semicircular), Springings.Span));
        ArchState before = plain.With(plain.Arch with { Ring = plain.Stone with { Joint = 0.01d } });
        ArchState jointed = before.With(before.Arch with { Ring = before.Stone with { Joint = 0.02d } });
        ArchState both = jointed.With(jointed.Arch with { Span = jointed.Arch.Span.Reaching(1.5d * jointed.Span).ThrowIfFail() });
        static string Named(Widget echo)
            => Assert.Single(echo.Parts.Bind(static part => part.Primitives).OfType<Primitive.Label>()).Readout.Written(new QuantityFormat(CultureInfo.InvariantCulture));
        Assert.StartsWith("Joint ", Named(ArchPreview.Echo(before, jointed)), StringComparison.Ordinal);
        Assert.StartsWith("Span ", Named(ArchPreview.Echo(before, both)), StringComparison.Ordinal);
        Assert.Empty(ArchPreview.Echo(before, before).Parts);
    }
}
