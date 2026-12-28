using Taraz.CSharp.ControlFlow;
using Xunit;

namespace Taraz.Tests.CSharp.ControlFlow;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DefaultComparisonTests : CSharpRuleTest<DefaultComparisonRule> {
    [Fact]
    public Task ReportsAComparisonWithTheDefaultOfAnUnconstrainedTypeParameter()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;

            internal static class Defaults {
                internal static bool Boxed<T>(T value) => {|TNET0501:object.Equals(value, default(T))|};

                internal static bool Reversed<T>(T input) => {|TNET0501:EqualityComparer<T>.Default.Equals(default, input)|};

                internal static bool Supplied<T>(IEqualityComparer<T> comparer, T value) => {|TNET0501:comparer.Equals(value, default)|};

                internal static int Ordered<T>(IComparer<T> comparer, T value) => {|TNET0501:comparer.Compare(default, value)|};

                internal static bool Reaching<T>(T value) {
                    T absent = default!;
                    return {|TNET0501:EqualityComparer<T>.Default.Equals(value, absent)|};
                }
            }
            """);

    [Fact]
    public Task KeepsANullSentinelAnOverwrittenDefaultAndConstrainedTypeParameters()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;
            using System.Numerics;

            internal static class Defaults {
                internal static bool BoxedNull<T>(T value) => object.Equals(value, default(object));

                internal static bool Overwritten<T>(T value, T other) {
                    T present = default!;
                    present = other;
                    return EqualityComparer<T>.Default.Equals(value, present);
                }

                internal static bool Supplied<T>(IEqualityComparer<T> comparer, T value, T baseline) => comparer.Equals(value, baseline);

                internal static bool Instance<T>(T value) where T : struct => EqualityComparer<T>.Default.Equals(value, new T());

                internal static bool Numeric<T>(T value) where T : INumber<T> => EqualityComparer<T>.Default.Equals(value, default);

                internal static bool Reference<T>(T value) where T : class => EqualityComparer<T>.Default.Equals(value, default);
            }
            """);
}
