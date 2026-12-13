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
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("owner.Memory"),
        Diagnostic().WithLocation(1).WithArguments("owner.Memory"),
        Diagnostic().WithLocation(2).WithArguments("owner.Memory"),
        Diagnostic().WithLocation(3).WithArguments("owner.Memory"),
        Diagnostic().WithLocation(4).WithArguments("owner.Memory"));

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
