using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.CallResult;

public sealed class UnitScalingResultTests : CodeFixVerifier<UnitScalingResultRule, RhinoCodeFix, CSharpCodeFixTest<UnitScalingResultRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyTheTrueBranchProvesTheCorrespondingFactorIsOne()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Rhino;

        internal static class Lengths {
            internal static double Meters(IDataAccess access, double length) {
                bool needed = access.{|#0:GetUnitScaling(UnitSystem.Meters, out double scale)|};
                return needed == true ? length * scale : length;
            }

            internal static double Local(IDataAccess access, double length)
                => access.{|#1:GetUnitScaling(out double scale)|} ? length * scale : length;

            internal static double Inverted(IDataAccess access, double length) {
                if (!access.GetUnitScaling(UnitSystem.Meters, out double scale)) length *= scale;
                return length;
            }

            internal static double Different(IDataAccess access, double length) {
                bool identity = access.GetUnitScaling(UnitSystem.Meters, out _);
                _ = access.GetUnitScaling(out double scale);
                return identity ? length * scale : length;
            }

            internal static double Scaled(IDataAccess access, double length) {
                _ = access.GetUnitScaling(UnitSystem.Meters, out double scale);
                return scale == 1 ? length : length * scale;
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("GetUnitScaling"),
        Diagnostic().WithLocation(1).WithArguments("GetUnitScaling"));
}
