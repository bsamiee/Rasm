using Taraz.CSharp.Resources;
using Xunit;

namespace Taraz.Tests.CSharp.ResourceRelease;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DisposablePropertyTests : CSharpRuleTest<DisposablePropertyRule> {
    [Fact]
    public Task AGetterMustNotLeaveTheCallerOwningAFreshResource()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.IO;
        using System.Threading.Tasks;

        internal sealed class Lease : IAsyncDisposable {
            public ValueTask DisposeAsync() => ValueTask.CompletedTask;
        }

        internal interface ISource {
            MemoryStream Opened { get; }
        }

        internal sealed class Documents(byte[]? content) : ISource {
            internal MemoryStream Fresh => {|TNET0404:new MemoryStream()|};
            internal MemoryStream Content => content is null ? {|TNET0404:new MemoryStream()|} : Held;
            internal MemoryStream Held { get; } = new MemoryStream();
            internal MemoryStream Kept => field ??= new MemoryStream();
            internal Task Idle => new(static () => { });
            internal IAsyncDisposable Session => {|TNET0404:new Lease()|};
            internal Func<IAsyncDisposable> OpenSession => static () => new Lease();
            internal Func<MemoryStream> Delayed {
                get {
                    MemoryStream Open() => new(content ?? []);
                    return Open;
                }
            }

            public MemoryStream Opened => {|TNET0404:new()|};
        }
        """);

    [Fact]
    public Task ReturningThroughALocalTransfersOwnershipOnlyWhenTheGetterCreatesTheStream()
        => VerifyAnalyzerAsync(
            """
        using System.IO;

        internal sealed class Archive(byte[] data) {
            private MemoryStream Fresh => {|TNET0404:new(data)|};
            private MemoryStream Held { get; } = new();

            internal Stream Opened {
                get {
                    MemoryStream stream = {|TNET0404:new(data)|};
                    return stream;
                }
            }

            internal Stream Cached {
                get {
                    MemoryStream stream = Held;
                    return stream;
                }
            }
        }
        """);
}
