using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PreludeShadowTests : CSharpAnalyzerVerifier<PreludeShadowAnalyzer> {
    [Fact]
    public Task KeepsBoundContractNamesAndReportsIndependentShadows() => VerifyAnalyzerAsync(
        """
        using LanguageExt.Traits;

        internal interface ICount {
            int Empty { get; }
        }

        internal abstract class CountBase {
            public abstract int Empty { get; }
        }

        namespace Applied {
            using static LanguageExt.Prelude;

            internal sealed record Count(int Value) : Monoid<Count> {
                public static Count Empty { get; } = new(0);
                public Count Combine(Count rhs) => new(Value + rhs.Value);
                internal int Increment(int {|#0:unit|}) => Value + unit;
            }

            internal sealed class Explicit : ICount {
                public static int {|#1:Empty|} => 0;
                int ICount.Empty => 1;
            }

            internal sealed class Implicit : ICount {
                public int Empty => 1;
            }

            internal sealed class Derived : CountBase {
                public override int Empty => 1;
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("unit"),
        Diagnostic().WithLocation(1).WithArguments("Empty"));
}
