using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.State;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RetriedEffectTests : CSharpAnalyzerVerifier<RetriedEffectAnalyzer> {
    [Fact]
    public Task SeparatesFactoryLocalDeconstructionFromWritesOutsideTheFactory() => VerifyAnalyzerAsync(
        """
        using System.Collections.Concurrent;

        internal static class Cached {
            private static int observed;

            internal static int Local(ConcurrentDictionary<int, int> entries, int key) =>
                entries.GetOrAdd(key, static value => {
                    (int quotient, int remainder) = int.DivRem(value, 3);
                    return quotient + remainder;
                });

            internal static int Shared(ConcurrentDictionary<int, int> entries, int key) =>
                entries.GetOrAdd(key, {|TRZ3123:static value => {
                    int remainder;
                    (observed, remainder) = int.DivRem(value, 3);
                    return observed + remainder;
                }|});
        }
        """);
}
