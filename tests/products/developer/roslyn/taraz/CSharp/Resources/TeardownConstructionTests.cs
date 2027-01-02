using Taraz.CSharp.Resources;
using Xunit;

namespace Taraz.Tests.CSharp.Resources;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TeardownConstructionTests : CSharpRuleTest<TeardownConstructionRule> {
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
                    {|TNET0403:_shared.Value|}.Dispose();
                    _page?.Dispose();
                }
            }

            internal sealed class Closing : IDisposable {
                private MemoryStream? _page;

                internal MemoryStream Page => _page ??= new MemoryStream();

                public void Dispose() => {|TNET0403:Page|}.Dispose();
            }

            internal sealed class Leased {
                private readonly Lazy<MemoryStream> _shared = new(static () => new MemoryStream());

                internal IO<MemoryStream> Opened => use(static () => new MemoryStream(), stream => {|TNET0403:_shared.Value|}.Dispose());
            }

            internal abstract class Paged {
                private MemoryStream? _page;

                protected MemoryStream Page => _page ??= new MemoryStream();
            }

            internal sealed class Inherited : Paged, IDisposable {
                public void Dispose() => {|TNET0403:Page|}.Dispose();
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

                public System.Threading.Tasks.ValueTask DisposeAsync() => {|TNET0403:Page|}.DisposeAsync();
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
                    await {|TNET0403:_data.Value|}.DisposeAsync();
                }
            }
            """);

    [Fact]
    public Task TheGuardMustReferToTheSameInstanceAndStorage()
        => VerifySourceAsync("""
            using System;
            using System.IO;

            internal sealed class Holder : IDisposable {
                private readonly Lazy<Stream> _cache = new();
                private Lazy<Stream> _replaceable = new();
                private Stream? _value;
                private Stream Value => _value ??= new MemoryStream();
                private readonly Holder _other;
                internal Holder(Holder other) => _other = other;

                public void Dispose() {
                    var alias = _cache;
                    if (alias.IsValueCreated) _cache.Value.Dispose();
                    if (_other._cache.IsValueCreated) {|TNET0403:_cache.Value|}.Dispose();
                    if (_other._value is not null) {|TNET0403:Value|}.Dispose();
                    if (_replaceable.IsValueCreated) _replaceable.Value.Dispose();
                    if (_replaceable.IsValueCreated) {
                        _replaceable = new();
                        {|TNET0403:_replaceable.Value|}.Dispose();
                    }
                    Action deferred = () => _cache.Value.Dispose();
                    Close();
                }

                private void Close() => {|TNET0403:_cache.Value|}.Dispose();
                public void Dispose(bool unrelated) => _cache.Value.Dispose();
            }
            """);

    [Fact]
    public Task ReleasingAnAsyncLazyDoesNotRequireOpeningIt()
        => VerifySourceAsync("""
            using System;
            using System.IO;
            using Microsoft.VisualStudio.Threading;

            internal sealed class Holder(AsyncLazy<Stream> source) : IDisposable {
                public void Dispose() {
                    if (source.IsValueCreated) source.GetValue().Dispose();
                    if (source.IsValueFactoryCompleted) _ = source.GetValueAsync();
                    _ = {|TNET0403:source.GetValueAsync()|};
                    source.DisposeValue();
                }
            }
            """);

    [Fact]
    public Task AGuardProtectsOnlyTheCallsItDominates()
        => VerifySourceAsync("""
            using System;
            using System.IO;

            internal class Owner : IDisposable {
                private readonly Lazy<Stream> _source = new();
                public void Dispose() => Dispose(true);
                protected virtual void Dispose(bool disposing) {
                    if (_source.IsValueCreated) Close();
                    {|TNET0403:_source.Value|}.Dispose();
                }
                private void Close() => _source.Value.Dispose();
            }

            internal sealed class Buffer : MemoryStream {
                private readonly Lazy<Stream> _cache = new();
                protected override void Dispose(bool disposing) {
                    if (disposing) {|TNET0403:_cache.Value|}.Dispose();
                    base.Dispose(disposing);
                }
            }
            """);
}
