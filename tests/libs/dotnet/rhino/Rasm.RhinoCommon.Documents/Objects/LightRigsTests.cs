using CsCheck;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [OPERATIONS] -----------------------------------------------------------------------

public sealed class LightRigsTests {
    [Fact]
    public void ChangingModelUnitsPreservesPhysicalLightPositionAndInverseSquareCompensation()
        => ModelGrid.Size.Select(Gen.Int[-4, 4], Gen.OneOf(0.001d, 0.0254d, 0.3048d, 1d, 1000d)).Sample(static (meters, stops, metersPerUnit) => {
            UnitsNet.Angle zero = UnitsNet.Angle.FromDegrees(0);
            RigLight lamp = new("Key", "Lamp", new RigEmitter.PointLight(), zero, zero, 2, UnitsNet.Angle.FromDegrees(90),
                stops, System.Drawing.Color.White, Vector3d.ZAxis);
            RigTarget.Fixed target = new(Point3d.Origin, meters / metersPerUnit);
            LightRig rig = new(KeyName.Validated("Studio").ThrowIfFail(), target, new RigBasis.World(), 1, zero, zero, [lamp]);
            LightSpec scaled = Assert.Single(rig.Placed(target, Plane.WorldXY, metersPerUnit)).Spec;
            LightShape.PointLight source = Assert.IsType<LightShape.PointLight>(scaled.Shape);

            double distance = 2d * meters;
            RhinoHost.PointsClose(new Point3d(0d, 0d, distance), Transform.Scale(Point3d.Origin, metersPerUnit) * source.Location, RhinoMath.SqrtEpsilon);
            Assert.Equal(distance, source.Radius * metersPerUnit, RhinoMath.SqrtEpsilon);
            Assert.Equal(Math.ScaleB(1d, stops), scaled.Intensity / (distance * distance), RhinoMath.SqrtEpsilon);
        });
}
