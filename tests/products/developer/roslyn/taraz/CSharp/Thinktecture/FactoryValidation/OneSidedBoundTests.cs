using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.Thinktecture;
using Xunit;

namespace Taraz.Tests.CSharp.Thinktecture.FactoryValidation;

public sealed class OneSidedBoundTests : CodeFixVerifier<OneSidedBoundRule, CSharpCodeFix, CSharpCodeFixTest<OneSidedBoundRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsAFloatingValueBoundedOnlyFromBelowOrOnlyFromAbove()
        => new CSharpCodeFixTest<OneSidedBoundRule, CSharpCodeFix> {
            TestCode = """
        using Thinktecture;

        [ComplexValueObject]
        internal sealed partial class Measured {
            internal double Absolute { get; }

            internal float Offset { get; }

            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double {|TRZ1107:absolute|}, ref float {|TRZ1107:offset|}) =>
                validationError = absolute > 0d && 1f > offset ? null : new ValidationError("outside");
        }
        """,
            Generators = MetadataReferences.Generators,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task StaysSilentOnTwoSidedFiniteCheckedOrIntegralValuesAndOutsideTheHook()
        => new CSharpCodeFixTest<OneSidedBoundRule, CSharpCodeFix> {
            TestCode = """
        using Thinktecture;

        [ComplexValueObject]
        internal sealed partial class Measured {
            internal double Relative { get; }

            internal double Absolute { get; }

            internal double Angle { get; }

            internal int Count { get; }

            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double relative, ref double absolute, ref double angle, ref int count) =>
                validationError = relative is > 0d and < 1d && double.IsFinite(absolute) && absolute > 0d && angle > 0d && angle <= 3.2 && count > 0
                    ? null
                    : new ValidationError("outside");

            internal static bool Elsewhere(double free) => free > 0d;
        }

        [ValueObject<double>(SkipFactoryMethods = true)]
        internal sealed partial class Sample {
            internal static partial bool ValidateFactoryArguments(ref int other, ref double value);
            internal static partial bool ValidateFactoryArguments(ref int other, ref double value) => value > other;
        }
        """,
            Generators = MetadataReferences.Generators,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task RequiresEveryAcceptedPathToRejectInfinities()
        => new CSharpCodeFixTest<OneSidedBoundRule, CSharpCodeFix> {
            TestCode = """
        using Thinktecture;

        [ValueObject<double>]
        internal sealed partial class BypassesFiniteness {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double {|TRZ1107:value|}) {
                if (double.IsFinite(value) || value > 0d) return;
                validationError = new ValidationError("outside");
            }
        }

        [ValueObject<double>]
        internal sealed partial class DisjoinedBounds {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double {|TRZ1107:value|}) =>
                validationError = value > 0d || value < 1d ? null : new ValidationError("outside");
        }

        [ComplexValueObject]
        internal sealed partial class ConditionalBounds {
            internal double Value { get; }
            internal bool Active { get; }

            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double value, ref bool active) =>
                validationError = value > 0d && (active || value < 1d) && !active ? null : new ValidationError("outside");
        }

        [ValueObject<double>]
        internal sealed partial class ImpossibleBound {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double value) =>
                validationError = value > double.PositiveInfinity ? null : new ValidationError("outside");
        }
        """,
            Generators = MetadataReferences.Generators,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ExcludingNaNStillAdmitsPositiveInfinityAtAnInclusiveUpperBound()
        => new CSharpCodeFixTest<OneSidedBoundRule, CSharpCodeFix> {
            TestCode = """
            using Thinktecture;

            [ComplexValueObject]
            internal sealed partial class Limits {
                internal double Inclusive { get; }
                internal double Exclusive { get; }

                static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref double {|TRZ1107:inclusive|}, ref double exclusive) =>
                    validationError = !double.IsNaN(inclusive) && inclusive > 0 && inclusive <= double.PositiveInfinity
                        && exclusive > 0 && exclusive < double.PositiveInfinity ? null : new ValidationError("outside");
            }
            """,
            Generators = MetadataReferences.Generators,
        }.RunAsync(TestContext.Current.CancellationToken);
}
