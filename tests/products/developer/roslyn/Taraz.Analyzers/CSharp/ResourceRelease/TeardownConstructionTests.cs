using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.ResourceRelease;

public sealed class TeardownConstructionTests : CodeFixVerifier<TeardownConstructionRule, CSharpCodeFix, CSharpCodeFixTest<TeardownConstructionRule, CSharpCodeFix>, DefaultVerifier> {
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
    public Task GuardingOneReleaseDoesNotGuardAnotherReadOfTheSameGetter()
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

            internal sealed class Guarded : IDisposable, IAsyncDisposable {
                private MemoryStream? _page;

                internal MemoryStream Page => _page ??= new MemoryStream();

                public void Dispose() {
                    if (_page is not null) Page.Dispose();
                }

                public System.Threading.Tasks.ValueTask DisposeAsync() => {|TRZ3043:Page|}.DisposeAsync();
            }
            """);

    [Fact]
    public Task AnAsyncReleaseMustGuardTheLazyInstanceItWillOpen()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.IO;
            using System.Threading.Tasks;

            internal sealed class Archive : IAsyncDisposable {
                private readonly Lazy<MemoryStream> _index = new();
                private readonly Lazy<MemoryStream> _data = new();

                public async ValueTask DisposeAsync() {
                    if (!_index.IsValueCreated) return;
                    await _index.Value.DisposeAsync();
                    await {|TRZ3043:_data.Value|}.DisposeAsync();
                }
            }
            """);
}
