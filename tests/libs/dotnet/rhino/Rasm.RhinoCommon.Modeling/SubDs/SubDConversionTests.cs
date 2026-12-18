using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SubDConversionTests {

    // --- [MESH_CONVERSION]

    [Fact]
    public async Task AConversionReportsTheNonMeshBeforeAcquiringMeshOptions() {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
        using LineCurve line = new(Point3d.Origin, new Point3d(1, 2, 3));
        SubDConversion.OfMeshes conversion = new() {
            Settings = Some<Func<SubDCreationOptions>>(static () => throw new InvalidOperationException(nameof(SubDCreationOptions))),
        };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(conversion.Run(ModelGrid.Model, [mesh, line]), RhinoReason.Mismatched);
        Assert.Equal(Some(1), fault.Index);
    }

    // --- [SURFACE_CONVERSION]

    [Fact]
    public async Task AConversionRequiresAnExplicitSurfaceMethod() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1));
        SubDConversion.OfSurfaces conversion = new() { Method = SubDFromSurfaceMethods.Unset };
        _ = await Expect.FailReasonAsync(conversion.Run(ModelGrid.Model, [surface]), RhinoReason.Invalid);
    }

    [Fact]
    public Task AConversionReportsUnrecognizedSurfaceMethodsAsUnsupported()
        => Gen.Byte.Select(static value => (SubDFromSurfaceMethods)value)
            .Where(static method => !Enum.IsDefined(method))
            .SampleAsync(static async method => {
                using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1));
                SubDConversion.OfSurfaces conversion = new() { Method = method };
                _ = await Expect.FailReasonAsync(conversion.Run(ModelGrid.Model, [surface]), RhinoReason.Unsupported);
            }, iter: 12, threads: 1);

#if !WINDOWS

    // --- [LIMIT_PATCHES]

    [Fact]
    public Task EachLimitPatchKeepsThePersistentIdOfTheFaceInItsPlane()
        => Gen.Int[2, 16].SampleAsync(static async height => {
            using Mesh mesh = new();
            mesh.Vertices.AddVertices([new Point3d(0, 0, 0), new Point3d(5, 0, 0), new Point3d(5, 3, 0), new Point3d(0, 3, 0),
                new Point3d(0, 0, height), new Point3d(5, 0, height), new Point3d(5, 3, height), new Point3d(0, 3, height)]);
            mesh.Faces.AddFace(3, 2, 1, 0);
            mesh.Faces.AddFace(4, 5, 6, 7);
            using SubD? builtCaps = SubD.CreateFromMesh(mesh);
            SubD caps = Assert.IsType<SubD>(builtCaps);
            LimitPatches conversion = new(SubD.NurbsSurfaceType.Large);
            using LimitShapes patches = await RhinoHost.RunAsync(RhinoHost.Bound(conversion.Run(ModelGrid.Model, caps)));
            Assert.Equal(caps.Faces.Select(static face => face.Id).Order(), patches.At.Select(static address => address.Face).Order());
            Assert.Equal(patches.At.Count, patches.Values.Count);
            Assert.All(patches.Values, (patch, index) => {
                uint owner = patches.At[index].Face;
                double elevation = caps.Faces.Find(owner).ControlNetCenterPoint.Z;
                BoundingBox bounds = patch.GetBoundingBox(accurate: true);
                Assert.Equal(elevation, bounds.Min.Z, ModelGrid.Model.Absolute);
                Assert.Equal(elevation, bounds.Max.Z, ModelGrid.Model.Absolute);
            });
        }, iter: 12, threads: 1);
#endif
}
