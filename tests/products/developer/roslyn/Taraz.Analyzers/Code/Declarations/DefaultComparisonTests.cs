using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Declarations;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DefaultComparisonTests : CSharpAnalyzerVerifier<DefaultComparisonRule> {
    [Fact]
    public Task ReportsAComparisonWithTheDefaultOfAnUnconstrainedTypeParameter()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;

            internal static class Defaults {
                internal static bool Boxed<T>(T value) => {|#0:object.Equals(value, default(T))|};

                internal static bool Reaching<T>(T value) {
                    T absent = default!;
                    return {|#1:EqualityComparer<T>.Default.Equals(value, absent)|};
                }
            }
            """,
            Diagnostic().WithLocation(0).WithArguments("object.Equals(value, default(T))"),
            Diagnostic().WithLocation(1).WithArguments("EqualityComparer<T>.Default.Equals(value, absent)"));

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

                internal static bool Instance<T>(T value) where T : struct => EqualityComparer<T>.Default.Equals(value, new T());

                internal static bool Numeric<T>(T value) where T : INumber<T> => EqualityComparer<T>.Default.Equals(value, default);

                internal static bool Reference<T>(T value) where T : class => EqualityComparer<T>.Default.Equals(value, default);
            }
            """);
}
