using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Construction;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class BorrowedMemoryEscapeTests : CSharpAnalyzerVerifier<BorrowedMemoryEscapeAnalyzer> {

    [Fact]
    public Task ReportsViewsReturnedFromUsingScopesAndThroughAliases() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Buffers;

        internal static class Buffers {
            internal static Memory<byte> Direct() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                return {|#0:owner.Memory|};
            }

            internal static ReadOnlyMemory<byte> Sliced() {
                using (IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4))
                    return {|#1:owner.Memory.Slice(0, 4)|};
            }

            internal static Memory<byte> Ranged() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                return {|#4:owner.Memory[..4]|};
            }

            internal static ReadOnlySpan<byte> Alias() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                ReadOnlyMemory<byte> bytes = owner.Memory;
                return {|#2:bytes.Span|};
            }

            internal static ReadOnlyMemory<byte> TakesOwnership(IMemoryOwner<byte> owner) {
                using (owner)
                    return {|#3:owner.Memory|};
            }

            internal static Memory<byte> OwnerAlias() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                IMemoryOwner<byte> alias = owner;
                return {|#6:alias.Memory|};
            }

            internal static ReadOnlyMemory<byte> Forwarded(bool first) {
                using IMemoryOwner<byte> left = MemoryPool<byte>.Shared.Rent(4);
                using IMemoryOwner<byte> right = MemoryPool<byte>.Shared.Rent(4);
                ReadOnlyMemory<byte> bytes;
                if (first) bytes = left.Memory;
                else bytes = right.Memory;
                return {|#5:bytes|};
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("owner.Memory"),
        Diagnostic().WithLocation(1).WithArguments("owner.Memory.Slice(0, 4)"),
        Diagnostic().WithLocation(2).WithArguments("bytes.Span"),
        Diagnostic().WithLocation(3).WithArguments("owner.Memory"),
        Diagnostic().WithLocation(4).WithArguments("owner.Memory[..4]"),
        Diagnostic().WithLocation(5).WithArguments("bytes"),
        Diagnostic().WithLocation(6).WithArguments("alias.Memory"));

    [Fact]
    public Task ReportsPooledSegmentsPastStreamDisposalAndAllowsOwnedCopies() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Buffers;
        using Microsoft.IO;

        internal static class Buffers {
            internal static ReadOnlySequence<byte> Borrowed(RecyclableMemoryStreamManager manager) {
                using RecyclableMemoryStream stream = manager.GetStream();
                return {|#0:stream.GetReadOnlySequence().Slice(0)|};
            }

            internal static ReadOnlyMemory<byte> FirstSegment(RecyclableMemoryStreamManager manager) {
                using RecyclableMemoryStream stream = manager.GetStream();
                return {|#1:stream.GetReadOnlySequence().First|};
            }

            internal static byte[] Copied(RecyclableMemoryStreamManager manager) {
                using RecyclableMemoryStream stream = manager.GetStream();
                return stream.GetReadOnlySequence().ToArray();
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("stream.GetReadOnlySequence().Slice(0)"),
        Diagnostic().WithLocation(1).WithArguments("stream.GetReadOnlySequence().First"));

    [Fact]
    public Task ReportsCommunityToolkitViewsAgainstTheRealPackage() => VerifyAnalyzerAsync(
        """
        using System;
        using CommunityToolkit.HighPerformance.Buffers;

        internal static class Buffers {
            internal static Memory<byte> PooledMemory() {
                using MemoryOwner<byte> owner = MemoryOwner<byte>.Allocate(4);
                return {|#0:owner.Memory|};
            }

            internal static ReadOnlySpan<byte> PooledSpan() {
                using SpanOwner<byte> owner = SpanOwner<byte>.Allocate(4);
                return {|#1:owner.Span[..4]|};
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("owner.Memory"),
        Diagnostic().WithLocation(1).WithArguments("owner.Span[..4]"));

    [Fact]
    public Task KeepsCopiesCallerOwnedViewsAndViewsConsumedBeforeDisposal() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Buffers;

        internal static class Buffers {
            internal static ReadOnlyMemory<byte> Copied() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                return owner.Memory.ToArray();
            }

            internal static Memory<byte> CopiesToDestination() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                byte[] destination = new byte[4];
                owner.Memory.Span[..4].CopyTo(destination);
                return destination;
            }

            internal static Memory<byte> BorrowedFromCaller(IMemoryOwner<byte> owner) => owner.Memory;

            internal static ReadOnlyMemory<byte> ReadWhileOwned() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                Memory<byte> Read() => owner.Memory[..4];
                return Read().ToArray();
            }

            internal static ReadOnlyMemory<byte> Overwritten() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                ReadOnlyMemory<byte> held = owner.Memory;
                held = new byte[4];
                return held;
            }

            internal static ReadOnlyMemory<byte> OnlyCopied(bool copy) {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                ReadOnlyMemory<byte> held = owner.Memory;
                if (copy) held = owner.Memory.ToArray();
                if (copy) return held;
                return new byte[4];
            }

            internal static Memory<byte> OtherResource() {
                using Document document = new();
                return document.Memory;
            }
        }

        internal sealed class Document : IDisposable {
            internal Memory<byte> Memory => new byte[4];
            public void Dispose() { }
        }
        """);
}
