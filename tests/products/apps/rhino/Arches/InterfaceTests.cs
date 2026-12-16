using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rhino;
using Xunit;

namespace Arches.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class InterfaceTests {

    // --- [PARTS]

    [Fact]
    public void CrownAndLobePartsShowOnlyWhenThereIsAChoice()
        => Assert.All(Seq<(ArchType Type, bool Crown, bool Lobes)>(
            (ArchType.Semicircular, false, false),
            (ArchType.Trefoil, true, false),
            (ArchType.Multifoil, true, true)),
            static row => {
                ArchState state = State(row.Type, None);
                Assert.Equal(row.Crown, Offered(state, nameof(ArchState.Crown)));
                Assert.Equal(row.Lobes, Offered(state, nameof(ArchState.Lobes)));
                Assert.False(Offered(state, nameof(ArchRing.Foot)));
            });

    [Theory]
    [InlineData(false, 1d)]
    [InlineData(true, 2d)]
    public void StoneCountStepAndKeystonePartTrackWhetherTheRingIsKeyed(bool keyed, double step) {
        ArchState state = State(ArchType.Semicircular, new ArchRing(1d, 2d) { Count = 5, Keystone = keyed });
        Domain<int>.Measured count = Assert.IsType<Domain<int>.Measured>(ArchParts.Count.Domain(state));
        Assert.Equal(step, count.Scale.Step);
        Assert.Equal(keyed, Offered(state, nameof(ArchRing.KeyWidth)));
    }

    // --- [EDITS]

    [Fact]
    public void KeystoneWritesMakeTheStoneCountOddAndPreserveRingAndDepth() {
        ArchState keyed = ArchParts.Keystone.Written(State(ArchType.Semicircular, new ArchRing(1d, 2d) { Count = 4 }), value: true).ThrowIfFail();
        Assert.Equal(5, keyed.Stone.Count);
        Assert.Equal((1d, 2d), (keyed.Ring, keyed.Depth));
        Assert.False(ArchParts.Keystone.Written(keyed, value: false).ThrowIfFail().Stone.Keystone);
    }

    // --- [PLACING]

    [Theory]
    [InlineData(false, false, 2d, 4d, 6d, 1d)]
    [InlineData(false, true, 2d, 4d, 6d, -1d)]
    [InlineData(true, false, -2d, 8d, 6d, 1d)]
    [InlineData(true, true, -2d, 8d, 6d, -1d)]
    public void SpansStandOnThePickedStartOrAroundThePickedMiddleAndFlipTurnsThemOver(bool bothSides, bool flip, double start, double span, double end, double side) {
        Placing stage = Placing.First(ArchFamily.Circular) with {
            BothSides = bothSides, Flip = flip, Plane = ArchPlane.CPlane, Ground = Some(new ArchGround(new(2d, 3d, 4d), Plane.WorldXY, -Vector3d.ZAxis)),
        };
        Arch arch = (bothSides ? ArchParts.BothFeet : ArchParts.Span).Written(stage.Begun.ThrowIfFail(), span).ThrowIfFail().Arch;
        Assert.Equal(new Point3d(start, 3d, 4d), arch.Span.Start);
        Assert.Equal(new Point3d(end, 3d, 4d), arch.Span.End);
        Assert.Equal(Vector3d.ZAxis, arch.Span.Normal);
        Assert.Equal(side * span / 2d, arch.Rise, RhinoMath.ZeroTolerance);
    }

    // --- [FIXTURES]

    private static bool Offered(ArchState state, string name)
        => ArchParts.All.Exists(part => part.Offered(state) && part.Value.Key switch {
            Key.Named { Name: var held } => string.Equals(held, name, StringComparison.Ordinal),
            Key.Path { Segments: [.., Key.Named { Name: var held }] } => string.Equals(held, name, StringComparison.Ordinal),
            Key.Path or Key.Ordinal or Key.Handle => false,
        });

    private static ArchState State(ArchType type, Option<ArchRing> ring)
        => new(new Arch(ArchShape.First(type), ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail()) { Ring = ring }, [], 1d);
}
