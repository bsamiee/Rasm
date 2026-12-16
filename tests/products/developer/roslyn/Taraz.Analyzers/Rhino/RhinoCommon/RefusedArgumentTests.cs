extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RefusedArgumentTests : CSharpAnalyzerVerifier<RefusedArgumentRule> {
    private const string Contracts = "M:Rhino.Geometry.Mesh.ComputeCurvatureApproximation(System.Int32,System.Double[]@);type;<1|>4;knows the curvature types 1 to 4 alone";

    [Fact]
    public Task ReportsAnArgumentItsContractRefuses() => VerifyAsync(
        new() {
            TestCode = """
            using Rhino.Geometry;

            internal static class Curvatures {
                internal static bool Gaussian(Mesh mesh) => mesh.ComputeCurvatureApproximation({|#0:0|}, out double[] _);
            }
            """,
            TestState = { AdditionalFiles = { ("/Arguments.Fixture.txt", Contracts) } },
        },
        Diagnostic().WithLocation(0).WithArguments("Mesh.ComputeCurvatureApproximation", "0", "type", "knows the curvature types 1 to 4 alone"));

    [Fact]
    public Task KeepsAnArgumentInsideItsContract() => VerifyAsync(
        new() {
            TestCode = """
            using Rhino.Geometry;

            internal static class Curvatures {
                internal static bool Gaussian(Mesh mesh) => mesh.ComputeCurvatureApproximation(1, out double[] _);
            }
            """,
            TestState = { AdditionalFiles = { ("/Arguments.Fixture.txt", Contracts) } },
        });
}
