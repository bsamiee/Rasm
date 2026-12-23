using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Geometry;
using Xunit;

namespace Taraz.Tests.Rhino.Geometry;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnsetSentinelTests : CodeFixVerifier<UnsetSentinelRule, RhinoCodeFix, CSharpCodeFixTest<UnsetSentinelRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task FiniteNumbersCanStillRepresentMissingParameters()
        => VerifyAnalyzerAsync("""
        using Rhino;
        using Rhino.Geometry;

        internal static class Fractions {
            internal static bool Ordinary(Interval range, double point) {
                double parameter = range.NormalizedParameterAt(point);
                double copy = parameter;
                return {|TRH0302:double.IsFinite(copy)|};
            }

            internal static bool Valid(Interval range, double point)
                => RhinoMath.IsValidDouble(range.NormalizedParameterAt(point));

            internal static bool Finite(Interval range) => double.IsFinite(range.Length);
        }
        """);

    [Fact]
    public Task AnExactSentinelTestProtectsArithmeticOnTheOtherBranch()
        => VerifyAnalyzerAsync("""
        using Rhino;
        using Rhino.Geometry;

        internal static class Fractions {
            internal static double Shift(double delta) {
                double missing = RhinoMath.UnsetValue;
                return delta + {|TRH0302:missing|};
            }

            internal static double Shift(Interval range, double point, double delta) {
                double value = range.NormalizedParameterAt(point);
                return value == RhinoMath.UnsetValue ? value : value + delta;
            }

            internal static double Unchecked(Interval range, double point, double delta) {
                double value = range.NormalizedParameterAt(point);
                return delta + {|TRH0302:value|};
            }
        }
        """);
}
