using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Execution;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BlockedReleaseTests : CodeFixVerifier<BlockedReleaseRule, RhinoCodeFix, CSharpCodeFixTest<BlockedReleaseRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task WaitingForPostedWorkInDisposeCanBlockTheThreadThatMustRunIt()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Threading.Tasks;
        using Eto.Forms;

        internal sealed class Preview(Action finish) : IDisposable {
            public void Dispose() {
                Task posted = Application.Instance.InvokeAsync(finish);
                if (posted.IsCompleted) {
                    posted.GetAwaiter().GetResult();
                    return;
                }
                _ = posted.Wait(TimeSpan.Zero);
                {|#0:posted.ConfigureAwait(false).GetAwaiter().GetResult()|};
            }
        }

        internal sealed class Status(Action finish) : IDisposable {
            public void Dispose() => _ = Application.Instance.InvokeAsync(finish);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("posted.ConfigureAwait(false).GetAwaiter().GetResult()", "`Dispose`"));

    [Fact]
    public Task SynchronousDispatchInAFinalizerBlocksOtherFinalizers()
        => VerifyAnalyzerAsync("""
        using System;
        using Eto.Forms;

        internal sealed class Preview : IDisposable {
            ~Preview() => Application.Instance.{|#0:Invoke(static () => { })|};
            public void Dispose() => Application.Instance.Invoke(static () => { });
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Application.Invoke", "a finalizer"));
}
