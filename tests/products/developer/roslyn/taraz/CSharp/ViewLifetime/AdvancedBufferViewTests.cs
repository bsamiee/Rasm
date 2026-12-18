using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.ViewLifetime;

public sealed class AdvancedBufferViewTests : CodeFixVerifier<AdvancedBufferViewRule, CSharpCodeFix, CSharpCodeFixTest<AdvancedBufferViewRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsWritesAndWritableReturnsAfterAdvancing()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Buffers;
        using CommunityToolkit.HighPerformance.Buffers;

        internal sealed class Rows {
            private readonly ArrayPoolBufferWriter<byte> _writer = new();

            internal Span<byte> Reserve(int count) {
                Span<byte> rows = _writer.GetSpan(count)[..count];
                rows.Clear();
                _writer.Advance(count);
                return {|TRZ3025:rows|};
            }

            internal static void Mutate(IBufferWriter<byte> writer, ReadOnlySpan<byte> source) {
                Memory<byte> storage = writer.GetMemory(4);
                Span<byte> rows = storage.Span;
                writer.Advance(4);
                {|TRZ3025:rows|}[0] = 9;
                {|TRZ3025:rows|}[0]++;
                {|TRZ3025:rows.Slice(0, 1)|}.Fill(8);
                source.CopyTo({|TRZ3025:rows[1..]|});
            }

            internal static void Complete(IBufferWriter<string?> writer) {
                Span<string?> cells = writer.GetSpan(1);
                cells[^1] ??= "reserved";
                writer.Advance(1);
                {|TRZ3025:cells|}[^1] ??= "late";
            }

            internal static void CommitViaAlias(IBufferWriter<byte> writer, IBufferWriter<byte> other) {
                IBufferWriter<byte> alias = writer;
                Span<byte> rows = writer.GetSpan(1);
                alias.Advance(1);
                {|TRZ3025:rows|}.Clear();
                alias = other;
                Span<byte> fresh = writer.GetSpan(1);
                alias.Advance(1);
                fresh.Clear();
            }

            internal static ref byte WritableElement(IBufferWriter<byte> writer) {
                Span<byte> rows = writer.GetSpan(1);
                writer.Advance(1);
                return ref {|TRZ3025:rows|}[0];
            }

            internal static void WriteThroughRef(IBufferWriter<byte> writer) {
                Span<byte> rows = writer.GetSpan(1);
                ref byte cell = ref rows[0];
                writer.Advance(1);
                {|TRZ3025:cell|} = 4;
            }

            internal static Memory<byte> Committed(ArrayBufferWriter<byte> writer, bool shortWrite) {
                Memory<byte> rows = writer.GetMemory(4);
                if (shortWrite) writer.Advance(2);
                else writer.Advance(4);
                return {|TRZ3025:rows[..2]|};
            }

            internal static Action<IBufferWriter<byte>> NestedWriter() {
                return static writer => {
                    Span<byte> rows = writer.GetSpan(1);
                    writer.Advance(1);
                    {|TRZ3025:rows|}[0] = 3;
                    throw new InvalidOperationException();
                };
            }
        }
        """);

    [Fact]
    public Task AllowsFreshViewsUnrelatedWritersAndReadonlyResults()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Buffers;

        internal sealed class Rows {
            private static IBufferWriter<byte> Fresh => new ArrayBufferWriter<byte>();

            internal static Span<byte> Reacquired(IBufferWriter<byte> writer, ReadOnlySpan<byte> source) {
                Span<byte> rows = writer.GetSpan(source.Length);
                source.CopyTo(rows);
                writer.Advance(source.Length);
                rows = writer.GetSpan(1);
                rows[0] = 8;
                return rows;
            }

            internal static void Separate(IBufferWriter<byte> writer, IBufferWriter<byte> other) {
                Span<byte> rows = writer.GetSpan(1);
                other.Advance(0);
                rows[0] = 8;
            }

            internal static void Reassigned(IBufferWriter<byte> writer, IBufferWriter<byte> other) {
                Span<byte> rows = writer.GetSpan(1);
                writer = other;
                writer.Advance(0);
                rows.Clear();
            }

            internal static void Conditional(IBufferWriter<byte> writer, bool complete) {
                Span<byte> rows = writer.GetSpan(1);
                if (complete) writer.Advance(1);
                if (!complete) rows[0] = 8;
            }

            internal static void StableFieldRequired() {
                Span<byte> rows = Fresh.GetSpan(1);
                Fresh.Advance(0);
                rows.Clear();
            }

            internal static ReadOnlySpan<byte> Readonly(ArrayBufferWriter<byte> writer) {
                Span<byte> rows = writer.GetSpan(1);
                rows[0] = 3;
                writer.Advance(1);
                return writer.WrittenSpan;
            }

            internal static Span<byte> ShapedElsewhere(ArrayBufferWriter<byte> writer) {
                Span<byte> rows = writer.GetSpan(1);
                rows[0] = 3;
                writer.Advance(1);
                return rows.ToArray();
            }

            internal static byte ReadCommittedRef(ArrayBufferWriter<byte> writer) {
                Span<byte> rows = writer.GetSpan(1);
                rows[0] = 3;
                writer.Advance(1);
                return Read(ref rows[0]);
            }

            private static byte Read(ref byte value) => value;
        }
        """);

    [Fact]
    public Task AdvancingOnOnePathInvalidatesOnlyTheViewAcquiredBeforeIt()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.Buffers;

            internal static class Packet {
                internal static void Write(IBufferWriter<byte> writer, bool flush) {
                    Memory<byte> pending = writer.GetMemory(2);
                    Span<byte> tail = pending.Span[1..];
                    if (flush) {
                        writer.Advance(1);
                        pending = writer.GetMemory(2);
                    }
                    pending.Span[0] = 1;
                    {|TRZ3025:tail|}.Fill(2);
                }
            }
            """);
}
