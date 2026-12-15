using Arches.Interaction;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rhino;
using Xunit;

namespace Arches.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class InterfaceTests {

    // --- [ROWS]

    [Fact]
    public void CrownAndLobeRowsShowOnlyWhenThereIsAChoice()
        => Assert.All(Seq<(ArchType Type, bool Crown, bool Lobes)>(
            (ArchType.Semicircular, false, false),
            (ArchType.Trefoil, true, false),
            (ArchType.Multifoil, true, true)),
            static row => {
                Arch arch = State(row.Type, ArchForm.Profile, keyed: false);
                Assert.Equal(row.Crown, Shown(arch, nameof(ArchShape.Crown)));
                Assert.Equal(row.Lobes, Shown(arch, nameof(ArchShape.Lobes)));
                Assert.False(Shown(arch, nameof(ArchBody.Ring)));
            });

    [Theory]
    [InlineData(false, 1d)]
    [InlineData(true, 2d)]
    public void StoneCountStepAndKeystoneRowsTrackWhetherTheBodyIsKeyed(bool keyed, double step) {
        Arch arch = State(ArchType.Semicircular, ArchForm.Body, keyed);
        Domain<int>.Measured count = Assert.IsType<Domain<int>.Measured>(Property.Of(static (Arch held) => held.Body.Voussoirs).Domain(arch));
        Assert.Equal(step, count.Scale.Step);
        Assert.Equal(keyed, Shown(arch, nameof(Keystone.Width)));
        Assert.Equal(keyed, Shown(arch, nameof(Keystone.Projection)));
    }

    // --- [EDITS]

    [Fact]
    public void KeystoneWritesCoerceStoneCountToOddAndPreserveRingAndDepth() {
        Arch arch = State(ArchType.Semicircular, ArchForm.Body, keyed: false) with { Body = ArchBody.Validated(1d, -2d, 4, None).ThrowIfFail() };
        Property<Arch, Option<Keystone>> keystone = Property.Of(static (Arch held) => held.Body.Keystone);
        Arch keyed = keystone.Write.ToFin(Fault.Of(ArchReason.KeystoneOutside, keystone.Key)).Bind(write => write(arch, Keystone.Default)).ThrowIfFail();
        Assert.Equal(5, keyed.Body.Voussoirs);
        Assert.Equal((1d, -2d), (keyed.Body.Ring, keyed.Body.Depth));
        Keystone key = keyed.Body.Keystone.IfNone(static () => throw new InvalidOperationException("Keystone write did not create one"));
        Assert.Equal((1d, 0d), (key.Width, key.Projection));
        Assert.True(keystone.Write.ToFin(Fault.Of(ArchReason.KeystoneOutside, keystone.Key)).Bind(write => write(keyed, None)).ThrowIfFail().Body.Keystone.IsNone);
    }

    // --- [PLACING]

    [Theory]
    [InlineData(false, false, 2d, 6d, 1d)]
    [InlineData(false, true, 2d, 6d, -1d)]
    [InlineData(true, false, -2d, 6d, 1d)]
    [InlineData(true, true, -2d, 6d, -1d)]
    public void BaselineUsesThePickedStartOrMirroredMidpointAndFlipReversesTheNormal(bool bothSides, bool flip, double start, double end, double normal) {
        Placing stage = new(ArchShape.First(ArchType.Semicircular), new ArchProportions()) { BothSides = bothSides, Flip = flip, From = (new Point3d(2d, 3d, 4d), Vector3d.ZAxis) };
        Arch arch = stage.Spanned(new(6d, 3d, 4d)).ThrowIfFail();
        Assert.Equal(new Point3d(start, 3d, 4d), arch.Span.Start);
        Assert.Equal(new Point3d(end, 3d, 4d), arch.Span.End);
        Assert.Equal(new Vector3d(0d, 0d, normal), arch.Span.Normal);
        Assert.Equal((end - start) / 2d, arch.Rise, RhinoMath.ZeroTolerance);
    }

    // --- [FIXTURES]

    private static bool Shown(Arch arch, string name)
        => ArchInterface.Definition.Tools.Bind(static tool => tool.Groups).Exists(group => group.Shown(arch) && group.Rows.Exists(row => row switch {
            Field<Arch> field => string.Equals(field.Property.Name, name, StringComparison.Ordinal) && row.Shown(arch),
            Command<Arch> or Display<Arch> or Group<Arch> => false,
        }));

    private static Arch State(ArchType type, ArchForm form, bool keyed)
        => new(ArchShape.First(type), ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail(), 5d, form,
            ArchBody.Validated(1d, 2d, 5, keyed ? Some(Keystone.Validated(1d, 0d).ThrowIfFail()) : None).ThrowIfFail());
}
