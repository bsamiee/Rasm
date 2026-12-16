using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using CsCheck;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Xunit;

namespace Arches.Tests;

public sealed class InterfaceTests {
    private static readonly ArchSpan s_span = ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail();

    public static TheoryData<string, double, double, string> Limits => new() {
        { nameof(ArchType.Segmental), 5d, 5.001, ArchReason.HalfCirclePassed.Message },
        { nameof(ArchType.Segmental), -5d, -5.001, ArchReason.HalfCirclePassed.Message },
        { nameof(ArchType.Segmental), 0.2, 0d, ArchReason.Sunk.Message },
        { nameof(ArchType.Segmental), -0.2, -0.199, ArchReason.Sunk.Message },
        { nameof(ArchType.Horseshoe), 5d, 4.999, ArchReason.HalfCircleMissed.Message },
        { nameof(ArchType.PointedHorseshoe), double.Sqrt(125d / 3d), 6.45, ArchReason.NothingReturns.Message },
        { nameof(ArchType.LobedHorseshoe), 5d, 4.999, ArchReason.LobeUnfooted.Message },
        { nameof(ArchType.Drop), 5d, 4.999, ArchReason.HalfCircleMissed.Message },
        { nameof(ArchType.ThreeCenteredOgee), 5d, 4.999, ArchReason.HaunchSinks.Message },
        { nameof(ArchType.FourCenteredOgee), 5d / double.TanPi(1d / 8d), 12.072, ArchReason.HaunchStraightens.Message },
        { nameof(ArchType.ReverseOgee), 0.4, 0.399, ArchReason.Sunk.Message },
        { nameof(ArchType.ReverseOgee), 5d, 5.001, ArchReason.HaunchFolds.Message },
        { nameof(ArchType.Depressed), 0.4, 0.399, ArchReason.Sunk.Message },
        { nameof(ArchType.PseudoElliptical), 1.4, 1.399, "Flatter and its five centers no longer meet" },
        { nameof(ArchType.PseudoElliptical), 5d, 5.001, ArchReason.HalfEllipse.Message },
        { nameof(ArchType.Tudor), 2.5, 2.499, ArchReason.CrownLevel.Message },
        { nameof(ArchType.Tudor), 10d * (double.Sqrt(4.25 - 2d * double.Sqrt(2d)) - double.Sqrt(0.5)), 4.853, ArchReason.PersianPassed.Message },
        { nameof(ArchType.Catenary), 0.5, 0.499, ArchReason.Sunk.Message },
        { nameof(ArchType.Parabolic), 0.5, 0.499, ArchReason.Sunk.Message },
        { nameof(ArchType.Elliptical), 0.5, 0.499, ArchReason.Sunk.Message },
        { nameof(ArchType.CamberedJack), 10d / 12d, 0.834, ArchReason.CamberPassed.Message },
    };

    [Theory]
    [MemberData(nameof(Limits))]
    public void TheCrownStopsAtTheLastConstructibleRiseAndTypingPastItExplainsWhy(string type, double limit, double past, string explanation) {
        ArchState state = new(new Arch(ArchShape.First(ArchType.Get(type)), s_span), [], 1d);
        Arch reached = ArchParts.Rise.Written(state, limit).ThrowIfFail().Arch;
        Assert.Equal(limit, reached.Rise, 1e-9);
        Assert.Equal(double.Abs(limit), reached.Shape.Profile.Rise * s_span.Length, 1e-8);
        Fault<ArchReason> failure = ArchParts.Rise.Written(state, past).RequireFailure().Single<Fault<ArchReason>>();
        Assert.Equal(explanation, failure.Reason.ToFin().ThrowIfFail().Message);
        (double stop, Option<Error> refused) = ArchParts.Rise.Domain(state).Nearest(past);
        Assert.Equal(limit, stop, 1e-9);
        Assert.Equal(failure.Reason, refused.ToFin().ThrowIfFail().Single<Fault<ArchReason>>().Reason);
    }

