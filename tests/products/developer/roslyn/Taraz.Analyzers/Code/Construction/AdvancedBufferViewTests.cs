using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Construction;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AdvancedBufferViewTests : CSharpAnalyzerVerifier<AdvancedBufferViewAnalyzer> {

    [Fact]
    public Task ReportsWritesAndWritableReturnsAfterAdvancing() => VerifyAnalyzerAsync(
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
                return {|#0:rows|};
            }

            internal static void Mutate(IBufferWriter<byte> writer, ReadOnlySpan<byte> source) {
                Memory<byte> storage = writer.GetMemory(4);
                Span<byte> rows = storage.Span;
                writer.Advance(4);
                {|#1:rows|}[0] = 9;
                {|#2:rows|}[0]++;
                {|#3:rows.Slice(0, 1)|}.Fill(8);
                source.CopyTo({|#4:rows[1..]|});
            }

            internal static void CommitViaAlias(IBufferWriter<byte> writer, IBufferWriter<byte> other) {
                IBufferWriter<byte> alias = writer;
                Span<byte> rows = writer.GetSpan(1);
                alias.Advance(1);
                {|#7:rows|}.Clear();
                alias = other;
                Span<byte> fresh = writer.GetSpan(1);
                alias.Advance(1);
                fresh.Clear();
            }

            internal static ref byte WritableElement(IBufferWriter<byte> writer) {
                Span<byte> rows = writer.GetSpan(1);
                writer.Advance(1);
                return ref {|#8:rows|}[0];
            }

            internal static void WriteThroughRef(IBufferWriter<byte> writer) {
                Span<byte> rows = writer.GetSpan(1);
                ref byte cell = ref rows[0];
                writer.Advance(1);
                {|#9:cell|} = 4;
            }

            internal static Memory<byte> Committed(ArrayBufferWriter<byte> writer, bool shortWrite) {
                Memory<byte> rows = writer.GetMemory(4);
                if (shortWrite) writer.Advance(2);
                else writer.Advance(4);
                return {|#5:rows[..2]|};
            }

            internal static Action<IBufferWriter<byte>> NestedWriter() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent();
                return static writer => {
                    Span<byte> rows = writer.GetSpan(1);
                    writer.Advance(1);
                    {|#6:rows|}[0] = 3;
                    throw new InvalidOperationException();
                };
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("rows"),
        Diagnostic().WithLocation(1).WithArguments("rows"),
        Diagnostic().WithLocation(2).WithArguments("rows"),
        Diagnostic().WithLocation(3).WithArguments("rows.Slice(0, 1)"),
        Diagnostic().WithLocation(4).WithArguments("rows[1..]"),
        Diagnostic().WithLocation(5).WithArguments("rows[..2]"),
        Diagnostic().WithLocation(6).WithArguments("rows"),
        Diagnostic().WithLocation(7).WithArguments("rows"),
        Diagnostic().WithLocation(8).WithArguments("rows"),
        Diagnostic().WithLocation(9).WithArguments("cell"));

    [Fact]
    public Task AllowsFreshViewsUnrelatedWritersAndReadonlyResults() => VerifyAnalyzerAsync(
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

            internal static Action<Span<byte>> NestedTarget() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent();
                return static target => {
                    target[0] = 3;
                    throw new InvalidOperationException();
                };
            }
        }
        """);
}
