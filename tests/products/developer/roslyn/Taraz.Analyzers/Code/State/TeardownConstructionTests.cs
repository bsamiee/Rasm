using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.State;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TeardownConstructionTests : CSharpAnalyzerVerifier<TeardownConstructionRule> {
    [Fact]
    public Task RequiresATestBeforeARead() => VerifyAnalyzerAsync(
        """
        using System;
        using System.IO;

        internal sealed class Pages : IDisposable {
            private readonly Lazy<MemoryStream> _shared = new(static () => new MemoryStream());
            private MemoryStream? _page;

            internal MemoryStream Page => _page ??= new MemoryStream();

            public void Dispose() {
                {|TRZ3043:_shared.Value|}.Dispose();
                _page?.Dispose();
            }
        }

        internal sealed class Closing : IDisposable {
            private MemoryStream? _page;

            internal MemoryStream Page => _page ??= new MemoryStream();

            public void Dispose() => {|TRZ3043:Page|}.Dispose();
        }

        internal sealed class Tested : IDisposable {
            private readonly Lazy<MemoryStream> _shared = new(static () => new MemoryStream());

            internal long Length => _shared.Value.Length;

            public void Dispose() {
                if (_shared.IsValueCreated) _shared.Value.Dispose();
            }
        }
        """);
}
