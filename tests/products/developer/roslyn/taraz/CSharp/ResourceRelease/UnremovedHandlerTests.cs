using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.ResourceRelease;

public sealed class UnremovedHandlerTests : CodeFixVerifier<UnremovedHandlerRule, CSharpCodeFix, CSharpCodeFixTest<UnremovedHandlerRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReplacingAFieldBeforeDisposalLeavesItsOriginalDelegateSubscribed()
        => VerifyAnalyzerAsync("""
        using System;

        internal sealed class Preview : IDisposable {
            private ConsoleCancelEventHandler _current;

            internal Preview() {
                _current = Draw;
                {|TRZ3053:Console.CancelKeyPress += _current|};
                _current = Update;
                Console.CancelKeyPress += _current;
            }

            public void Dispose() => Console.CancelKeyPress -= _current;

            private void Draw(object? sender, ConsoleCancelEventArgs args) { }
            private void Update(object? sender, ConsoleCancelEventArgs args) { }
        }
        """);

    [Fact]
    public Task RemovingOneHandlerLeavesTheOtherSubscribedToTheSameEvent()
        => VerifyAnalyzerAsync("""
        using System;

        internal sealed class Preview : IDisposable {
            internal Preview(ConsoleCancelEventHandler external) {
                Console.CancelKeyPress += Update;
                {|TRZ3053:Console.CancelKeyPress += Draw|};
                Console.CancelKeyPress += external;
                Console.CancelKeyPress += Tick;
            }

            public void Dispose() => Console.CancelKeyPress -= Update;

            private void Update(object? sender, ConsoleCancelEventArgs args) { }
            private void Draw(object? sender, ConsoleCancelEventArgs args) { }
            private static void Tick(object? sender, ConsoleCancelEventArgs args) { }
        }
        """);

    [Fact]
    public Task AnIdenticalLambdaCannotDetachTheOriginalClosure()
        => VerifyAnalyzerAsync("""
        using System;

        internal sealed class Preview : IDisposable {
            private void Invalidate() { }

            internal void Start() => {|TRZ3053:Console.CancelKeyPress += (_, _) => Invalidate()|};

            internal void Stop() => Console.CancelKeyPress -= (_, _) => Invalidate();

            public void Dispose() { }
        }
        """);
}
