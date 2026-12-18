using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.TokenPlacement;

public sealed class ArrowPlacementTests : CodeFixVerifier<ArrowPlacementRule, CSharpCodeFix, CSharpCodeFixTest<ArrowPlacementRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task SplittingAMultilineBodyShiftsItsContinuationByTheSameIndent()
        => new CSharpCodeFixTest<ArrowPlacementRule, CSharpCodeFix> {
            TestCode = """
                internal static class Shapes {
                    internal static int Area(int width, int height) {|TRZ3050:=>|} width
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
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task TheSemicolonCanOccupyTheLastColumnButCannotPassIt() {
        const string Fits = "    internal static int Twice(int value) => value * 2;";
        return new CSharpCodeFixTest<ArrowPlacementRule, CSharpCodeFix> {
            TestCode = """
                    internal static class Shapes {
                        internal static int Twice(int value)
                            {|TRZ3050:=>|} value * 2;

                        internal static int Thrice(int value) {|TRZ3050:=>|} value * 3;
                    }
                    """,
            FixedCode = $$"""
                    internal static class Shapes {
                    {{Fits}}

                        internal static int Thrice(int value)
                            => value * 3;
                    }
                    """,
            GlobalConfig = $$"""
                    is_global = true
                    indent_size = 4
                    max_line_length = {{Fits.Length}}
                    """,
        }.RunAsync(TestContext.Current.CancellationToken);
    }

    [Fact]
    public Task ACommentBetweenArrowAndBodyForbidsTheEdit()
        => new CSharpCodeFixTest<ArrowPlacementRule, CSharpCodeFix> {
            TestCode = """
            internal static class Shapes {
                internal static int Area(int width, int height) {|TRZ3050:=>|} // product of sides
                    width
                    * height;
            }
            """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
            GlobalConfig = """
                is_global = true
                indent_size = 4
                """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task TheLastLineUsesTheFilesLineEndingAndConfiguredTabWidth()
        => new CSharpCodeFixTest<ArrowPlacementRule, CSharpCodeFix> {
            GlobalConfig = """
            is_global = true
            indent_style = space
            indent_size = tab
            tab_width = 2
            max_line_length = 36
            """,
            TestCode = "internal static class Shapes {\r\n  internal static int Double(int value) {|TRZ3050:=>|} 2 * value; }",
            FixedCode = "internal static class Shapes {\r\n  internal static int Double(int value)\r\n    => 2 * value; }",
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task WithoutAWidthOnlyMultilineDeclarationBodiesCanBeMisplaced()
        => VerifyAnalyzerAsync(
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
        }
        """);
}
