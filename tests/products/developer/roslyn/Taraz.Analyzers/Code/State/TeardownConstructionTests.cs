using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.State;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TeardownConstructionTests : CSharpAnalyzerVerifier<TeardownConstructionRule> {
    [Fact]
    public Task ReportsAReleaseThatCreatesItsValue()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.IO;
            using LanguageExt;
            using static LanguageExt.Prelude;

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

            internal sealed class Leased {
                private readonly Lazy<MemoryStream> _shared = new(static () => new MemoryStream());

                internal IO<MemoryStream> Opened => use(static () => new MemoryStream(), stream => {|TRZ3043:_shared.Value|}.Dispose());
            }

            internal abstract class Paged {
                private MemoryStream? _page;

                protected MemoryStream Page => _page ??= new MemoryStream();
            }

            internal sealed class Inherited : Paged, IDisposable {
                public void Dispose() => {|TRZ3043:Page|}.Dispose();
            }
            """);

    [Fact]
    public Task KeepsAReadAfterACreationOrNullTest()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.IO;

            internal sealed class Tested : IDisposable {
                private readonly Lazy<MemoryStream> _shared = new(static () => new MemoryStream());

                internal long Length => _shared.Value.Length;

                public void Dispose() {
                    if (_shared.IsValueCreated) _shared.Value.Dispose();
                }
            }

            internal sealed class Guarded : IDisposable {
                private MemoryStream? _page;

                internal MemoryStream Page => _page ??= new MemoryStream();

                public void Dispose() {
                    if (_page is not null) Page.Dispose();
                }
            }
            """);
}
