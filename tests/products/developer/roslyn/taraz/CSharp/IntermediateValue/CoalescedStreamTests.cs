using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.IntermediateValue;

public sealed class CoalescedStreamTests : CodeFixVerifier<IntermediateValueRule, CSharpCodeFix, CSharpCodeFixTest<IntermediateValueRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task RewritesACopyOfTheEntirePooledPayload()
        => VerifyCodeFixAsync(
            """
            using System.Buffers;
            using Microsoft.IO;

            internal sealed class Payload(RecyclableMemoryStream input) {
                private readonly RecyclableMemoryStream _stream = input;

                internal static byte[] Copy(RecyclableMemoryStream stream) => {|TRZ3055:stream.GetBuffer()|}[..(int)stream.Length];

                internal byte[] Snapshot() => {|TRZ3055:_stream.GetBuffer()|}[0..(int)_stream.Length];
            }
            """,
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
        => new CSharpCodeFixTest<IntermediateValueRule, CSharpCodeFix> {
            TestCode = """
            using System;
            using System.IO.Hashing;
            using Microsoft.IO;

            internal static class Payload {
                internal static byte[] Copy(RecyclableMemoryStream stream) => {|TRZ3055:stream.GetBuffer()|}[..(int)stream.Length];

                internal static ulong Digest(RecyclableMemoryStream stream) => XxHash64.HashToUInt64({|TRZ3055:stream.GetBuffer()|}.AsSpan(0, checked((int)stream.Length)), 13);

                internal static ulong Named(RecyclableMemoryStream stream)
                    => XxHash64.HashToUInt64(MemoryExtensions.AsSpan(length: (int)stream.Length, array: {|TRZ3055:stream.GetBuffer()|}, start: 0));
            }
            """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);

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


                internal byte[] WithoutHeader(RecyclableMemoryStream source) => source.GetBuffer()[1..(int)source.Length];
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
