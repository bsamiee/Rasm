using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ArrowPlacementTests : CSharpCodeFixVerifier<ArrowPlacementRule> {
    [Fact]
    public Task ReportsAnArrowOnTheSignatureLineOverABodyThatSpansLines() => VerifyAsync(
        new() {
            TestCode = """
                internal static class Shapes {
                    internal static int Area(int width, int height) {|#0:=>|} width
                        * height;
                }
                """,
            FixedCode = """
                internal static class Shapes {
                    internal static int Area(int width, int height)
                        => width
                        * height;
                }
                """,
            GlobalConfig = """
                is_global = true
                indent_size = 4
                """,
        },
        Diagnostic().WithLocation(0).WithArguments("Shapes.Area"));

    [Fact]
    public Task JoinsASplitBodyThatFitsAndSplitsAJoinedBodyPastTheWidth() => VerifyAsync(
        new() {
            TestCode = """
                internal static class Shapes {
                    internal static int Twice(int value)
                        {|#0:=>|} value * 2;

                    internal static int Perimeter(int width, int height) {|#1:=>|} 2 * (width + height);
                }
                """,
            FixedCode = """
                internal static class Shapes {
                    internal static int Twice(int value) => value * 2;

                    internal static int Perimeter(int width, int height)
                        => 2 * (width + height);
                }
                """,
            GlobalConfig = """
                is_global = true
                indent_size = 4
                max_line_length = 60
                """,
        },
        Diagnostic().WithLocation(0).WithArguments("Shapes.Twice"),
        Diagnostic().WithLocation(1).WithArguments("Shapes.Perimeter"));

    [Fact]
    public Task ReportsWithoutAFixWhereACommentSitsBetweenSignatureAndBody() {
        CSharpCodeFixTest<ArrowPlacementRule> test = new() {
            TestCode = """
                internal static class Shapes {
                    internal static int Area(int width, int height) {|#0:=>|} // product of sides
                        width
                        * height;
                }
                """,
            FixedCode = """
                internal static class Shapes {
                    internal static int Area(int width, int height) {|#0:=>|} // product of sides
                        width
                        * height;
                }
                """,
            GlobalConfig = """
                is_global = true
                indent_size = 4
                """,
        };
        test.CodeFixTestBehaviors |= CodeFixTestBehaviors.SkipFixAllCheck;
        return VerifyAsync(test, Diagnostic().WithLocation(0).WithArguments("Shapes.Area"));
    }

    [Fact]
    public Task KeepsLambdaAndSwitchArrowsAndBodiesAtTheirDecidedLine() => VerifyAnalyzerAsync(
        """
        using System;

        internal static class Kept {
            internal static Func<int, int> Doubled => static value => value * 2;

            internal static int Sign(int value)
                => value switch {
                    < 0 => -1,
                    _ => 1,
                };

            internal static int Twice(int value)
                => value * 2;

            internal static int Thrice(int value) => value * 3;
        }
        """);
}
