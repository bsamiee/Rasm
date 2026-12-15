using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FillTests : CSharpCodeFixVerifier<TemplateRule> {
    [Fact]
    public Task ReportsALoopStoringOneValueInEachSpanElement() => VerifyCodeFixAsync(
        """
        using System;

        internal static class Buffers {
            internal static void Reset(Span<int> cells, int value) {
                {|TRZ3126:for (int index = 0; index < cells.Length; index++) cells[index] = value;|}
            }

            internal static void Paint(Span<byte> pixels, byte shade) {
                {|TRZ3126:foreach (ref byte pixel in pixels) pixel = shade;|}
            }
        }
        """,
        """
        using System;

        internal static class Buffers {
            internal static void Reset(Span<int> cells, int value) {
                cells.Fill(value);
            }

            internal static void Paint(Span<byte> pixels, byte shade) {
                pixels.Fill(shade);
            }
        }
        """);

    [Fact]
    public Task ReportsAnArrayLoopWithoutAFix() => VerifyUnfixedAsync(
        """
        internal static class Buffers {
            internal static void Reset(int[] cells, int value) {
                {|TRZ3126:for (int index = 0; index < cells.Length; index++) cells[index] = value;|}
            }
        }
        """);

    [Fact]
    public Task KeepsALoopWhoseValueReadsTheIndex() => VerifyAnalyzerAsync(
        """
        using System;

        internal static class Buffers {
            internal static void Number(Span<int> cells) {
                for (int index = 0; index < cells.Length; index++) cells[index] = index;
            }
        }
        """);
}
