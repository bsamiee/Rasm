using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Objects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LightsTests {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task PruningOneOwnersRigLeavesOtherOwnersLightsInTheSameSlotAlone() {
        KeyName first = KeyName.Validated("Studio").ThrowIfFail();
        KeyName other = KeyName.Validated("Survey").ThrowIfFail();
        LightSpec lamp = new(Some("Key"), Enabled: true, new LightShape.PointLight(new Point3d(2, 3, 5), 1), System.Drawing.Color.White,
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
