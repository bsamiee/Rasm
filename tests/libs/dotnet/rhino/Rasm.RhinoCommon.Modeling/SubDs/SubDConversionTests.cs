using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SubDConversionTests {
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
}
