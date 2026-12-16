extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

public sealed class UiThreadSolveTests : CSharpAnalyzerVerifier<UiThreadSolveRule> {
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
        Diagnostic().WithLocation(0).WithArguments("SolutionServer.StartWait", "PanelActions.Wire"));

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
        Diagnostic().WithLocation(0).WithArguments("SolutionServer.StartWait", "Refresh.RunCommand"));
}
