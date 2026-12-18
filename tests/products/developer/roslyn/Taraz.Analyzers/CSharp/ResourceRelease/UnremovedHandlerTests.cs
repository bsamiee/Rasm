using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.ResourceRelease;

public sealed class UnremovedHandlerTests : CodeFixVerifier<UnremovedHandlerRule, RhinoCodeFix, CSharpCodeFixTest<UnremovedHandlerRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReplacingAFieldBeforeDisposalLeavesItsOriginalDelegateSubscribed()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;

        internal sealed class Preview : IDisposable {
            private EventHandler _current;

            internal Preview() {
                _current = Draw;
                {|TRZ2035:RhinoApp.Idle += _current|};
                _current = Update;
                RhinoApp.Idle += _current;
            }

            public void Dispose() => RhinoApp.Idle -= _current;

            private void Draw(object? sender, EventArgs args) { }
            private void Update(object? sender, EventArgs args) { }
        }
        """);

    [Fact]
    public Task RemovingOneHandlerLeavesTheOtherSubscribedToTheSameEvent()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;

        internal sealed class Preview : IDisposable {
            internal Preview(EventHandler external) {
                RhinoApp.Idle += Update;
                {|#0:RhinoApp.Idle += Draw|};
                RhinoApp.Idle += external;
                RhinoApp.Idle += Tick;
            }

            public void Dispose() => RhinoApp.Idle -= Update;

            private void Update(object? sender, EventArgs args) { }
            private void Draw(object? sender, EventArgs args) { }
            private static void Tick(object? sender, EventArgs args) { }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RhinoApp.Idle", "Preview"));

    [Fact]
    public Task AnIdenticalLambdaCannotDetachTheOriginalClosure()
        => VerifyAnalyzerAsync("""
        using Eto.Forms;
        using Rhino;

        internal sealed class Preview : Panel {
            internal void Start() => {|#0:RhinoApp.Idle += (_, _) => Invalidate()|};

            internal void Stop() => RhinoApp.Idle -= (_, _) => Invalidate();
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RhinoApp.Idle", "Preview"));
}
