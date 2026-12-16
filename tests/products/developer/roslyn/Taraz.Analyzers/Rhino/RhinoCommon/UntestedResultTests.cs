extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UntestedResultTests : CSharpAnalyzerVerifier<UntestedResultRule> {
    [Fact]
    public Task ReportsANullOnFailureResultDereferencedWithNoTest()
        => VerifyAnalyzerAsync("""
        using Rhino.Geometry;

        internal static class Results {
            internal static int Direct(Brep[] solids, double tolerance) => {|#0:Brep.CreateBooleanUnion(solids, tolerance).Length|};

            internal static Brep Indexed(Brep[] solids, double tolerance) {
                Brep[] union = Brep.CreateBooleanUnion(solids, tolerance);
                return {|#1:union[0]|};
            }

            internal static int Partial(Curve curve, int count, bool check) {
                double[] parameters = curve.DivideByCount(count, true);
                if (check && parameters is null) return 0;
                return {|#2:parameters.Length|};
            }

            internal static Curve Joined(Curve[] pieces, double tolerance) => {|#3:Curve.JoinCurves(pieces, tolerance)[0]|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Brep.CreateBooleanUnion", "Brep.CreateBooleanUnion(solids, tolerance).Length", "null"),
        Diagnostic().WithLocation(1).WithArguments("Brep.CreateBooleanUnion", "union[0]", "null"),
        Diagnostic().WithLocation(2).WithArguments("Curve.DivideByCount", "parameters.Length", "null"),
        Diagnostic().WithLocation(3).WithArguments("Curve.JoinCurves", "Curve.JoinCurves(pieces, tolerance)[0]", "an empty array"));

    [Fact]
    public Task KeepsAResultTestedMatchedLiftedOrPassedOn()
        => VerifyAnalyzerAsync("""
        using LanguageExt;
        using Rhino.Geometry;
        using static LanguageExt.Prelude;

        internal static class Results {
            internal static int Matched(Brep[] solids, double tolerance) => Brep.CreateBooleanUnion(solids, tolerance) is { Length: > 0 } union ? union.Length : 0;

            internal static int Tested(Curve curve, int count) {
                double[] parameters = curve.DivideByCount(count, true);
                if (parameters == null) return 0;
                return parameters.Length;
            }

            internal static int Conditional(Brep[] solids, double tolerance) => Brep.CreateBooleanUnion(solids, tolerance)?.Length ?? 0;

            internal static Option<Brep[]> Lifted(Brep[] solids, double tolerance) => Optional(Brep.CreateBooleanUnion(solids, tolerance));

            internal static int Passed(Brep[] solids, double tolerance) => Count(Brep.CreateBooleanUnion(solids, tolerance));

            private static int Count(Brep[]? found) => found?.Length ?? 0;
        }
        """);
}
