using Microsoft.CodeAnalysis.Testing;
using Xunit;

namespace Taraz.Tests.CSharp;

public sealed class FillTests : CodeFixVerifier<TemplateRule, CSharpCodeFix, CSharpCodeFixTest<TemplateRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task FillCoversEveryElementInEitherDirection()
        => VerifyCodeFixAsync(
            """
        using System;

        internal static class Buffers {
            internal static void Reset(Span<int> cells, int value) {
                {|TRZ3126:for (int index = 0; index < cells.Length; index++) cells[index] = value;|}
            }

            internal static void Backward<T>(Span<T> cells, T value) {
                {|TRZ3126:for (int last = cells.Length - 1; last >= 0; last--) cells[last] = value;|}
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

            internal static void Backward<T>(Span<T> cells, T value) {
                cells.Fill(value);
            }

            internal static void Paint(Span<byte> pixels, byte shade) {
                pixels.Fill(shade);
            }
        }
        """);

    [Fact]
    public Task ReportsAnArrayLoopWithoutAFix()
        => new CSharpCodeFixTest<TemplateRule, CSharpCodeFix> {
            TestCode = """
        internal static class Buffers {
            internal static void Reset(int[] cells, int value) {
                {|TRZ3126:for (int index = 0; index < cells.Length; index++) cells[index] = value;|}
            }
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task FillCannotSkipAReadOrReuseAValueThatChangesEachIteration()
        => VerifyAnalyzerAsync(
            """
        using System;

        internal static class Buffers {
            internal static void Sample(Span<int> cells, Func<int> next) {
                for (int index = 0; index < cells.Length; index++) cells[index] = next();
            }

            internal static void KeepFirst(Span<int> cells, int value) {
                for (int last = cells.Length - 1; last > 0; last--) cells[last] = value;
            }

            internal static void OtherBound(Span<int> cells, Span<int> active, int value) {
                for (int index = 0; index < active.Length; index++) cells[index] = value;
            }

            internal static void Number(Span<int> cells) {
                for (int index = 0; index < cells.Length; index++) cells[index] = index;
            }
        }
        """);
}
