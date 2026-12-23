using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Grasshopper.Solutions;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UiThreadSolveTests : CodeFixVerifier<CallReachabilityRule, RhinoCodeFix, CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AWorkerMayWaitUntilItDispatchesBackToTheUiThread()
        => VerifyAnalyzerAsync("""
        using System.Threading.Tasks;
        using Eto.Forms;
        using Grasshopper2.Doc;

        internal sealed class PanelActions(SolutionServer server) {
            internal void Wire(Button button) => button.Click += (_, _) => {
                _ = server.Start();
                _ = Task.Run(() => {
                    server.StartWait();
                    Application.Instance.AsyncInvoke(() => {|#0:server.StartWait()|});
                });
            };
        }
        """,
        Diagnostic("TRH0602").WithLocation(0).WithArguments("SolutionServer.StartWait", "PanelActions.Wire"));

    [Fact]
    public Task SynchronousSolvesRemainOnTheCommandThreadAcrossCalls()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Doc;
        using Rhino;
        using Rhino.Commands;

        internal sealed class Refresh(SolutionServer server) : Command {
            public override string EnglishName => "Refresh";
            protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
                Wait(server);
                return Result.Success;
            }

            private static void Wait(SolutionServer current) {
                _ = current.Start();
                _ = {|#0:current.StartWait()|};
            }
        }
        """,
        Diagnostic("TRH0602").WithLocation(0).WithArguments("SolutionServer.StartWait", "Refresh.RunCommand"));
}
