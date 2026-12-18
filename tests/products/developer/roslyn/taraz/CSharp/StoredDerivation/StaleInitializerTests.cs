using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.StoredDerivation;

public sealed class StaleInitializerTests : CodeFixVerifier<StaleInitializerRule, CSharpCodeFix, CSharpCodeFixTest<StaleInitializerRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task RenamingACopyRecomputesDerivedMembersFromItsNewValues()
        => VerifyCodeFixAsync(
            """
        public sealed record Segment(double Start, double End) {
            public double {|TRZ3038:Width|} { get; } = End - Start;
        }

        internal sealed record Job(string Folder, string Stem) {
            internal string {|TRZ3038:Path|} { get; } = Folder + "/" + Stem;

            internal Job Renamed(string stem) => this with { Stem = stem };
        }
        """,
            """
        public sealed record Segment(double Start, double End) {
            public double Width => End - Start;
        }

        internal sealed record Job(string Folder, string Stem) {
            internal string Path => Folder + "/" + Stem;

            internal Job Renamed(string stem) => this with { Stem = stem };
        }
        """);

    [Fact]
    public Task ReportsStoredObjectsWithoutAFixAndKeepsIndependentMembers()
        => new CSharpCodeFixTest<StaleInitializerRule, CSharpCodeFix> {
            TestCode = """
        using System;
        using System.Collections.Generic;
        using System.Linq;

        public sealed record Catalog(IReadOnlyList<string> Names) {
            private readonly Lazy<int> {|TRZ3038:_total|} = new(() => Names.Count);

            public int Total => _total.Value;
            public IReadOnlyList<string> {|TRZ3038:Sorted|} { get; } = [.. Names.Order()];
            public Guid Id { get; } = Guid.NewGuid();
            public int Count => Names.Count;
        }

        public sealed record Invoice(int Count) {
            public int {|TRZ3038:Cost|} { get; init; } = Count * 2;
            public int {|TRZ3038:Magnitude|} { get; } = Math.Abs(Count);
            public int {|TRZ3038:Signed|} { [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.NoInlining)] get; } = -Count;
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
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);
}
