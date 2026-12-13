using Taraz.Analyzers.Code;
using Taraz.Analyzers.CodeFixes.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Declarations.SingleReader;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class InlinedConstantTests : CSharpCodeFixVerifier<SingleReaderAnalyzer, SingleReaderCodeFix> {
    [Fact]
    public Task KeepsMembershipCallsRepresentableInAnExpressionTree() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Linq;
        using System.Linq.Expressions;

        internal static class Filter {
            private static readonly int[] Selected = [8, 13];

            internal static Expression<Func<int, bool>> Create() => value => Selected.Contains(value);
        }
        """);

    // --- [CONSTANTS]

    [Fact]
    public Task InlinesConstantReadWhereTheParameterOrLocalKeepsItsNameButNotUnderAnotherNameOrInAnAttribute() => VerifyCodeFixAsync(
        """
        using System;

        internal static class NamedConstants {
            private const int {|#0:Retries|} = 3;
            private const string {|#1:Prefix|} = "tag:";
            private const int DefaultWidth = 80;
            private const string Message = "held";

            internal static int Run() => Attempt({|#2:Retries|}) + Attempt(DefaultWidth);

            internal static string Tagged(string name) {
                string prefix = {|#3:Prefix|};
                return prefix + name;
            }

            internal static int Attempt(int retries) => retries;

            [Obsolete(Message)]
            internal static string Note() => "note";
        }
        """,
        [
            Diagnostic("TRZ3001").WithLocation(0).WithLocation(2).WithArguments("Retries", "Run"),
            Diagnostic("TRZ3001").WithLocation(1).WithLocation(3).WithArguments("Prefix", "Tagged"),
        ],
        """
        using System;

        internal static class NamedConstants {
            private const int DefaultWidth = 80;
            private const string Message = "held";

            internal static int Run() => Attempt(3) + Attempt(DefaultWidth);

            internal static string Tagged(string name) {
                string prefix = "tag:";
                return prefix + name;
            }

            internal static int Attempt(int retries) => retries;

            [Obsolete(Message)]
            internal static string Note() => "note";
        }
        """);

    // --- [SETS]

    [Fact]
    public Task RewritesSetReadOnceToAPatternWithTheSameMembershipButNotASetWithAComparerOrOwnContains() => VerifyCodeFixAsync(
        """
        using System;
        using System.Collections.Frozen;
        using System.Collections.Generic;
        using System.Linq;

        public static class ContainedSets {
            private static readonly string[] {|#0:Known|} = ["png", "jpg"];
            private static readonly FrozenSet<char> {|#1:Separators|} = new[] { ',', ';' }.ToFrozenSet();
            private static readonly long[] {|#2:Counts|} = [1L, 2L];
            private static readonly HashSet<string> {|#3:Kinds|} = new() { "a", "b" };
            private static readonly FrozenSet<string> Frozen = new[] { "a" }.ToFrozenSet(StringComparer.OrdinalIgnoreCase);
            private static readonly HashSet<string> Folded = new(StringComparer.OrdinalIgnoreCase) { "a" };
            private static readonly CustomSet Custom = new() { "a" };
            private static readonly ICollection<string> Folding = new FoldingSet { "a" };

            public static bool Unsupported(string extension) => !{|#4:Known|}.Contains(extension);

            public static bool Split(char letter) => {|#5:Separators|}.Contains(letter);

            public static bool Counted(int value) => {|#6:Counts|}.Contains(value);

            public static bool Kind(string text) => {|#7:Kinds|}.Contains(text);

            public static bool FrozenContains(string value) => Frozen.Contains(value);

            public static bool Seen(string text) => Folded.Contains(text);

            public static bool Found(string value) => Custom.Contains(value);

            public static bool Matched(string value) => Folding.Contains(value);
        }

        public sealed class CustomSet : HashSet<string> {
            internal new bool Contains(string value) => false;
        }

        public sealed class FoldingSet() : HashSet<string>(StringComparer.OrdinalIgnoreCase);

        namespace Custom {
            internal static class Membership {
                internal static bool Contains(this string[] values, string value) => false;
            }

            internal static class Values {
                private static readonly string[] Names = ["a"];

                internal static bool Found(string value) => Names.Contains(value);
            }
        }
        """,
        [
            Diagnostic("TRZ3001").WithLocation(0).WithLocation(4).WithArguments("Known", "Unsupported"),
            Diagnostic("TRZ3001").WithLocation(1).WithLocation(5).WithArguments("Separators", "Split"),
            Diagnostic("TRZ3001").WithLocation(2).WithLocation(6).WithArguments("Counts", "Counted"),
            Diagnostic("TRZ3001").WithLocation(3).WithLocation(7).WithArguments("Kinds", "Kind"),
        ],
        """
        using System;
        using System.Collections.Frozen;
        using System.Collections.Generic;
        using System.Linq;

        public static class ContainedSets {
            private static readonly FrozenSet<string> Frozen = new[] { "a" }.ToFrozenSet(StringComparer.OrdinalIgnoreCase);
            private static readonly HashSet<string> Folded = new(StringComparer.OrdinalIgnoreCase) { "a" };
            private static readonly CustomSet Custom = new() { "a" };
            private static readonly ICollection<string> Folding = new FoldingSet { "a" };

            public static bool Unsupported(string extension) => extension is not ("png" or "jpg");

            public static bool Split(char letter) => letter is ',' or ';';

            public static bool Counted(int value) => (long)value is 1L or 2L;

            public static bool Kind(string text) => text is "a" or "b";

            public static bool FrozenContains(string value) => Frozen.Contains(value);

            public static bool Seen(string text) => Folded.Contains(text);

            public static bool Found(string value) => Custom.Contains(value);

            public static bool Matched(string value) => Folding.Contains(value);
        }

        public sealed class CustomSet : HashSet<string> {
            internal new bool Contains(string value) => false;
        }

        public sealed class FoldingSet() : HashSet<string>(StringComparer.OrdinalIgnoreCase);

        namespace Custom {
            internal static class Membership {
                internal static bool Contains(this string[] values, string value) => false;
            }

            internal static class Values {
                private static readonly string[] Names = ["a"];

                internal static bool Found(string value) => Names.Contains(value);
            }
        }
        """);
}
