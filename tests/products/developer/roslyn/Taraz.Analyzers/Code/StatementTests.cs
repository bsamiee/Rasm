using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StatementTests : CSharpAnalyzerVerifier<StatementAnalyzer> {
    [Fact]
    public Task AcceptsSpanWritesRefIterationAndOwnedResultArrays() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Buffers.Binary;

        internal static class Kernels {
            internal static void Pack(ReadOnlySpan<ushort> values, Span<byte> output) {
                int byteOffset = 0;
                foreach (ushort value in values) {
                    BinaryPrimitives.WriteUInt16BigEndian(output[byteOffset..], value);
                    byteOffset += sizeof(ushort);
                }
            }

            internal static void Unbias(Span<float> values) {
                foreach (ref float value in values)
                    value -= 0.5f;
            }

            internal static Action<Span<int>> Fill(int value) => output => {
                for (int index = 0; index < output.Length; index++)
                    output[index] = value + index;
            };

            internal static Output Increments(ReadOnlySpan<int> values) {
                int[] output = GC.AllocateUninitializedArray<int>(values.Length);
                for (int index = 0; index < output.Length; index++)
                    output[index] = values[index] + 1;
                return new Output(output);
            }
        }

        internal sealed record Output(ReadOnlyMemory<int> Values);
        """);

    [Fact]
    public Task ReportsUnrelatedChangesEscapedArraysAndImitationWrites() => VerifyAnalyzerAsync(
        """
        using System;

        internal static class Kernels {
            internal static int Unrelated(Span<int> destination) {
                int measurements = 0;
                for (int index = 0; index < destination.Length; index++) {
                    destination[index] = index;
                    {|#0:measurements|}++;
                }
                return measurements;
            }

            internal static int[] Escaped(int length, Action<int[]> publish) {
                int[] output = new int[length];
                publish(output);
                {|#1:for|} (int index = 0; index < output.Length; index++)
                    output[index] = index;
                return output;
            }

            internal static void FakeWriter(ReadOnlySpan<ushort> values, Span<byte> destination) {
                {|#2:for|} (int index = 0; index < values.Length; index++)
                    WriteUInt16BigEndian(destination, values[index]);
            }

            internal static void MixedEffects(Span<int> destination, Action<int> publish) {
                {|#3:for|} (int index = 0; index < destination.Length; index++) {
                    destination[index] = index;
                    publish(index);
                }
            }

            internal static void Nested(Span<int> destination) {
                for (int index = 0; index < destination.Length; index++) {
                    destination[index] = index;
                    Func<int, int> count = static length => {
                        int result = 0;
                        {|#4:for|} (int at = 0; at < length; at++)
                            {|#5:result|} += at;
                        return result;
                    };
                    destination[index] += count(index);
                }
            }

            private static void WriteUInt16BigEndian(Span<byte> destination, ushort value) { }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("measurements", "reassigned local", "one binding per value, or `with` for a changed copy"),
        Diagnostic().WithLocation(1).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(2).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(3).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(4).WithArguments("for", "loop", "a query or `Fold`"),
        Diagnostic().WithLocation(5).WithArguments("result", "reassigned local", "one binding per value, or `with` for a changed copy"));

    [Fact]
    public Task AcceptsImmediateSdkActionWithoutLosingStatementDiagnostics() => VerifyAnalyzerAsync(
        """
        using System;
        using SkiaSharp;

        internal static class Drawing {
            internal static void Clear(bool refresh, SKCanvas canvas) {
                if (refresh)
                    canvas.Clear();
            }

            internal static void Layer(SKCanvas canvas, SKPaint paint, bool blend) {
                using SKAutoCanvasRestore scope = new(canvas, true);
                if (blend)
                    canvas.SaveLayer(paint);
                canvas.DrawPaint(paint);
            }

            internal static void Duplicate(bool refresh, Action draw) {
                {|#0:if|} (refresh) {
                    draw();
                    draw();
                }
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("if", "statement conditional", "a `switch` or `?:` expression"));
}
