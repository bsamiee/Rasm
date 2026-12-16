extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class BlockedReleaseTests : CSharpAnalyzerVerifier<BlockedReleaseRule> {
    [Fact]
    public Task ReportsAReleaseWaitingOnPostedWorkAndAFinalizerInvokingTheMainThread() => VerifyAnalyzerAsync(
        """
        using System;
        using Eto.Forms;
        using Rhino;

        internal sealed class Held : IDisposable {
            public void Dispose() => {|#0:Application.Instance.InvokeAsync(static () => { }).Wait()|};

            ~Held() => RhinoApp.{|#1:InvokeAndWait(static () => { })|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Application.Instance.InvokeAsync(static () => { }).Wait()", "`Dispose`"),
        Diagnostic().WithLocation(1).WithArguments("RhinoApp.InvokeAndWait", "a finalizer"));

    [Fact]
    public Task KeepsAReleasePostingWithoutWaitingAndAWaitOnWorkOffTheMainThread() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Threading.Tasks;
        using Eto.Forms;
        using Rhino;

        internal sealed class Held : IDisposable {
            public void Dispose() => _ = Application.Instance.InvokeAsync(static () => { });

            ~Held() => Task.Delay(1).Wait();
        }

        internal static class Closing {
            internal static void Drain() => Application.Instance.InvokeAsync(static () => { }).Wait();
        }
        """);
}
