using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.State;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RetriedEffectTests : CSharpAnalyzerVerifier<RetriedEffectAnalyzer> {
    [Fact]
    public Task ReportsTheResourceAllocatedThroughTwoFactoriesAcrossFiles() => VerifyAsync(new() {
        TestState = { Sources = {
            ("/Cache.cs", """
            using System.Collections.Concurrent;
            internal static class Cache {
                internal static int Read(ConcurrentDictionary<string, int> entries, string key)
                    => entries.GetOrAdd(key, {|TRZ3123:static _ => Factories.Open()|});
            }
            """),
            ("/Factories.cs", """
            using System.IO;

            internal static class Factories {
                internal static int Open() => Build();

                private static int Build() {
                    using MemoryStream stream = new();
                    return (int)stream.Length;
                }
            }
            """),
        }, },
    });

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
