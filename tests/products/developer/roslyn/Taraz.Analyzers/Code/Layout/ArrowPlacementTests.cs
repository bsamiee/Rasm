using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Layout;

public sealed class ArrowPlacementTests : CSharpCodeFixVerifier<ArrowPlacementRule> {
    [Fact]
    public Task SplittingAMultilineBodyShiftsItsContinuationByTheSameIndent() => VerifyAsync(
        new() {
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
        });

    [Fact]
    public Task TheSemicolonCanOccupyTheLastColumnButCannotPassIt() {
        const string fits = "    internal static int Twice(int value) => value * 2;";
        return VerifyAsync(
            new() {
                TestCode = """
                    internal static class Shapes {
                        internal static int Twice(int value)
                            {|TRZ3050:=>|} value * 2;

                        internal static int Thrice(int value) {|TRZ3050:=>|} value * 3;
                    }
                    """,
                FixedCode = $$"""
                    internal static class Shapes {
                    {{fits}}

                        internal static int Thrice(int value)
                            => value * 3;
                    }
                    """,
                GlobalConfig = $$"""
                    is_global = true
                    indent_size = 4
                    max_line_length = {{fits.Length}}
                    """,
            });
    }

    [Fact]
    public Task ACommentBetweenArrowAndBodyForbidsTheEdit() {
        const string source = """
            internal static class Shapes {
                internal static int Area(int width, int height) {|TRZ3050:=>|} // product of sides
                    width
                    * height;
            }
            """;
        return VerifyAsync(new() {
            TestCode = source,
            FixedCode = source,
            GlobalConfig = """
                is_global = true
                indent_size = 4
                """,
        });
    }

    [Fact]
    public Task TheLastLineUsesTheFilesLineEndingAndConfiguredTabWidth() => VerifyAsync(new() {
        GlobalConfig = """
            is_global = true
            indent_style = space
            indent_size = tab
            tab_width = 2
            max_line_length = 36
            """,
        TestCode = "internal static class Shapes {\r\n  internal static int Double(int value) {|TRZ3050:=>|} 2 * value; }",
        FixedCode = "internal static class Shapes {\r\n  internal static int Double(int value)\r\n    => 2 * value; }",
    });

    [Fact]
    public Task WithoutAWidthOnlyMultilineDeclarationBodiesCanBeMisplaced() => VerifyAnalyzerAsync(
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
