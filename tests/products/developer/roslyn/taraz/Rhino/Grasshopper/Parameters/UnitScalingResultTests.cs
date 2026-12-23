using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Results;
using Xunit;

namespace Taraz.Tests.Rhino.Grasshopper.Parameters;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnitScalingResultTests : CodeFixVerifier<CallResultRule, RhinoCodeFix, CSharpCodeFixTest<CallResultRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyTheTrueBranchProvesTheCorrespondingFactorIsOne()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Rhino;

        internal static class Lengths {
            internal static double Meters(IDataAccess access, double length) {
                bool needed = access.{|TRH0608:GetUnitScaling(UnitSystem.Meters, out double scale)|};
                return needed == true ? length * scale : length;
            }

            internal static double Local(IDataAccess access, double length)
                => access.{|TRH0608:GetUnitScaling(out double scale)|} ? length * scale : length;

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
        """);
}
