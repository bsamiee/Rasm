using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Rhino.UI;
using Xunit;

namespace Arches.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class HandlesTests {

    // --- [DECLARATIONS]

    [Fact]
    public void CrownAndLobeControlsAreDeclaredOnlyWhenThereIsAChoice()
        => Assert.All(Seq<(Arch Arch, bool Crown, bool Lobes)>(
            (Arch.Semicircular, false, false),
            (Arch.Trefoil, true, false),
            (Arch.Multifoil, true, true)),
            static row => {
                ArchState state = State(row.Arch, ArchForm.Profile, keyed: false);
                Seq<DeclaredProperty<ArchState>> controls = Declared(state);
                Assert.Equal(row.Crown, controls.Exists(static property => property.Caption.Equals(nameof(ArchChoice.Crown), StringComparison.Ordinal)));
                Assert.Equal(row.Lobes, controls.Exists(static property => property.Caption.Equals(nameof(ArchChoice.Lobes), StringComparison.Ordinal)));
                Assert.DoesNotContain(controls, static property => property.Caption.Equals(nameof(ArchBody.Ring), StringComparison.Ordinal));
            });

    [Theory]
    [InlineData(false, 1d)]
    [InlineData(true, 2d)]
    public void StoneCountStepAndKeystoneControlsTrackWhetherTheBodyIsKeyed(bool keyed, double step) {
        Seq<DeclaredProperty<ArchState>> controls = Declared(State(Arch.Semicircular, ArchForm.Body, keyed));
        DeclaredProperty<ArchState> count = controls.Single(static property => property.Caption.Equals(nameof(ArchBody.Voussoirs), StringComparison.Ordinal));
        Assert.Equal(Some(step), Assert.Single(count.Measure.Components).Range.Step);
        Assert.Equal(keyed, controls.Exists(static property => property.Caption.Equals(nameof(Keystone.Width), StringComparison.Ordinal)));
        Assert.Equal(keyed, controls.Exists(static property => property.Caption.Equals(nameof(Keystone.Projection), StringComparison.Ordinal)));
    }

    // --- [EDITS]

    [Fact]
    public void BodyRingEditRefusesAThicknessThatErasesAConcaveSoffit() {
        ArchState state = State(Arch.Tented, ArchForm.Body, keyed: false);
        DeclaredProperty<ArchState> ring = Declared(state).Single(static property => property.Caption.Equals(nameof(ArchBody.Ring), StringComparison.Ordinal));
        Assert.Equal(ArchReason.RingThick, ring.With(0, 5d)(state).RequireFailure().Single<Fault<ArchReason>>().Reason);
        Assert.Equal(1.5, ring.With(0, 1.5)(state).ThrowIfFail().Body.Ring);
    }

    [Fact]
    public void ProfileEditMayRetainAnUnfittableRingButSwitchingToBodyMustRefuseIt() {
        ArchState state = State(Arch.Tented, ArchForm.Profile, keyed: false) with { Body = ArchBody.Validated(5d, 2d, 5, None).ThrowIfFail() };
        Seq<DeclaredProperty<ArchState>> controls = Declared(state);
        DeclaredProperty<ArchState> form = controls.Single(static property => property.Caption.Equals(nameof(ArchState.Form), StringComparison.Ordinal));
        int bodyChoice = ArchForm.Items.TakeWhile(static item => item != ArchForm.Body).Count();
        Assert.Equal(ArchReason.RingThick, form.With(0, bodyChoice)(state).RequireFailure().Single<Fault<ArchReason>>().Reason);
        DeclaredProperty<ArchState> type = controls.Single(static property => property.Caption.Equals(nameof(ArchChoice.Type), StringComparison.Ordinal));
        int keelChoice = Arch.Items.TakeWhile(static item => item != Arch.Keel).Count();
        ArchState changed = type.With(0, keelChoice)(state).ThrowIfFail();
        Assert.Equal(Arch.Keel, changed.Choice.Type);
        Assert.Equal(5d, changed.Body.Ring);
        Assert.Equal(ArchForm.Profile, changed.Form);
    }

    [Fact]
    public void KeystoneToggleCoercesStoneCountToOddAndPreservesRingAndDepth() {
        ArchState state = State(Arch.Semicircular, ArchForm.Body, keyed: false) with { Body = ArchBody.Validated(1d, -2d, 4, None).ThrowIfFail() };
        DeclaredProperty<ArchState> toggle = Declared(state).Single(static property => property.Caption.Equals(nameof(Keystone), StringComparison.Ordinal));
        ArchState keyed = toggle.With(0, 1d)(state).ThrowIfFail();
        Assert.Equal(5, keyed.Body.Voussoirs);
        Assert.Equal((1d, -2d), (keyed.Body.Ring, keyed.Body.Depth));
        Keystone key = keyed.Body.Keystone.IfNone(static () => throw new InvalidOperationException("Keystone toggle did not create one"));
        Assert.Equal((1d, 0d), (key.Width, key.Projection));
        Assert.True(toggle.With(0, 0d)(keyed).ThrowIfFail().Body.Keystone.IsNone);
    }

    // --- [PICKING]

    [Theory]
    [InlineData(false, false, 2d, 6d, 1d)]
    [InlineData(false, true, 2d, 6d, -1d)]
    [InlineData(true, false, -2d, 6d, 1d)]
    [InlineData(true, true, -2d, 6d, -1d)]
    public void BaselineUsesThePickedStartOrMirroredMidpointAndFlipReversesTheNormal(bool bothSides, bool flip, double start, double end, double normal) {
        ArchStage.Ending stage = new(ArchChoice.First(Arch.Semicircular), bothSides, new(2d, 3d, 4d), Vector3d.ZAxis, flip);
        ArchState state = stage.Spanned(new(6d, 3d, 4d)).ThrowIfFail();
        Assert.Equal(new Point3d(start, 3d, 4d), state.Span.Start);
        Assert.Equal(new Point3d(end, 3d, 4d), state.Span.End);
        Assert.Equal(new Vector3d(0d, 0d, normal), state.Span.Normal);
        Assert.Equal((end - start) / 2d, state.Rise, RhinoMath.ZeroTolerance);
    }

    // --- [FIXTURES]

    private static Seq<DeclaredProperty<ArchState>> Declared(ArchState state)
        => Hosts.Declare(state, UnitsAndTolerances.Validated(LengthUnit.Meters, Tolerances.Validated(0.001, 0.01, double.DegreesToRadians(1d)).ThrowIfFail(), DistanceDisplayMode.Decimal, 3).ThrowIfFail(), ArchHandles.Of);

    private static ArchState State(Arch type, ArchForm form, bool keyed)
        => new(ArchChoice.First(type), ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail(), 5d, form,
            ArchBody.Validated(1d, 2d, 5, keyed ? Some(Keystone.Validated(1d, 0d).ThrowIfFail()) : None).ThrowIfFail());
}
