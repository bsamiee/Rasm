using Taraz.CSharp.Resources;
using Xunit;

namespace Taraz.Tests.CSharp.Resources;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BorrowedMemoryEscapeTests : CSharpRuleTest<BorrowedMemoryEscapeRule> {
    [Fact]
    public Task ReportsViewsReturnedFromUsingScopesAndThroughAliases()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Buffers;

        internal static class Buffers {
            internal static ReadOnlyMemory<byte> Sliced() {
                using (IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4))
                    return {|TNET0401:owner.Memory.Slice(0, 4)|};
            }

            internal static Memory<byte> Ranged() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                return {|TNET0401:owner.Memory[..4]|};
            }

            internal static ReadOnlySpan<byte> Alias() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                ReadOnlyMemory<byte> bytes = owner.Memory;
                return {|TNET0401:bytes.Span|};
            }

            internal static ReadOnlyMemory<byte> TakesOwnership(IMemoryOwner<byte> owner) {
                using (owner)
                    return {|TNET0401:owner.Memory|};
            }

            internal static Memory<byte> OwnerAlias() {
                using IMemoryOwner<byte> owner = MemoryPool<byte>.Shared.Rent(4);
                IMemoryOwner<byte> alias = owner;
                return {|TNET0401:alias.Memory|};
            }

            internal static ReadOnlyMemory<byte> Forwarded(bool first) {
                using IMemoryOwner<byte> left = MemoryPool<byte>.Shared.Rent(4);
                using IMemoryOwner<byte> right = MemoryPool<byte>.Shared.Rent(4);
                ReadOnlyMemory<byte> bytes;
                if (first) bytes = left.Memory;
                else bytes = right.Memory;
                return {|TNET0401:bytes|};
            }
        }
        """);

    [Fact]
    public Task ReportsPooledSegmentsPastStreamDisposalAndAllowsOwnedCopies()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Buffers;
        using Microsoft.IO;

        internal static class Buffers {
            internal static ReadOnlySequence<byte> Borrowed(RecyclableMemoryStreamManager manager) {
                using RecyclableMemoryStream stream = manager.GetStream();
                return {|TNET0401:stream.GetReadOnlySequence().Slice(0)|};
            }

            internal static ReadOnlyMemory<byte> FirstSegment(RecyclableMemoryStreamManager manager) {
                using RecyclableMemoryStream stream = manager.GetStream();
                return {|TNET0401:stream.GetReadOnlySequence().First|};
            }

            internal static byte[] Copied(RecyclableMemoryStreamManager manager) {
                using RecyclableMemoryStream stream = manager.GetStream();
                return stream.GetReadOnlySequence().ToArray();
            }
        }
        """);

    [Fact]
    public Task RejectsBothMemoryAndSpanBorrowedFromAToolkitOwner()
        => VerifyAnalyzerAsync(
            """
        using System;
        using CommunityToolkit.HighPerformance.Buffers;

        internal static class Buffers {
            internal static Memory<byte> PooledMemory() {
                using MemoryOwner<byte> owner = MemoryOwner<byte>.Allocate(4);
                return {|TNET0401:owner.Memory|};
            }

            internal static ReadOnlySpan<byte> PooledSpan() {
                using SpanOwner<byte> owner = SpanOwner<byte>.Allocate(4);
                return {|TNET0401:owner.Span[..4]|};
            }
        }
        """);

    [Fact]
    public Task KeepsCopiesCallerOwnedViewsAndViewsConsumedBeforeDisposal()
        => VerifyAnalyzerAsync(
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

    [Fact]
    public Task DisposingOneDeconstructedValueInvalidatesItsAliasesButLeavesItsSiblingsLive()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Buffers;

        internal static class Frames {
            internal static bool Continues(Func<(IDisposable, bool)> begin) {
                (IDisposable state, bool continues) = begin();
                using (state) return continues;
            }

            internal static IMemoryOwner<byte> Next(Func<(IMemoryOwner<byte>, IMemoryOwner<byte>)> open) {
                var (previous, next) = open();
                using (previous) return next;
            }

            internal static IMemoryOwner<byte> Released(Func<(IMemoryOwner<byte>, IMemoryOwner<byte>)> open) {
                var (previous, next) = open();
                IMemoryOwner<byte> alias = previous;
                using (next)
                using (previous) return {|TNET0401:alias|};
            }

            internal static Memory<byte> First((IMemoryOwner<byte>, IMemoryOwner<byte>)[] frames) {
                foreach (var (previous, next) in frames)
                    using (previous) return next.Memory;
                return Memory<byte>.Empty;
            }
        }
        """);

    [Fact]
    public Task DisposingOneParameterDoesNotInvalidateTheOtherParametersSlice()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Buffers;

        internal static class Packets {
            internal static ReadOnlyMemory<byte> Read(IMemoryOwner<byte> rented, IMemoryOwner<byte> caller, bool copy) {
                using (rented) {
                    Memory<byte> view = rented.Memory;
                    if (copy) {
                        view.CopyTo(caller.Memory);
                        return caller.Memory[..1];
                    }
                    return {|TNET0401:view[..1]|};
                }
            }
        }
        """);
}
