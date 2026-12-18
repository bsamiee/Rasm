using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.IntermediateValue;

public sealed class DerivativeElementTests : CodeFixVerifier<IntermediateValueRule, CSharpCodeFix, CSharpCodeFixTest<IntermediateValueRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task DirectCoefficientReadsKeepBothHessianIndicesInOrder()
        => VerifyCodeFixAsync(
            """
        using System.Numerics;
        using HyperJet;

        internal static class Derivatives {
            internal static T First<T>(DScalar7<T> jet) where T : IFloatingPointIeee754<T>
                => {|TRZ3055:jet.GetGradient()[DScalar7<T>.Size - 1]|};

            internal static double FirstFromSecond(DDScalar3<double> jet) => {|TRZ3055:jet.GetGradient()[0]|};

            internal static float Mixed(DDScalar3<float> jet) => {|TRZ3055:(jet.GetHessian())[2, 0]|};

            internal static double ComputedArgument(DDScalar3<double> jet, double adjustment) => Read({|TRZ3055:jet.GetGradient()[0]|} + adjustment);

            private static double Read(in double value) => value;
        }
        """,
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
    public Task KeepsBoundsFailuresAndIndependentDerivativeBuffers()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Linq.Expressions;
        using System.Runtime.CompilerServices;
        using HyperJet;

        internal static class Derivatives {
            internal static double Unknown(DDScalar2<double> jet, int at) => jet.GetGradient()[at];
            internal static double Dynamic(DDScalar jet) => jet.GetGradient()[0];
            internal static double UnprovenColumn(DDScalar2<double> jet, int column) => jet.GetHessian()[1, column];
            internal static double Outside(DDScalar2<double> jet) => jet.GetHessian()[0, DDScalar2<double>.Size];
            internal static double[,] All(DDScalar2<double> jet) => jet.GetHessian();
            internal static double Ref(DDScalar2<double> jet) => Mutated(ref jet.GetGradient()[0]);
            internal static double Assignment(DDScalar2<double> jet) => jet.GetGradient()[0] = 1;
            internal static Expression<Func<double>> Query(DDScalar2<double> jet) => () => jet.GetHessian()[0, 0];
            internal static string Caption(DDScalar2<double> jet) => Describe(jet.GetGradient()[0]);
            private static string Describe(double value, [CallerArgumentExpression(nameof(value))] string text = "") => text;
            internal static double Other(Foreign jet) => jet.GetGradient()[0];
            internal static double Trace(DDScalar2<double> jet) {
                double[,] hessian = jet.GetHessian();
                return hessian[0, 0] + hessian[1, 1];
            }
            private static double Mutated(ref double element) => element += 2;
        }

        internal sealed class Foreign {
            public const int Size = 1;
            internal double[] GetGradient() => [1];
            internal double G(int index) => index;
        }
        """);
}
