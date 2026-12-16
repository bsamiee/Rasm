using CsCheck;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

public sealed class LightRigTests {
    [Fact]
    public void ChangingModelUnitsPreservesPhysicalLightPositionAndInverseSquareCompensation()
        => ModelGrid.Size.Select(Gen.Int[-4, 4]).Sample(static (meters, stops) => {
            UnitsNet.Angle zero = UnitsNet.Angle.FromDegrees(0);
            RigLight lamp = new("Key", "Lamp", new RigEmitter.PointLight(), zero, zero, 2, UnitsNet.Angle.FromDegrees(90),
                stops, System.Drawing.Color.White, Vector3d.ZAxis);
            RigTarget.Fixed target = new(Point3d.Origin, meters);
            LightRig rig = new(KeyName.Validated("Studio").ThrowIfFail(), target, new RigBasis.World(), 1, zero, zero, [lamp]);
            LightSpec metric = Assert.Single(rig.Placed(target, Plane.WorldXY, 1)).Spec;
            LightSpec scaled = Assert.Single(rig.Placed(target with { Radius = meters * 1000 }, Plane.WorldXY, 0.001)).Spec;
            LightShape.PointLight source = Assert.IsType<LightShape.PointLight>(metric.Shape);
            LightShape.PointLight copy = Assert.IsType<LightShape.PointLight>(scaled.Shape);

            RhinoHost.PointsClose(new Point3d(0, 0, 2 * meters), source.Location, RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(source.Location, Transform.Scale(Point3d.Origin, 0.001) * copy.Location, RhinoMath.SqrtEpsilon);
            Assert.Equal(2 * meters, copy.Radius / 1000, RhinoMath.SqrtEpsilon);
            Assert.Equal(Math.ScaleB(1d, stops), metric.Intensity / source.Location.DistanceToSquared(target.Focus), RhinoMath.SqrtEpsilon);
            Assert.Equal(metric.Intensity, scaled.Intensity, metric.Intensity * RhinoMath.SqrtEpsilon);
        });

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task PruningOneOwnersRigLeavesOtherOwnersLightsInTheSameSlotAlone() {
        KeyName first = KeyName.Validated("Studio").ThrowIfFail();
        KeyName other = KeyName.Validated("Survey").ThrowIfFail();
        LightSpec lamp = new(Some("Key"), true, new LightShape.PointLight(new Point3d(2, 3, 5), 1), System.Drawing.Color.White,
            1, None, 1, Vector3d.XAxis);
        await RhinoHost.RunAsync(RhinoHost.Native(RhinoHost.Headless(doc =>
            from added in Lights.Reconcile(doc, first, [("Key", lamp)])
            let original = Assert.Single(doc.Lights, static light => !light.IsDeleted).Id
            from placed in Lights.Reconcile(doc, other, [("Key", lamp)])
            let separate = Assert.Single(doc.Lights, light => !light.IsDeleted && light.Id != original).Id
            from cleared in Lights.Reconcile(doc, first, [])
            from observed in IO.lift(() => {
                Assert.Equal(original, Assert.Single(cleared.Changes.Removed).Id);
                Assert.Equal(separate, Assert.Single(doc.Lights, static light => !light.IsDeleted).Id);
            })
            select unit)));
    }
}
