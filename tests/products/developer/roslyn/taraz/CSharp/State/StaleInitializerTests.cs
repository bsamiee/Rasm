using Taraz.CSharp.State;
using Xunit;

namespace Taraz.Tests.CSharp.State;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StaleInitializerTests : CSharpRuleTest<StaleInitializerRule> {
    [Fact]
    public Task RenamingACopyRecomputesDerivedMembersFromItsNewValues()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            public sealed record Segment(double Start, double End) {
                public double {{edit("{|TNET0302:Width|} { get; } =", "Width =>")}} End - Start;
            }

            internal sealed record Job(string Folder, string Stem) {
                internal string {{edit("{|TNET0302:Path|} { get; } =", "Path =>")}} Folder + "/" + Stem;

                internal Job Renamed(string stem) => this with { Stem = stem };
            }
            """,
        });

    [Fact]
    public Task ReportsStoredObjectsWithoutAFixAndKeepsIndependentMembers()
        => VerifyUnfixedAsync(
            """
        using System;
        using System.Collections.Generic;
        using System.Linq;

        public sealed record Catalog(IReadOnlyList<string> Names) {
            private readonly Lazy<int> {|TNET0302:_total|} = new(() => Names.Count);

            public int Total => _total.Value;
            public IReadOnlyList<string> {|TNET0302:Sorted|} { get; } = [.. Names.Order()];
            public Guid Id { get; } = Guid.NewGuid();
            public int Count => Names.Count;
            public string Label { get; } = nameof(Names);
            public Func<string> Missing { get; init; } = static () => nameof(Names.Count);
            public Func<string> {|TNET0302:Description|} { get; } = () => nameof(Names) + Names.Count;
        }

        public sealed record Invoice(int Count) {
            public int {|TNET0302:Cost|} { get; init; } = Count * 2;
            public int {|TNET0302:Magnitude|} { get; } = Math.Abs(Count);
            public int {|TNET0302:Signed|} { [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.NoInlining)] get; } = -Count;
        }

        public sealed record Palette(IReadOnlyList<string> Names) {
            public IReadOnlyList<string> Names { get; init; } = [.. Names];
        }

        internal sealed record Fixed(int Count) {
            internal int Twice { get; } = 2 * Count;
        }

        public sealed record Sealed(int Count) {
            public int Count { get; } = Count;
            public int Twice { get; } = 2 * Count;
        }

        public sealed class Span(int count) {
            public int Twice { get; } = 2 * count;
        }
        """);
}
