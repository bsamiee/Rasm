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
    public Task FollowsStoredFactoriesAndDistinguishesSharedAliasesFromLocalParseResults() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Collections.Concurrent;
        using System.Collections.Generic;

        internal static class Cache {
            private static readonly List<int> Journal = [];

            internal static int Parsed(ConcurrentDictionary<string, int> entries, string key) {
                Func<string, int> parse = static text => {
                    int.TryParse(text, out int parsed);
                    return parsed;
                };
                return entries.GetOrAdd(key, parse);
            }

            internal static int Recorded(ConcurrentDictionary<int, int> entries, int key) {
                Func<int, int> write = static value => {
                    List<int> alias = Journal;
                    alias.Add(value);
                    return value;
                };
                return entries.GetOrAdd(key, {|#0:write|});
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("ConcurrentDictionary.GetOrAdd", "alias.Add(value);"));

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
