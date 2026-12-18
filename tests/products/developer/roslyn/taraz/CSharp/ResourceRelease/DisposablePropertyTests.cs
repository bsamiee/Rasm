using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.ResourceRelease;

public sealed class DisposablePropertyTests : CodeFixVerifier<DisposablePropertyRule, CSharpCodeFix, CSharpCodeFixTest<DisposablePropertyRule, CSharpCodeFix>, DefaultVerifier> {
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
            internal MemoryStream Fresh => {|TRZ3044:new MemoryStream()|};
            internal MemoryStream Content => content is null ? {|TRZ3044:new MemoryStream()|} : Held;
            internal MemoryStream Held { get; } = new MemoryStream();
            internal MemoryStream Kept => field ??= new MemoryStream();
            internal Task Idle => new(static () => { });
            internal IAsyncDisposable Session => {|TRZ3044:new Lease()|};
            internal Func<IAsyncDisposable> OpenSession => static () => new Lease();
            internal Func<MemoryStream> Delayed {
                get {
                    MemoryStream Open() => new(content ?? []);
                    return Open;
                }
            }

            public MemoryStream Opened => {|TRZ3044:new()|};
        }
        """);

    [Fact]
    public Task ReturningThroughALocalTransfersOwnershipOnlyWhenTheGetterCreatesTheStream()
        => VerifyAnalyzerAsync(
            """
        using System.IO;

        internal sealed class Archive(byte[] data) {
            private MemoryStream Fresh => {|TRZ3044:new(data)|};
            private MemoryStream Held { get; } = new();

            internal Stream Opened {
                get {
                    MemoryStream stream = {|TRZ3044:new(data)|};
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
