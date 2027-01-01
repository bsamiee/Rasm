using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.Templates;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FillTests : CSharpRuleTest<TemplateRule> {
    [Fact]
    public Task FillCoversEveryElementInEitherDirection()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            using System;

            internal static class Buffers {
                internal static void Reset(Span<int> cells, int value) {
                    {{edit("{|TNET0503:for (int index = 0; index < cells.Length; index++) cells[index] = value;|}", "cells.Fill(value);")}}
                }

                internal static void Backward<T>(Span<T> cells, T value) {
                    {{edit("{|TNET0503:for (int last = cells.Length - 1; last >= 0; last--) cells[last] = value;|}", "cells.Fill(value);")}}
                }

                internal static void Paint(Span<byte> pixels, byte shade) {
                    {{edit("{|TNET0503:foreach (ref byte pixel in pixels) pixel = shade;|}", "pixels.Fill(shade);")}}
                }
            }
            """,
        });

    [Fact]
    public Task SpanFillStillBindsWithoutReferencesForOtherTemplateFiles()
        => VerifyAsync(new() {
            References = MetadataReferences.Runtime,
            Rewrite = static edit => $$"""
            using System;

            internal static class Audio {
                internal static void Silence(Span<float> samples) {
                    {{edit("{|TNET0503:for (int index = 0; index != samples.Length; index++) samples[index] = 0f;|}", "samples.Fill(0f);")}}
                }
            }
            """,
        });

    [Fact]
    public Task ReportsAnArrayLoopWithoutAFix()
        => VerifyUnfixedAsync(
            """
        internal static class Buffers {
            internal static void Reset(int[] cells, int value) {
                {|TNET0503:for (int index = 0; index < cells.Length; index++) cells[index] = value;|}
            }
        }
        """);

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