    [Fact]
    public void NamingALancetForbidsADropRiseThatTheFreeCrownCanReach() {
        Placing stage = ArchPlacement.Type.Written(Placing.First(ArchFamily.Gothic), ArchType.Lancet).ThrowIfFail() with {
            Plane = ArchPlane.CPlane, Ground = Some(new ArchGround(Point3d.Origin, Plane.WorldXY, -Vector3d.ZAxis)),
        };
        ArchState across = ArchParts.Span.Written(stage.Begun.ThrowIfFail(), 10d).ThrowIfFail();
        ArchState named = stage.Reached(across).Rising.ToFin().ThrowIfFail();
        double fifth = double.Sqrt(55d);
        _ = ArchParts.Rise.Written(named, fifth).RequireFailure();
        Assert.Equal(5d * double.Sqrt(3d), ArchParts.Rise.Domain(named).Nearest(fifth).At, 1e-9);
        Arch free = ArchParts.Rise.Written(named with { Draft = None }, fifth).ThrowIfFail().Arch;
        Assert.Equal(ArchType.Drop, free.Shape.Type);
        Assert.Equal(8d, free.Shape.Profile.Arcs[0].Circle.Radius * free.Length, 1e-9);
    }

    [Fact]
    public void AFixedBasketHandleChangesSpanAboutItsMiddleWhenTheCrownCrossesTheFloor()
        => Gen.Int[1, 100].Sample(static rise => {
            ArchState state = new(new Arch(ArchShape.First(ArchType.BasketHandle), s_span), [], 1d);
            Arch moved = ArchParts.Rise.Written(state, -rise).ThrowIfFail().Arch;
            Assert.Equal(0d, moved.Span.Start.X + moved.Span.End.X, 1e-9);
            Assert.Equal(4d * rise / (3d - double.Sqrt(3d)), moved.Length, 1e-9);
            Assert.InRange(moved.Top.DistanceTo(new(0d, -rise, 0d)), 0d, 1e-9);
        }, iter: 32);

    [Fact]
    public void RemovingTheKeyRestoresEqualVoussoirsAndAllowsAnEvenCount() {
        ArchState plain = new(new Arch(ArchShape.First(ArchType.Semicircular), s_span) { Ring = new ArchRing(1d, 2d) { Count = 4 } }, [], 1d);
        ArchState keyed = ArchParts.Keystone.Written(plain, value: true).ThrowIfFail();
        Assert.Equal(5, keyed.Stone.Count);
        RingSection section = keyed.Arch.Section.ToFin().ThrowIfFail();
        Assert.Equal(6.25, section.Outer(1d, section.Raised(2)).Imaginary * keyed.Span, 1e-9);
        ArchState removed = ArchParts.Keystone.Written(keyed, value: false).ThrowIfFail();
        Assert.False(removed.Stone.Keystone);
        Assert.All(removed.Arch.Section.ToFin().ThrowIfFail().Stones, static stone => Assert.Equal(0.4, stone.To - stone.From, 1e-9));
        ArchState even = ArchParts.Count.Written(removed, 4).ThrowIfFail();
        Assert.Equal((4, 1d, 2d), (even.Stone.Count, even.Ring, even.Depth));
    }

    [Fact]
    public void AKeyCannotRoundTheLastAvailableStoneUpPastTheJointLimit() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.Flat), s_span) { Ring = new ArchRing(1d, 2d) { Count = 7, Joint = 0.5, Keystone = true } }, [], 1d);
        Expect.FailedReason(ArchParts.Count.Written(state, 8), ArchReason.StonesThin);
        Expect.FailedReason(ArchParts.Count.Written(state, 1), ArchReason.KeystoneAlone);
    }

    [Fact]
    public void AKeelRefusesAnOffsetThatWouldEraseItsHollowQuarterCircle() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.Keel), s_span) { Ring = new ArchRing(1d, 2d) }, [], 1d);
        Expect.FailedReason(ArchParts.Ring.Written(state, 2.5), ArchReason.HollowPassed);
        Expect.FailedReason(ArchParts.Foot.Written(state, 2.5), ArchReason.HollowPassed);
    }

    [Fact]
    public void MatchingANeighborsCrownAccountsForBothFloorLevelsAndBothStilts() {
        Arch neighbor = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Validated(new(1d, 2d, 3d), new(5d, 2d, 3d), -Vector3d.YAxis).ThrowIfFail()) { Stilt = 0.75 };
        Arch arch = new(ArchShape.First(ArchType.Parabolic), ArchSpan.Validated(new(0d, 0d, 1d), new(7d, 0d, 1d), -Vector3d.YAxis).ThrowIfFail()) { Stilt = 1.5 };
        ArchState state = new(arch, [neighbor], 1d);
        Scale scale = Assert.IsType<Domain<double>.Measured>(ArchParts.Rise.Domain(state)).Scale;
        Landmark place = Assert.Single(scale.Landmarks, static mark => mark.Of.IsSome);
        Assert.Equal(5.75, ArchParts.Rise.Written(state, place.At).ThrowIfFail().Arch.Top.Z, 1e-9);
    }
}
