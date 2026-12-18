using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.TokenPlacement;

public sealed class TrailingCommaTests : CodeFixVerifier<TrailingCommaRule, CSharpCodeFix, CSharpCodeFixTest<TrailingCommaRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task TheConditionalSeparatorMustRemainValidWithAndWithoutTheLastItem()
        => VerifyAnalyzerAsync(
            """
        internal static class Items {
            internal static int[] Read() => [
                8
        #if EXTRA
                , 13
        #endif
            ];
        }
        """);

    public static TheoryData<string, string, string> Lists
        => new() {
            { "internal enum Kind {", "First, Second", "}" },
            { "internal static Entry Object() => new() {", "A = 1, B = 2", "};" },
            { "internal static List<int> Collection() => new() {", "1, 2", "};" },
            { "internal static int[] Array() => new[] {", "1, 2", "};" },
            { "internal static Entry With(Entry entry) => entry with {", "A = 2", "};" },
            { "internal static int[] Expression() => [", "1, 2", "];" },
            { "internal static object Anonymous() => new {", "A = 1, B = 2", "};" },
            { "internal static int Switched(int value) => value switch {", "1 => 10, _ => 0", "};" },
            { "internal static bool Pattern(Entry entry) => entry is {", "A: 1, B: 2", "};" },
        };

    [Theory]
    [MemberData(nameof(Lists))]
    public Task TheClosingLineDeterminesWhetherTheLastElementNeedsAComma(string opening, string elements, string closing)
        => new CSharpCodeFixTest<TrailingCommaRule, CSharpCodeFix> {
            NumberOfFixAllIterations = 1,
            TestCode = $$"""
                using System.Collections.Generic;

                internal sealed record Entry {
                    internal int A { get; init; }
                    internal int B { get; init; }
                }

                internal static class Compact {
                    {{opening}} {{elements}}{|#0:,|} {{closing}}
                }

                internal static class Expanded {
                    {{opening}}
                        {{elements}}{|#1:|}
                    {{closing}}
                }
                """,
            FixedCode = $$"""
                using System.Collections.Generic;

                internal sealed record Entry {
                    internal int A { get; init; }
                    internal int B { get; init; }
                }

                internal static class Compact {
                    {{opening}} {{elements}} {{closing}}
                }

                internal static class Expanded {
                    {{opening}}
                        {{elements}},
                    {{closing}}
                }
                """,
            ExpectedDiagnostics = {
                Diagnostic("TRZ3117").WithLocation(0).WithArguments(closing[..1], "single-line", "drop"),
                Diagnostic("TRZ3117").WithLocation(1).WithArguments(closing[..1], "multi-line", "add"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AnEmptyListOrAMultilineListClosingBesideItsLastItemNeedsNoEdit()
        => VerifyAnalyzerAsync(
            """
            internal static class Items {
                internal static int[] Empty() => [
                ];

                internal static int[] Plain() => [
                    1,
                    2];

                internal static int[] Separated() => [
                    1,
                    2,];
            }
            """);
}
