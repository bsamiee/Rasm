using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FaceFilletTests {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AChainedRoundFilletRefusesAnOptionItCannotApply(bool extend) {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        Assert.NotNull(box);
        BrepFace first = box.Faces[0];
        BrepFace second = box.Faces[1];
        FilletContact.Faces contact = new(
            (first, new Point2d(first.Domain(0).Mid, first.Domain(1).Mid)),
            (second, new Point2d(second.Domain(0).Mid, second.Domain(1).Mid)), 1d) {
            AllowExtend = extend,
            SecondRadius = extend ? None : Some(2d),
        };
        FaceFillet fillet = new(FilletProfile.Arc) { TangentChain = true };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(fillet.Run(ModelGrid.Model, contact), RhinoReason.Unsupported);
        Assert.Equal((contact, fillet.Section), Assert.IsType<(FilletContact.Faces, FilletSection)>(fault.Subject));
    }
}
