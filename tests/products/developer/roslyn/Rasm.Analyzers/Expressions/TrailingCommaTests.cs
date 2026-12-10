using Rasm.Analyzers.CodeFixes;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Expressions;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TrailingCommaTests : CSharpCodeFixVerifier<TrailingCommaAnalyzer, TrailingCommaCodeFix> {

    // --- [MULTILINE]

    [Fact]
    public Task ReportsAndInsertsMissingTrailingCommaAcrossAllNineListKinds() => VerifyCodeFixAsync(
        """
        using System.Collections.Generic;

        internal enum Kind {
            First,
            Second{|#0:|}
        }

        internal sealed record Entry {
            internal int A { get; init; }
            internal int B { get; init; }
        }

        internal static class MultiLine {
            internal static Entry Object() => new() {
                A = 1,
                B = 2{|#1:|}
            };

            internal static List<int> Collection() => new() {
                1,
                2{|#2:|}
            };

            internal static int[] Array() => new[] {
                1,
                2{|#3:|}
            };

            internal static Entry With(Entry entry) => entry with {
                A = 2{|#4:|}
            };

            internal static int[] Expression() => [
                1,
                2{|#5:|}
            ];

            internal static object Anonymous() => new {
                A = 1,
                B = 2{|#6:|}
            };

            internal static int Switched(int value) => value switch {
                1 => 10,
                _ => 0{|#7:|}
            };

            internal static bool Pattern(Entry entry) => entry is {
                A: 1,
                B: 2{|#8:|}
            };
        }
        """,
        [
            Diagnostic().WithLocation(0).WithMessage("`}` closes a list on a line below its last element, end that element with a comma"),
            Diagnostic().WithLocation(1).WithMessage("`}` closes a list on a line below its last element, end that element with a comma"),
            Diagnostic().WithLocation(2).WithMessage("`}` closes a list on a line below its last element, end that element with a comma"),
            Diagnostic().WithLocation(3).WithMessage("`}` closes a list on a line below its last element, end that element with a comma"),
            Diagnostic().WithLocation(4).WithMessage("`}` closes a list on a line below its last element, end that element with a comma"),
            Diagnostic().WithLocation(5).WithMessage("`]` closes a list on a line below its last element, end that element with a comma"),
            Diagnostic().WithLocation(6).WithMessage("`}` closes a list on a line below its last element, end that element with a comma"),
            Diagnostic().WithLocation(7).WithMessage("`}` closes a list on a line below its last element, end that element with a comma"),
            Diagnostic().WithLocation(8).WithMessage("`}` closes a list on a line below its last element, end that element with a comma"),
        ],
        """
        using System.Collections.Generic;

        internal enum Kind {
            First,
            Second,
        }

        internal sealed record Entry {
            internal int A { get; init; }
            internal int B { get; init; }
        }

        internal static class MultiLine {
            internal static Entry Object() => new() {
                A = 1,
                B = 2,
            };

            internal static List<int> Collection() => new() {
                1,
                2,
            };

            internal static int[] Array() => new[] {
                1,
                2,
            };

            internal static Entry With(Entry entry) => entry with {
                A = 2,
            };

            internal static int[] Expression() => [
                1,
                2,
            ];

            internal static object Anonymous() => new {
                A = 1,
                B = 2,
            };

            internal static int Switched(int value) => value switch {
                1 => 10,
                _ => 0,
            };

            internal static bool Pattern(Entry entry) => entry is {
                A: 1,
                B: 2,
            };
        }
        """);

    // --- [SINGLE_LINE]

    [Fact]
    public Task ReportsAndDropsStrayTrailingCommaAcrossAllNineSingleLineListKinds() => VerifyCodeFixAsync(
        """
        using System.Collections.Generic;

        internal enum Kind { First, Second{|#0:,|} }

        internal sealed record Entry {
            internal int A { get; init; }
            internal int B { get; init; }
        }

        internal static class SingleLine {
            internal static Entry Object() => new() { A = 1, B = 2{|#1:,|} };
            internal static List<int> Collection() => new() { 1, 2{|#2:,|} };
            internal static int[] Array() => new[] { 1, 2{|#3:,|} };
            internal static Entry With(Entry entry) => entry with { A = 2{|#4:,|} };
            internal static int[] Expression() => [1, 2{|#5:,|}];
            internal static object Anonymous() => new { A = 1, B = 2{|#6:,|} };
            internal static int Switched(int value) => value switch { 1 => 10, _ => 0{|#7:,|} };
            internal static bool Pattern(Entry entry) => entry is { A: 1, B: 2{|#8:,|} };
        }
        """,
        [
            Diagnostic().WithLocation(0).WithMessage("`}` closes a single-line list, drop its trailing comma"),
            Diagnostic().WithLocation(1).WithMessage("`}` closes a single-line list, drop its trailing comma"),
            Diagnostic().WithLocation(2).WithMessage("`}` closes a single-line list, drop its trailing comma"),
            Diagnostic().WithLocation(3).WithMessage("`}` closes a single-line list, drop its trailing comma"),
            Diagnostic().WithLocation(4).WithMessage("`}` closes a single-line list, drop its trailing comma"),
            Diagnostic().WithLocation(5).WithMessage("`]` closes a single-line list, drop its trailing comma"),
            Diagnostic().WithLocation(6).WithMessage("`}` closes a single-line list, drop its trailing comma"),
            Diagnostic().WithLocation(7).WithMessage("`}` closes a single-line list, drop its trailing comma"),
            Diagnostic().WithLocation(8).WithMessage("`}` closes a single-line list, drop its trailing comma"),
        ],
        """
        using System.Collections.Generic;

        internal enum Kind { First, Second }

        internal sealed record Entry {
            internal int A { get; init; }
            internal int B { get; init; }
        }

        internal static class SingleLine {
            internal static Entry Object() => new() { A = 1, B = 2 };
            internal static List<int> Collection() => new() { 1, 2 };
            internal static int[] Array() => new[] { 1, 2 };
            internal static Entry With(Entry entry) => entry with { A = 2 };
            internal static int[] Expression() => [1, 2];
            internal static object Anonymous() => new { A = 1, B = 2 };
            internal static int Switched(int value) => value switch { 1 => 10, _ => 0 };
            internal static bool Pattern(Entry entry) => entry is { A: 1, B: 2 };
        }
        """);

    // --- [EXEMPTIONS]

    [Fact]
    public Task IgnoresEmptyListsWellFormedListsAndSameLineClosingTokensWithOrWithoutComma() => VerifyAnalyzerAsync(
        """
        using System.Collections.Generic;

        internal enum Empty { }

        internal enum MultilineEmpty {
        }

        internal enum SameLinePlain {
            First,
            Second }

        internal enum SameLineComma {
            First,
            Second, }

        internal sealed record Entry {
            internal int A { get; init; }
            internal int B { get; init; }
        }

        internal static class Exempt {
            internal static Entry EmptyObject() => new() { };
            internal static List<int> EmptyCollection() => new() { };
            internal static int[] EmptyArray() => new int[] { };
            internal static int[] EmptyExpression() => [];
            internal static int[] MultilineEmptyExpression() => [
            ];
            internal static bool EmptyPattern(Entry entry) => entry is { };
            internal static int[] SameLineClosePlain() => [
                1,
                2];
            internal static int[] SameLineCloseComma() => [
                1,
                2,];
            internal static Entry SameLineObjectPlain() => new() {
                A = 1,
                B = 2 };
            internal static Entry SameLineObjectComma() => new() {
                A = 1,
                B = 2, };
        }
        """);
}
