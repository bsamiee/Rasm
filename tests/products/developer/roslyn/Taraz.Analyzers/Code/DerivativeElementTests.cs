using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DerivativeElementTests : CSharpCodeFixVerifier<DerivativeElementRule> {
    [Fact]
    public Task ReportsBoundedCoefficientsFromFirstAndSecondOrderValues() => VerifyCodeFixAsync(
        """
        using System.Numerics;
        using HyperJet;

        internal static class Derivatives {
            internal static T First<T>(DScalar7<T> jet) where T : IFloatingPointIeee754<T>
                => {|#0:jet.GetGradient()[DScalar7<T>.Size - 1]|};

            internal static double FirstFromSecond(DDScalar3<double> jet) => {|#1:jet.GetGradient()[0]|};

            internal static float Mixed(DDScalar3<float> jet) => {|#2:(jet.GetHessian())[2, 0]|};

            internal static double ComputedArgument(DDScalar3<double> jet, double adjustment) => Read({|#3:jet.GetGradient()[0]|} + adjustment);

            private static double Read(in double value) => value;
        }
        """,
        [
            Diagnostic().WithLocation(0).WithArguments("G"),
            Diagnostic().WithLocation(1).WithArguments("G"),
            Diagnostic().WithLocation(2).WithArguments("H"),
            Diagnostic().WithLocation(3).WithArguments("G"),
        ],
        """
        using System.Numerics;
        using HyperJet;

        internal static class Derivatives {
            internal static T First<T>(DScalar7<T> jet) where T : IFloatingPointIeee754<T>
                => jet.G(DScalar7<T>.Size - 1);

            internal static double FirstFromSecond(DDScalar3<double> jet) => jet.G(0);

            internal static float Mixed(DDScalar3<float> jet) => jet.H(2, 0);

            internal static double ComputedArgument(DDScalar3<double> jet, double adjustment) => Read(jet.G(0) + adjustment);

            private static double Read(in double value) => value;
        }
        """);

    [Fact]
    public Task KeepsBoundsFailuresAndIndependentDerivativeBuffers() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Linq.Expressions;
        using System.Runtime.CompilerServices;
        using HyperJet;

        internal static class Derivatives {
            internal static double Unknown(DDScalar2<double> jet, int at) => jet.GetGradient()[at];
            internal static double Dynamic(DDScalar jet) => jet.GetGradient()[0];
            internal static double Outside(DDScalar2<double> jet) => jet.GetHessian()[0, DDScalar2<double>.Size];
            internal static double[,] All(DDScalar2<double> jet) => jet.GetHessian();
            internal static double Ref(DDScalar2<double> jet) => Mutated(ref jet.GetGradient()[0]);
            internal static double Assignment(DDScalar2<double> jet) => jet.GetGradient()[0] = 1;
            internal static Expression<Func<double>> Query(DDScalar2<double> jet) => () => jet.GetHessian()[0, 0];
            internal static string Caption(DDScalar2<double> jet) => Describe(jet.GetGradient()[0]);
            private static string Describe(double value, [CallerArgumentExpression(nameof(value))] string text = "") => text;
            internal static double Other(Foreign jet) => jet.GetGradient()[0];
            internal static double Direct(DDScalar2<double> jet) => jet.H(1, 0);
            private static double Mutated(ref double element) => element += 2;
        }

        internal sealed class Foreign {
            public const int Size = 1;
            internal double[] GetGradient() => [1];
            internal double G(int index) => index;
        }
        """);
}
