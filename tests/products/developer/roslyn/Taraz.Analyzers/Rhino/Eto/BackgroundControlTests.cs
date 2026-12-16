extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Eto;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class BackgroundControlTests : CSharpAnalyzerVerifier<BackgroundControlRule> {
    [Fact]
    public Task ReportsAControlTouchedInsideAPoolCallback() => VerifyAnalyzerAsync(
        """
        using System.Threading;
        using System.Threading.Tasks;
        using Eto.Forms;

        internal static class Status {
            internal static Task Shown(Label label) => Task.Run(() => {|#0:label.Text|} = "done");

            internal static bool Queued(Label label) => ThreadPool.QueueUserWorkItem(_ => Cleared(label));

            private static void Cleared(Label label) => {|#1:label.Text|} = "";

            internal static Task<bool> Pumped(Rhino.Runtime.InProcess.RhinoCore core) => Task.Run(() => {|#2:core.DoEvents()|});
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("label.Text", "Task.Run"),
        Diagnostic().WithLocation(1).WithArguments("label.Text", "ThreadPool.QueueUserWorkItem"),
        Diagnostic().WithLocation(2).WithArguments("core.DoEvents()", "Task.Run"));

    [Fact]
    public Task KeepsAControlTouchedThroughTheApplicationDispatcher() => VerifyAnalyzerAsync(
        """
        using System.Threading.Tasks;
        using Eto.Forms;

        internal static class Status {
            internal static Task Shown(Label label) => Task.Run(() => Application.Instance.Invoke(() => label.Text = "done"));

            internal static Task Queued(Label label) => Task.Run(() => Application.Instance.AsyncInvoke(() => label.Text = "done"));

            internal static void Direct(Label label) => label.Text = "done";
        }
        """);
}
