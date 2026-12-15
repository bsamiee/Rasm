using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CoalescedStreamTests : CSharpCodeFixVerifier<CoalescedStreamRule> {
    [Fact]
    public Task RewritesACopyOfTheEntirePooledPayload()
        => VerifyCodeFixAsync(
            """
            using System.Buffers;
            using Microsoft.IO;

            internal sealed class Payload(RecyclableMemoryStream input) {
                private readonly RecyclableMemoryStream _stream = input;

                internal static byte[] Copy(RecyclableMemoryStream stream) => {|#0:stream.GetBuffer()|}[..(int)stream.Length];

                internal byte[] Snapshot() => {|#1:_stream.GetBuffer()|}[..(int)_stream.Length];
            }
            """,
            [
                Diagnostic().WithLocation(0).WithArguments("copy into the final array once"),
                Diagnostic().WithLocation(1).WithArguments("copy into the final array once"),
            ],
            """
            using System.Buffers;
            using Microsoft.IO;

            internal sealed class Payload(RecyclableMemoryStream input) {
                private readonly RecyclableMemoryStream _stream = input;

                internal static byte[] Copy(RecyclableMemoryStream stream) => stream.GetReadOnlySequence().ToArray();

                internal byte[] Snapshot() => _stream.GetReadOnlySequence().ToArray();
            }
            """);

    [Fact]
    public Task ReportsAHashAndACopyWhoseFileLacksTheExtensionWithoutAFix()
        => VerifyUnfixedAsync(
            """
            using System;
            using System.IO.Hashing;
            using Microsoft.IO;

            internal static class Payload {
                internal static byte[] Copy(RecyclableMemoryStream stream) => {|#0:stream.GetBuffer()|}[..(int)stream.Length];

                internal static ulong Digest(RecyclableMemoryStream stream) => XxHash64.HashToUInt64({|#1:stream.GetBuffer()|}.AsSpan(0, checked((int)stream.Length)), 13);

                internal static ulong Named(RecyclableMemoryStream stream)
                    => XxHash64.HashToUInt64(MemoryExtensions.AsSpan(length: (int)stream.Length, array: {|#2:stream.GetBuffer()|}, start: 0));
            }
            """,
            Diagnostic().WithLocation(0).WithArguments("copy into the final array once"),
            Diagnostic().WithLocation(1).WithArguments("hash each segment"),
            Diagnostic().WithLocation(2).WithArguments("hash each segment"));

    [Fact]
    public Task KeepsSequenceReadsPartialSlicesOtherStreamsAndContiguousViews()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.Buffers;
            using System.IO;
            using System.IO.Hashing;
            using Microsoft.IO;

            internal sealed class Payload(RecyclableMemoryStream stream, RecyclableMemoryStream other) {
                private bool _second;

                private RecyclableMemoryStream Cursor => (_second = !_second) ? stream : other;

                internal byte[] Copy() => stream.GetReadOnlySequence().ToArray();

                internal byte[] Ordinary(MemoryStream plain) => plain.GetBuffer()[..(int)plain.Length];

                internal byte[] Rebound() => Cursor.GetBuffer()[..(int)Cursor.Length];

                internal byte[] Partial(RecyclableMemoryStream source) => source.GetBuffer()[..(int)(source.Length - 1)];

                internal ulong OriginalLength(RecyclableMemoryStream source, RecyclableMemoryStream further)
                    => XxHash64.HashToUInt64(source.GetBuffer().AsSpan(0, (int)further.Length));

                internal ulong Conditional(RecyclableMemoryStream source, ReadOnlySpan<byte> alternate)
                    => XxHash64.HashToUInt64(source.Length > 0 ? source.GetBuffer().AsSpan(0, (int)source.Length) : alternate);

                internal ReadOnlySpan<byte> Contiguous(RecyclableMemoryStream source) => source.GetBuffer().AsSpan(0, (int)source.Length);
            }
            """);
}
