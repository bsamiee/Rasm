using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FaceFilletTests {

    // --- [EDGE_FILLETS]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AnEdgeFilletRefusesUnknownBlendOrRailModes(bool invalidBlend) {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep() ?? throw NotNullException.ForNullValue();
        EdgeFillet fillet = new(Map<int, Law>((box.Edges[0].EdgeIndex, new Law.Constant(1d)))) {
            Blend = invalidBlend ? (BlendType)int.MaxValue : BlendType.Fillet,
            Rail = invalidBlend ? RailType.RollingBall : (RailType)int.MaxValue,
        };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(fillet.Run(ModelGrid.Model, box), RhinoReason.Unsupported);
        Assert.Equal(invalidBlend ? fillet.Blend : fillet.Rail, fault.Subject);
    }

    [Fact]
    public Task ChamferingOneBoxEdgeRemovesATriangularPrism()
        => Gen.Int[10, 20].Select(Gen.Int[2, 4]).SampleAsync(static async (height, setback) => {
            using Brep box = new BoundingBox(0, 0, 0, 30, 20, height).ToBrep() ?? throw NotNullException.ForNullValue();
            BrepEdge vertical = Assert.Single(box.Edges, static edge => edge.PointAtStart.X is 0d && edge.PointAtEnd.X is 0d
                && edge.PointAtStart.Y is 0d && edge.PointAtEnd.Y is 0d);
            EdgeFillet chamfer = new(Map<int, Law>((vertical.EdgeIndex, new Law.Constant(setback)))) {
                Blend = BlendType.Chamfer,
                Rail = RailType.DistanceFromEdge,
            };
            using Brep cut = await RhinoHost.RunAsync(chamfer.Run(ModelGrid.Model, box).Bind(static made => made.Only));
            double volume = 30d * 20d * height;
            double removed = 0.5d * setback * setback * height;
            Assert.True(cut.IsSolid);
            double cutArea = setback * (double.Sqrt(2d) * height + setback);
            Assert.Equal(volume - removed, cut.GetVolume(), cutArea * ModelGrid.Model.Absolute);
            Assert.Equal(volume, box.GetVolume(), box.GetArea() * ModelGrid.Model.Absolute);
        }, iter: 12);

    // --- [FACE_FILLETS]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AChainedRoundFilletRefusesAnOptionItCannotApply(bool extend) {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep() ?? throw NotNullException.ForNullValue();
        BrepFace first = box.Faces[0];
        BrepFace second = box.Faces[1];
        FilletContact.Faces contact = new(
            (first, new Point2d(first.Domain(0).Mid, first.Domain(1).Mid)),
            (second, new Point2d(second.Domain(0).Mid, second.Domain(1).Mid)), 1d) {
            AllowExtend = extend,
            SecondRadius = extend ? None : Some(2d),
        };
        FaceFillet fillet = new(new FilletSection.Rational()) { TangentChain = true };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(fillet.Run(ModelGrid.Model, contact), RhinoReason.Unsupported);
        Assert.Equal((contact, fillet.Section), Assert.IsType<(FilletContact.Faces, FilletSection)>(fault.Subject));
    }
}
