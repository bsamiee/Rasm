using Arches.Placement;
using Arches.Viewport.Drawing;
using Rasm.Masonry;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SettingOutTests {
    [Fact]
    public void ElevationsSeparateUnequalSpansAtTheModelTolerance() {
        Arch row = Springings.Semicircle.Rowed(new Arcade(2)).Bind(static pair => pair.Shifted(0, 0.001)).ThrowIfFail();
        Assert.Equal(2, Assert.Single(ArchDrawing.Elevations(row, 0.01)).Count);
        Assert.Equal(row.Stood, ArchDrawing.Elevations(row, 0.0001).Map(static elevation => elevation.Bay));
    }

    [Theory]
    [InlineData(1d, 9.99d, 1)]
    [InlineData(100d, 9.99d, 1)]
    [InlineData(1d, 10.01d, 0)]
    [InlineData(100d, 10.01d, 0)]
    public void ACompassCenterBeyondTenSpansIsOmittedFromTheCrownAndJointGuides(double span, double radius, int visible) {
        double rise = radius + double.Sqrt(radius * radius - 0.25d);
        ArchShape shape = ArchShape.First(ArchType.Horseshoe).Risen(rise);
        Arch arch = new(shape, ArchSpan.Validated(Point3d.Origin, new(span, 0d, 0d), Vector3d.ZAxis).ThrowIfFail()) {
            Ring = new ArchRing(span / 12d, span / 4d),
        };
        Assert.Equal(radius, shape.Profile.Arcs[0].Radius, 9);
        RingSection section = arch.Section.ToFin().ThrowIfFail();
        Assert.Equal(visible, section.JointCenters.DistinctBy(static guide => guide.At).Count());
        Assert.All(Seq(GuideDrawing.SettingOutOf(arch), GuideDrawing.Joints(arch)), drawing =>
            Assert.Equal(visible, drawing.Parts.Count(static part => part.Frame is PartFrame.Facing && part.Role == WidgetRole.Trace)));
    }
}
