using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Thinktecture;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OneSidedBoundTests : CSharpAnalyzerVerifier<OneSidedBoundAnalyzer> {
    [Fact]
    public Task ReportsAFloatingValueBoundedOnlyFromBelowOrOnlyFromAbove() => VerifyThinktectureAnalyzerAsync(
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
    public Task StaysSilentOnTwoSidedFiniteCheckedOrIntegralValuesAndOutsideTheHook() => VerifyThinktectureAnalyzerAsync(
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

        [ValueObject<double>(SkipFactoryMethods = true)]
        internal sealed partial class Sample {
            internal static partial bool ValidateFactoryArguments(ref int other, ref double value);
            internal static partial bool ValidateFactoryArguments(ref int other, ref double value) => value > other;
        }
        """);

    [Fact]
    public Task RequiresEveryAcceptedPathToRejectInfinities() => VerifyThinktectureAnalyzerAsync(
        """
        using Thinktecture;

        [ValueObject<double>]
        internal sealed partial class BypassesFiniteness {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double {|#0:value|}) {
                if (double.IsFinite(value) || value > 0d) return;
                validationError = new ValidationError("outside");
            }
        }

        [ValueObject<double>]
        internal sealed partial class DisjoinedBounds {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double {|#1:value|}) =>
                validationError = value > 0d || value < 1d ? null : new ValidationError("outside");
        }

        [ValueObject<double>]
        internal sealed partial class ImpossibleBound {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double value) =>
                validationError = value > double.PositiveInfinity ? null : new ValidationError("outside");
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("value", "double"),
        Diagnostic().WithLocation(1).WithArguments("value", "double"));
}
