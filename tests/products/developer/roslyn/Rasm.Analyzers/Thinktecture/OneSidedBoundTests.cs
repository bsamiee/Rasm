using Microsoft.CodeAnalysis.Testing;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Thinktecture;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OneSidedBoundTests : CSharpCodeFixVerifier<OneSidedBoundAnalyzer, EmptyCodeFixProvider> {
    [Fact]
    public Task ReportsAFloatingValueBoundedOnlyFromBelowOrOnlyFromAbove() => VerifyAnalyzerAsync(
        """
        using Thinktecture;

        [ComplexValueObject]
        internal sealed partial class Measured {
            internal double Absolute { get; }

            internal float Offset { get; }

            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double {|#0:absolute|}, ref float {|#1:offset|}) =>
                validationError = absolute > 0d && 1f > offset ? null : new ValidationError("outside");
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("absolute", "double"),
        Diagnostic().WithLocation(1).WithArguments("offset", "float"));

    [Fact]
    public Task StaysSilentOnTwoSidedFiniteCheckedOrIntegralValuesAndOutsideTheHook() => VerifyAnalyzerAsync(
        """
        using Thinktecture;

        [ComplexValueObject]
        internal sealed partial class Measured {
            internal double Relative { get; }

            internal double Absolute { get; }

            internal double Angle { get; }

            internal int Count { get; }

            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double relative, ref double absolute, ref double angle, ref int count) =>
                validationError = relative is > 0d and < 1d && double.IsFinite(absolute) && absolute > 0d && angle > 0d && angle <= 3.2 && count > 0 ? null : new ValidationError("outside");

            internal static bool Elsewhere(double free) => free > 0d;
        }
        """);
}
